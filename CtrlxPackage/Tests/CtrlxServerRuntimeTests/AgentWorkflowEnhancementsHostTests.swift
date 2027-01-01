@testable import AntigravityPluginCore
@testable import CodexPluginCore
import ConcurrencyExtras
@testable import CtrlxCore
import CtrlxEncryption
import CtrlxLoopbackTestSupport
import CtrlxNetworking
import CtrlxPluginProtocol
@testable import CtrlxServerCore
@testable import CtrlxServerRuntime
@testable import CtrlxServerWorkflows
import CtrlxVaultCore
import Dependencies
import Foundation
import OpenCodePluginCore
import Testing

private actor WorkflowForkTestCore: AgentProviderForking, AgentWorkflowProviding {
    private nonisolated let delegateCore = CodexPluginCore()
    nonisolated let forkHasSideEffects: Bool
    private(set) var validateCalls = 0
    private(set) var forkCalls = 0
    private(set) var lastValidatedTargetProviderID: String?
    private(set) var lastForkTargetProviderID: String?
    private let createdSession: AgentForkCreatedSession?

    nonisolated var workflowCapabilities: AgentWorkflowCapabilities {
        delegateCore.workflowCapabilities
    }

    nonisolated var workflowComposer: AgentWorkflowComposer {
        delegateCore.workflowComposer
    }

    nonisolated func workflowTranscript(
        conversationID: String,
        nativeTurnID: String,
        prompt: String,
        candidate: String
    ) -> any AgentWorkflowTranscriptParser {
        delegateCore.workflowTranscript(
            conversationID: conversationID,
            nativeTurnID: nativeTurnID,
            prompt: prompt,
            candidate: candidate
        )
    }

    init(forkHasSideEffects: Bool = false, createdSession: AgentForkCreatedSession? = nil) {
        self.forkHasSideEffects = forkHasSideEffects
        self.createdSession = createdSession
    }

    func validateFork(
        sessionID _: String,
        projectPath _: String,
        locatingWith _: AgentResumeInvocation?,
        inheriting _: Bool,
        targetProviderID: String?
    ) async throws {
        validateCalls += 1
        lastValidatedTargetProviderID = targetProviderID
    }

    func validateFork(
        sessionID _: String,
        projectPath _: String,
        locatingWith _: AgentResumeInvocation?,
        inheriting _: Bool,
        targetProviderID: String?,
        modelOptions _: AgentForkModelOptions?
    ) async throws {
        validateCalls += 1
        lastValidatedTargetProviderID = targetProviderID
    }

    func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch {
        forkCalls += 1
        return AgentForkLaunch(
            command: LaunchCommand(command: "codex", args: ["fork", sessionID, "-C", projectPath]),
            createdSession: createdSession
        )
    }

    func commandForFork(sessionID: String, projectPath: String, targetProviderID: String?) async throws -> AgentForkLaunch {
        lastForkTargetProviderID = targetProviderID
        return try await commandForFork(sessionID: sessionID, projectPath: projectPath)
    }

    func commandForFork(
        sessionID: String,
        projectPath: String,
        targetProviderID: String?,
        locatingWith _: AgentResumeInvocation?,
        modelOptions _: AgentForkModelOptions?
    ) async throws -> AgentForkLaunch {
        lastForkTargetProviderID = targetProviderID
        return try await commandForFork(sessionID: sessionID, projectPath: projectPath)
    }

    func commandForLaunch(projectPath _: String) async -> LaunchCommand? {
        nil
    }

    func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
    func handleIngress(_: IngressFrame) async -> PluginEvent? {
        nil
    }

    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
    func refreshProjects() async { }
    func install(configRoot _: String?) async throws -> InstallResult {
        .alreadyInstalled
    }

    func uninstall(configRoot _: String?) async throws { }
    func installStatus(configRoot _: String?) async -> PluginInstallStatus {
        .installed(version: "1")
    }

    func applySettings(_: Data) async -> SettingsResult {
        .applied
    }

    func shutdown() async { }
}

struct AgentWorkflowEnhancementsHostTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeObservation(
        pluginID: String = "codex",
        pid: Int32,
        paneID: String,
        displayName: String,
        directory: String = "/work/repo",
        conversationID: String = UUID().uuidString,
        readiness: AgentWorkflowReadiness = .ready
    ) -> AgentWorkflowObservation {
        .init(
            pluginID: pluginID,
            processID: pid,
            processRuntimeID: "rt-\(pid)",
            workspacePane: .init(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: paneID,
            conversationID: conversationID,
            displayName: displayName,
            workingDirectory: directory,
            capabilities: .init(maximumInputBytes: 100_000, mediaTypes: ["image/png"]),
            readiness: readiness
        )
    }

    // MARK: - D1: Auto-Create Default Titles (Fresh + Fork)

    @Test
    @MainActor
    func workflowForkUsesDefaultAutoEligibleTitleWhileRegularForkWithCreationIDKeepsManualOrigin() async throws {
        let paneUUID = UUID()
        let wsIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: paneUUID)
        let sourcePane = PaneState(
            paneId: "%1",
            sessionName: "work",
            tmuxWindowId: "@1",
            currentPath: "/work/repo",
            agentSession: .init(paneId: "%1", pluginID: "codex"),
            claudeSessionID: UUID().uuidString,
            workspaceIdentity: wsIdentity
        )
        let source = try #require(AgentForkSource(pane: sourcePane))
        let core = WorkflowForkTestCore(forkHasSideEffects: true)

        var recordedRegularOrigin: TmuxWindowTitleOrigin?
        var recordedWorkflowTitle: (name: String?, origin: TmuxWindowTitleOrigin)?
        let service = AgentForkService(
            source: { $0 == source.paneID ? source : nil },
            core: { _ in core },
            refresh: { },
            inherit: { src, dir in
                try await core.commandForFork(sessionID: src.sessionID, projectPath: dir)
            },
            launch: { _, _, _, _, _, _ in "%2" },
            launchWithTitleOrigin: { _, _, origin, _, _, _, _ in
                recordedRegularOrigin = origin
                return "%2"
            },
            launchForWorkflow: { _, title, origin, prep, _, _ in
                recordedWorkflowTitle = (title, origin)
                return .init(paneID: "%3", serverID: "srv-1", workingDirectory: prep.workingDirectory ?? "/work/repo")
            }
        )

        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
        } operation: {
            // Read-only preflight must never mutate native history (forkCalls stays 0).
            try await service.validateWorkflowFork(
                source: source,
                expectedWorkspacePane: wsIdentity,
                projectPath: "/work/repo",
                targetProviderID: nil,
                modelPolicy: .inheritSource,
                modelSelection: nil
            )
            #expect(await core.validateCalls == 1)
            #expect(await core.forkCalls == 0)

            // Workflow Fork uses automatic default title origin (NOT .explicitManual) despite carrying creationID.
            let result = try await service.forkForWorkflow(
                source: source,
                expectedWorkspacePane: wsIdentity,
                options: .init(
                    creationID: UUID(),
                    workingDirectory: "/work/repo",
                    targetSession: nil,
                    preferredRoomName: nil,
                    targetProviderID: nil,
                    modelPolicy: .inheritSource,
                    modelSelection: nil,
                    extraLaunchEnvironment: [:],
                    trustLease: nil,
                    verifyBeforeLaunch: { },
                    fallbackTitleName: "Codex",
                    extraPluginPlaceholderNames: ["codex", "Codex"]
                )
            )
            #expect(result.paneID == "%3")
            #expect(recordedWorkflowTitle?.origin != .explicitManual)
            #expect(recordedWorkflowTitle?.name == "codex")

            // Evaluate auto-title eligibility on the resulting pane metadata: auto-eligible!
            let ownership = AgentTabAutoTitle.evaluateOwnership(
                windowName: recordedWorkflowTitle?.name ?? "codex",
                hasManualTitle: recordedWorkflowTitle?.origin == .explicitManual,
                autoTitle: nil,
                extraPluginNames: ["codex", "Codex"]
            )
            #expect(ownership == .autoEligible)

            // Regular Orbie/Orbiter fork with creationID STILL sets .explicitManual (preserved path).
            _ = try await service.fork(.init(source: source, windowName: "Orbie Child"), creationID: UUID())
            #expect(recordedRegularOrigin == .explicitManual)
        }
    }

    @Test
    @MainActor
    func workflowForkPostCopyLaunchFailurePersistsRecoverySessionAndRefusesDuplicateFork() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-fork-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID, inputGate: .init())
        let devObs = makeObservation(pid: 51, paneID: "%1", displayName: "Dev")
        let catalog = try await store.reconcile([devObs])
        let dev = try #require(catalog.first)

        let devRole = UUID(), revRole = UUID()
        let n1 = AgentWorkflowNode(name: "Develop", agentInstanceID: devRole)
        let n2 = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
        var def = AgentWorkflowDefinition(
            name: "Fork Recovery",
            hostID: hostID,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
        )
        def.usesRoles = true
        def.bind(dev.target, to: devRole)
        def.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(devRole)), for: revRole)
        let saved = try await store.saveDefinition(def, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)

        let createdSession = AgentWorkflowForkRecoverySession(
            sessionID: "ses-forked-123",
            targetAccountLabel: "Codex Default",
            recoveryCommand: "codex resume ses-forked-123"
        )
        let provisionAttempts = LockIsolated(0)
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            provisionRole: { _, _, _, record, _, _ in
                provisionAttempts.withValue { $0 += 1 }
                if let recovery = record.forkRecoverySession {
                    throw AgentWorkflowError("Already forked \(recovery.sessionID)")
                }
                throw AgentForkService.WorkflowForkCreatedSessionError(
                    underlyingMessage: "tmux window creation failed after copy",
                    createdSession: .init(
                        sessionID: createdSession.sessionID,
                        targetAccountLabel: createdSession.targetAccountLabel,
                        recoveryCommand: createdSession.recoveryCommand
                    )
                )
            },
            now: { now },
            onFailure: { _ in }
        )

        // Complete step 1 so step 2 triggers lazy Fork provisioning of revRole.
        await runner.schedule(runID: run.id)
        for _ in 0..<200 {
            if let call = try await store.snapshot().runs.first?.invocations.first(where: { $0.nodeID == n1.id && $0.status == .awaitingAcceptance }) {
                try await runner.accepted(runID: run.id, invocationID: call.id, instance: dev, nativeTurnID: "t-1")
                try await runner.succeeded(runID: run.id, result: .init(invocationID: call.id, nativeTurnID: "t-1", text: "Done", completedAt: now), instance: dev)
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        // Wait for step 2 provisioning failure to pause run & persist forkRecoverySession.
        for _ in 0..<300 {
            let latest = try await store.snapshot().runs.first
            if latest?.status == .paused, latest?.provisionedRoles?[revRole]?.forkRecoverySession != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        await runner.shutdown()

        let paused = try #require(try await store.snapshot().runs.first)
        #expect(paused.status == .paused)
        #expect(paused.provisionedRoles?[revRole]?.forkRecoverySession?.sessionID == "ses-forked-123")
        #expect(paused.provisionedRoles?[revRole]?.forkRecoverySession?.recoveryCommand == "codex resume ses-forked-123")
        #expect(provisionAttempts.value == 1)
    }

    // MARK: - D2 / D3 + Busy Ruling: Auto-Recycle Lifecycle, Atomic Guard & No-Archive

    @Test
    func autoRecycleEnqueuesOnTerminalStatesOnlySkipsBusyPermanentlyAndSurvivesDeleteAndRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-recycle-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: fileURL, hostID: hostID, inputGate: .init())
        let devObs = makeObservation(pid: 61, paneID: "%1", displayName: "Dev")
        let revObs = makeObservation(pid: 62, paneID: "%2", displayName: "Rev")
        let catalog = try await store.reconcile([devObs, revObs])
        let dev = catalog[0]
        let rev = catalog[1]

        let devRole = UUID(), revRole = UUID()
        let n1 = AgentWorkflowNode(name: "Develop", agentInstanceID: devRole)
        let n2 = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
        var def = AgentWorkflowDefinition(
            name: "Auto Recycle",
            hostID: hostID,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
        )
        def.usesRoles = true
        def.bind(dev.target, to: devRole)
        def.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, autoRecycle: true), for: revRole)
        let saved = try await store.saveDefinition(def, expectedRevision: nil)

        // Scenario A: Pause MUST NOT enqueue recycle; End while busy permanently skips (never re-closes when idle later).
        let runA = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let creationA = UUID()
        _ = try await store.update(runID: runA.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: revRole, creationID: creationA, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: revRole, paneID: rev.paneID, serverID: rev.workspacePane.serverID, workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: revRole, instance: rev)
        }
        _ = try await store.update(runID: runA.id) { $0.pause(reason: "Paused by user") }
        #expect(try await store.pendingAutoRecycles().isEmpty)

        let recycleCalls = LockIsolated(0)
        let returnBusy = LockIsolated(true)
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [devObs, revObs] },
            schedule: { _ in },
            performAutoRecycle: { item in
                recycleCalls.withValue { $0 += 1 }
                if returnBusy.value {
                    return .skipped(reason: "Kept open because the Agent was still busy when the workflow ended.")
                }
                return .recycled(detail: "Closed \(item.paneID ?? "")")
            },
            now: { now }
        )
        let pausedSnap = try #require(try await store.snapshot().runs.first { $0.id == runA.id })
        _ = try await service.end(runID: runA.id, expectedRevision: pausedSnap.revision)
        #expect(recycleCalls.value == 1)
        #expect(try await store.pendingAutoRecycles().isEmpty)
        let endedA = try #require(try await store.snapshot().runs.first { $0.id == runA.id })
        #expect(endedA.provisionedRoles?[revRole]?.recycleStatus == .skipped)
        let runStateA = AgentWorkflowRunState(endedA, currentInstances: [])
        #expect(runStateA.autoRecycleOutcomes?.count == 1)
        #expect(runStateA.autoRecycleOutcomes?.first?.status == .skipped)
        #expect(runStateA.autoRecycleOutcomes?.first?.detail?.contains("busy") == true)

        // Agent later becomes idle — checkActiveRuns / drainPendingAutoRecycles MUST NOT re-close it (user ruling).
        returnBusy.setValue(false)
        try await service.checkActiveRuns()
        #expect(recycleCalls.value == 1)

        // Scenario B: Transient retryLater survives deleteRun AND Host restart, then recycles on recovery.
        let runB = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let creationB = UUID()
        _ = try await store.update(runID: runB.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: revRole, creationID: creationB, pluginID: "codex", workingDirectory: "/work/repo", now: now)
        }
        // End while still .launching (paneID == nil).
        let runBSnap = try #require(try await store.snapshot().runs.first { $0.id == runB.id })
        _ = try await store.update(runID: runB.id) { $0.end() }
        // Late pane creation arrives AFTER Run ended -> updates pendingAutoRecycles & returns false!
        let stillActive = try await store.recordProvisionedRolePaneIfActive(
            runID: runB.id,
            roleID: revRole,
            expectedCreationID: creationB,
            paneID: "%99",
            serverID: "srv-1",
            workingDirectory: "/work/repo"
        )
        #expect(!stillActive)
        let queuedBeforeDelete = try await store.pendingAutoRecycles()
        #expect(queuedBeforeDelete.count == 1 && queuedBeforeDelete[0].paneID == "%99" && queuedBeforeDelete[0].creationID == creationB)

        // Delete Run B history — pendingAutoRecycles must survive deleteRun AND Host restart!
        let endedB = try #require(try await store.snapshot().runs.first { $0.id == runB.id })
        try await store.deleteRun(id: runB.id, expectedRevision: endedB.revision)
        #expect(runBSnap.revision >= 1)

        let restartedStore = AgentWorkflowStore(fileURL: fileURL, hostID: hostID)
        let recoveredQueue = try await restartedStore.pendingAutoRecycles()
        #expect(recoveredQueue.count == 1 && recoveredQueue[0].creationID == creationB && recoveredQueue[0].paneID == "%99")

        let recoveredCalls = LockIsolated(0)
        let restartedService = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [devObs] },
            schedule: { _ in },
            performAutoRecycle: { item in
                recoveredCalls.withValue { $0 += 1 }
                return item.retryCount == nil ? .retryLater(reason: "Temporary tmux error") : .recycled(detail: "Closed.")
            },
            now: { now }
        )
        try await restartedService.checkActiveRuns()
        #expect(recoveredCalls.value == 1)
        #expect(try await restartedStore.pendingAutoRecycles().first?.retryCount == 1)

        try await restartedService.checkActiveRuns()
        #expect(recoveredCalls.value == 2)
        #expect(try await restartedStore.pendingAutoRecycles().isEmpty)
    }

    @Test
    func inputGateHumanEditLatchesTakeoverDurablyAndCloseGuardEnforcesCreationID() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-takeover-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: fileURL, hostID: hostID, inputGate: gate)
        let editedPanes = LockIsolated<[String]>([])
        gate.setOnHumanEdit { paneID in
            editedPanes.withValue { $0.append(paneID) }
        }
        _ = gate.admitEdit(paneID: "%77")
        #expect(editedPanes.value == ["%77"])

        let devObs = makeObservation(pid: 71, paneID: "%1", displayName: "Dev")
        let catalog = try await store.reconcile([devObs])
        let dev = catalog[0]
        let devRole = UUID(), revRole = UUID()
        let n1 = AgentWorkflowNode(name: "A", agentInstanceID: devRole)
        let n2 = AgentWorkflowNode(name: "B", agentInstanceID: revRole)
        var def = AgentWorkflowDefinition(
            name: "Takeover Latch",
            hostID: hostID,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
        )
        def.usesRoles = true
        def.bind(dev.target, to: devRole)
        def.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, autoRecycle: true), for: revRole)
        let saved = try await store.saveDefinition(def, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let creationID = UUID()
        _ = try await store.update(runID: run.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: revRole, creationID: creationID, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: revRole, paneID: "%77", serverID: "srv-1", workingDirectory: "/work/repo")
        }
        try await store.markProvisionedPaneHumanTakenOver(paneID: "%77", serverID: "srv-1")
        // Reload from disk to verify durability across Host restart.
        let reloaded = AgentWorkflowStore(fileURL: fileURL, hostID: hostID)
        let loadedRun = try #require(try await reloaded.snapshot().runs.first { $0.id == run.id })
        #expect(loadedRun.provisionedRoles?[revRole]?.humanTakenOver == true)

        // Atomic tmux close guard includes exact `@ctrlx-creation-id` condition.
        let paneUUID = UUID()
        let request = try WorkspaceRecoveryCloseRequest(
            kind: .pane,
            output: "100:200\u{1f}%77\u{1f}\(paneUUID.uuidString)",
            expected: WorkspacePaneIdentity(serverID: "100:200", sessionID: UUID(), windowID: UUID(), paneID: paneUUID)
        )
        let args = request.arguments(expectedCreationID: creationID)
        let joined = args.joined(separator: " ")
        #expect(joined.contains("#{@ctrlx-creation-id},\(creationID.uuidString)"))
        #expect(joined.contains("kill-pane"))
    }

    @Test
    func delegatedRuntimeValidatesIdempotentRemoteRecycleAndPropagatesForkRecoverySession() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-delegated-recycle-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID(), roomID = UUID(), runID = UUID(), roleID = UUID()
        let creationID = UUID(), forkCreationID = UUID()
        let caller = DelegatedWorkflowCaller(pairID: "coord-1", publicKey: "pk-1", keyID: "kid-1")
        let otherCaller = DelegatedWorkflowCaller(pairID: "coord-2", publicKey: "pk-2", keyID: "kid-2")
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: dir.appendingPathComponent("delegated.json"), hostID: hostID, now: { now })
        let gate = AgentWorkflowInputGate()
        let provisionedAgent = makeObservation(pid: 81, paneID: "%81", displayName: "Remote Rev").instance(hostID: hostID, id: UUID())

        let recycleExecutions = LockIsolated(0)
        let runtime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: gate,
            temporaryDirectory: dir.appendingPathComponent("tmp"),
            isAuthorized: { c, r in c.pairID == "coord-1" && r == roomID },
            roomMembers: { _ in [provisionedAgent.agentID] },
            bindProvisionedMember: { _, _ in },
            localOccupiedAgents: { [] },
            checkInputOwner: { _ in },
            refreshCatalog: { [provisionedAgent] },
            launchCatalog: { _, _, _, _ in .init(engines: [], sessions: []) },
            inspectInput: { $0 },
            inspectForFollowUp: { $0 },
            loadModels: { _, _ in .init(runtimeID: "rt", models: [], selection: nil, unavailableReason: nil, conversationID: nil) },
            configureModel: { _, _, _ in },
            submit: { _, _, _, _, _ in },
            provisionRole: { req, _, _, onPaneCreated in
                if req.record.creationID == forkCreationID {
                    throw AgentForkService.WorkflowForkCreatedSessionError(
                        underlyingMessage: "Remote tab failed after native fork",
                        createdSession: .init(sessionID: "ses-remote-fork", targetAccountLabel: "Codex", recoveryCommand: "codex resume ses-remote-fork")
                    )
                }
                try await onPaneCreated(provisionedAgent.paneID, provisionedAgent.workspacePane.serverID, provisionedAgent.workingDirectory)
                return .init(instance: provisionedAgent, launchedModelSelection: nil)
            },
            recyclePane: { record, _ in
                recycleExecutions.withValue { $0 += 1 }
                #expect(record.paneID == provisionedAgent.paneID)
                return .recycled(detail: "Closed on Participant Host.")
            },
            provider: { _ in nil },
            now: { now }
        )

        // 1. Provision persists DelegatedProvisionedPane durably.
        let provResp = try await runtime.handle(
            .provisionRole(.init(
                roomID: roomID,
                runID: runID,
                roleID: roleID,
                roleName: "Reviewer",
                spec: .init(pluginID: "codex", destination: .followBoundRole, autoRecycle: true),
                record: .init(roleID: roleID, creationID: creationID, pluginID: "codex", workingDirectory: "/work/repo", startedAt: now, autoRecycle: true),
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )),
            caller: caller
        )
        #expect(provResp.provisionedInstance?.agentID == provisionedAgent.agentID)
        let savedRecord = try await delegatedStore.provisionedPane(creationID: creationID, coordinatorPairID: caller.pairID, runID: runID)
        #expect(savedRecord?.paneID == "%81" && savedRecord?.agentID == provisionedAgent.agentID)

        // 2. Unauthorized coordinator rejected; unknown creationID safely skipped.
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await runtime.handle(
                .recycleProvisionedRole(.init(roomID: roomID, runID: runID, roleID: roleID, creationID: creationID)),
                caller: otherCaller
            )
        }
        let unknownResp = try await runtime.handle(
            .recycleProvisionedRole(.init(roomID: roomID, runID: runID, roleID: roleID, creationID: UUID())),
            caller: caller
        )
        if case .skipped = unknownResp.recycleOutcome {} else {
            Issue.record("Expected .skipped for unknown creationID")
        }

        // 3. Unreleased reservation returns `.retryLater`; after release, valid recycle executes once
        //    and duplicate retries are idempotent without re-running recyclePane!
        let beforeRelease = try await runtime.handle(
            .recycleProvisionedRole(.init(roomID: roomID, runID: runID, roleID: roleID, creationID: creationID)),
            caller: caller
        )
        if case .retryLater = beforeRelease.recycleOutcome {} else {
            Issue.record("Expected .retryLater while reservation is unreleased, got \(String(describing: beforeRelease.recycleOutcome))")
        }
        #expect(recycleExecutions.value == 0)
        _ = try await runtime.handle(.releaseReservation(runID: runID), caller: caller)
        let rec1 = try await runtime.handle(
            .recycleProvisionedRole(.init(roomID: roomID, runID: runID, roleID: roleID, creationID: creationID)),
            caller: caller
        )
        let rec2 = try await runtime.handle(
            .recycleProvisionedRole(.init(roomID: roomID, runID: runID, roleID: roleID, creationID: creationID)),
            caller: caller
        )
        #expect(rec1.recycleOutcome == RemoteWorkflowRecycleOutcome.recycled(detail: "Closed on Participant Host."))
        #expect(rec2.recycleOutcome == rec1.recycleOutcome)
        #expect(recycleExecutions.value == 1)

        // 4. Remote post-copy Fork launch failure returns structured forkRecoverySession over wire.
        let forkFailResp = try await runtime.handle(
            .provisionRole(.init(
                roomID: roomID,
                runID: UUID(),
                roleID: roleID,
                roleName: "Reviewer",
                spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(provisionedAgent.target)),
                record: .init(roleID: roleID, creationID: forkCreationID, pluginID: "codex", workingDirectory: "/work/repo", startedAt: now),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                pinnedForkSource: AgentWorkflowPinnedForkSource(provisionedAgent)
            )),
            caller: caller
        )
        #expect(forkFailResp.provisionedInstance == nil)
        #expect(forkFailResp.forkRecoverySession?.sessionID == "ses-remote-fork")
    }

    // MARK: - D5 / D6: Built-In Read-Only Presets, Start Options, Start Room, Fork Pinning & CLI/Orbie

    @Test
    func builtInPresetsNeverPersistBlockEditsAndSupportStartOptionsStartRoomAndForkPinning() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-builtin-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("ledger.json")
        let hostID = UUID(), roomID = UUID()
        let store = AgentWorkflowStore(fileURL: fileURL, hostID: hostID)
        let devObs = makeObservation(pid: 91, paneID: "%1", displayName: "Dev")
        let revObs = makeObservation(pid: 92, paneID: "%2", displayName: "Rev")
        let catalog = try await store.reconcile([devObs, revObs])
        let dev = catalog[0], rev = catalog[1]

        // 1. Dynamic listing returns all 8 built-ins, never persisted into ledger.json.
        let initialSnap = try await store.snapshot()
        #expect(initialSnap.definitions.isEmpty)
        #expect(initialSnap.allDefinitions.count == 8)

        let feature = try #require(initialSnap.definition(id: AgentWorkflowScenario.feature.presetID))
        #expect(feature.isReadOnlyBuiltIn)

        // 2. Edit, delete, and forged isBuiltIn saves are all rejected at Store boundary.
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await store.saveDefinition(feature, expectedRevision: feature.revision)
        }
        await #expect(throws: AgentWorkflowError.self) {
            try await store.deleteDefinition(id: feature.id, expectedRevision: feature.revision)
        }
        var forged = try AgentWorkflowScenario.bugfix.definition(hostID: hostID)
        forged.isBuiltIn = true
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await store.saveDefinition(forged, expectedRevision: nil)
        }

        // 3. definitionAttachments works cleanly for built-in presets.
        let attIDs = try await store.definitionAttachments(id: feature.id, revision: feature.revision)
        #expect(attIDs.isEmpty)

        // 4. Starting built-in preset with presetOptions (commit: true), startRoomID, and Fork .agent pins fork source.
        let reqID = UUID()
        let devRole = feature.agents[0].id
        let revRole = feature.agents[1].id
        let run = try await store.start(
            definitionID: feature.id,
            expectedRevision: feature.revision,
            requestID: reqID,
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            initialInput: .init(text: "Deliver workflow enhancements"),
            roleBindings: [devRole: dev.target],
            roleLaunchSpecs: [
                revRole: .init(
                    pluginID: "codex",
                    destination: .followBoundRole,
                    mode: .fork,
                    forkSource: .agent(rev.target),
                    autoRecycle: true
                ),
            ],
            presetOptions: .init(commit: true),
            startRoomID: roomID
        )
        #expect(run.definition.nodes.last?.name == "Commit")
        #expect(run.roomID == roomID)
        #expect(run.presetOptions == .init(commit: true))
        #expect(run.pinnedForkSources?[revRole]?.agentID == rev.agentID)
        #expect(run.pinnedForkSources?[revRole]?.conversationID == rev.conversationID)
        // Preset definition itself stays unmutated and never persisted to ledger.json.
        let afterStart = try await store.snapshot()
        #expect(afterStart.definitions.isEmpty)
        #expect(afterStart.definition(id: feature.id)?.legacyRoomID == nil)

        // 5. Idempotent retry with exact same options & room succeeds; conflicting options or room fails!
        let retry = try await store.start(
            definitionID: feature.id,
            expectedRevision: feature.revision,
            requestID: reqID,
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            initialInput: .init(text: "Deliver workflow enhancements"),
            roleBindings: [devRole: dev.target],
            roleLaunchSpecs: [
                revRole: .init(
                    pluginID: "codex",
                    destination: .followBoundRole,
                    mode: .fork,
                    forkSource: .agent(rev.target),
                    autoRecycle: true
                ),
            ],
            presetOptions: .init(commit: true),
            startRoomID: roomID
        )
        #expect(retry.id == run.id)

        await #expect(throws: AgentWorkflowError.self) {
            _ = try await store.start(
                definitionID: feature.id,
                expectedRevision: feature.revision,
                requestID: reqID,
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                initialInput: .init(text: "Deliver workflow enhancements"),
                roleBindings: [devRole: dev.target],
                roleLaunchSpecs: [
                    revRole: .init(
                        pluginID: "codex",
                        destination: .followBoundRole,
                        mode: .fork,
                        forkSource: .agent(rev.target),
                        autoRecycle: true
                    ),
                ],
                presetOptions: nil,
                startRoomID: roomID
            )
        }

        // 6. Custom user definition appears BEFORE built-ins, rejects presetOptions, requires startRoomID, and succeeds with startRoomID.
        var custom = try AgentWorkflowScenario.codeReview.definition(hostID: hostID)
        custom.name = "My Custom Review"
        custom.bind(dev.target, to: custom.agents[0].id)
        let savedCustom = try await store.saveDefinition(custom, expectedRevision: nil)
        let ordered = try await store.snapshot().allDefinitions
        #expect(ordered.count == 9)
        #expect(ordered.first?.id == savedCustom.id)
        #expect(ordered.dropFirst().allSatisfy { $0.isReadOnlyBuiltIn })

        await #expect(throws: AgentWorkflowError.self) {
            _ = try await store.start(
                definitionID: savedCustom.id,
                expectedRevision: savedCustom.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                presetOptions: .init(commit: true),
                startRoomID: roomID
            )
        }
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await store.start(
                definitionID: savedCustom.id,
                expectedRevision: savedCustom.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: nil
            )
        }
        let customRun = try await store.start(
            definitionID: savedCustom.id,
            expectedRevision: savedCustom.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [savedCustom.agents[0].id: rev.target],
            startRoomID: roomID
        )
        #expect(customRun.roomID == roomID)
    }

    @Test
    @MainActor
    func operatorCLIGatesEnhancementsForOlderRemoteHostsAndForwardsPresetOptions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-cli-enhancements-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID(), roomID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let devObs = makeObservation(pid: 95, paneID: "%1", displayName: "Dev")
        let revObs = makeObservation(pid: 96, paneID: "%2", displayName: "Rev")
        let catalog = try await store.reconcile([devObs, revObs])
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [devObs, revObs] },
            schedule: { _ in },
            verifyRoomMembership: { _, _ in },
            now: { now }
        )
        let authorizer = CLICallerAuthorizer(
            isOperatorCLIEnabled: { true },
            managedAgents: { ManagedAgentProcessSnapshot(agents: []) },
            confirmOperator: { _, _, _ in .approved }
        )
        let feature = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID)
        let bindings = try JSONDecoder().decode(
            JSONValue.self,
            from: JSONEncoder().encode([
                feature.agents[0].id.uuidString: catalog[0].target,
                feature.agents[1].id.uuidString: catalog[1].target,
            ])
        )
        let startParams: [String: JSONValue] = [
            "id": .string(feature.id.uuidString),
            "revision": .int(feature.revision),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string("2030-01-01T00:00:00Z"),
            "role_bindings": bindings,
            "commit": .bool(true),
            "room_id": .string(roomID.uuidString),
        ]

        let operatorPeer = try #require(PluginIngressPeer.capture(peerPID: 999, userID: 501) { _ in
            .init(processID: 999, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0)
        })

        // Older remote Host lacking supportsWorkflowEnhancements rejects before dispatch.
        let blocked = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "1", method: "workflow.start", params: startParams),
            peer: operatorPeer,
            authorizer: authorizer,
            hostLabel: "Old Mac",
            resolveHostID: { hostID },
            perform: { _, _ in throw AgentWorkflowError("Must not reach Host") },
            supportsRoomWorkflows: true,
            supportsWorkflowEnhancements: false
        )
        #expect(!blocked.ok && blocked.error?.code == "unsupported_on_remote_host")

        // Updated Host forwards commit + room_id and creates Run with Commit step and roomID!
        let allowed = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "2", method: "workflow.start", params: startParams),
            peer: operatorPeer,
            authorizer: authorizer,
            hostLabel: nil,
            resolveHostID: { hostID },
            perform: { command, name in try await service.handle(command, operatorName: name) },
            supportsRoomWorkflows: true,
            supportsWorkflowEnhancements: true
        )
        #expect(allowed.ok, "\(allowed.error?.message ?? "")")
        let startedRun = try #require(try await store.snapshot().runs.first)
        #expect(startedRun.definition.nodes.last?.name == "Commit")
        #expect(startedRun.roomID == roomID)

        // R14: workflow.validate rejects built-in preset JSON while accepting a duplicated custom copy.
        let builtInJSON = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(feature))
        let validateBuiltIn = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "3", method: "workflow.validate", params: ["definition": builtInJSON]),
            peer: operatorPeer,
            authorizer: authorizer,
            hostLabel: nil,
            resolveHostID: { hostID },
            perform: { _, _ in throw AgentWorkflowError("Should not invoke Host") },
            supportsRoomWorkflows: true,
            supportsWorkflowEnhancements: true
        )
        #expect(!validateBuiltIn.ok && validateBuiltIn.error?.code == "invalid_params")

        let customCopy = feature.duplicated()
        let customJSON = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(customCopy))
        let validateCopy = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "4", method: "workflow.validate", params: ["definition": customJSON]),
            peer: operatorPeer,
            authorizer: authorizer,
            hostLabel: nil,
            resolveHostID: { hostID },
            perform: { _, _ in throw AgentWorkflowError("Should not invoke Host") },
            supportsRoomWorkflows: true,
            supportsWorkflowEnhancements: true
        )
        #expect(validateCopy.ok, "\(validateCopy.error?.message ?? "")")
    }

    // MARK: - Review Round 1 Regressions (R1–R14)

    @Test
    @MainActor
    func recycleLocalProvisionedPaneEnforcesPositiveVerificationAndAtomicCloseGuards() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-r3-recycle-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID(), runID = UUID(), creationID = UUID()
        let sessionUUID = UUID(), windowUUID = UUID(), paneUUID = UUID()
        let wsIdentity = WorkspacePaneIdentity(serverID: "1:500", sessionID: sessionUUID, windowID: windowUUID, paneID: paneUUID)
        let sep = String(PaneInfo.fieldSeparator)
        let paneRow = [
            "%12", "Work", "1", "0", "codex", "/work/repo", "120", "40", "1", "codex", "", "codex",
            "1", "", "", "", "@2", "1:500", sessionUUID.uuidString, windowUUID.uuidString, paneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let liveObs = LockIsolated<[AgentWorkflowObservation]>([])
        let killCalls = LockIsolated<[[String]]>([])
        let onDisplayMessage = LockIsolated<(@Sendable () -> Void)?>(nil)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes") {
                    if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                        let row = "1:500\u{1f}%12\u{1f}\(creationID.uuidString)\u{1f}/work/repo\n"
                        return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((paneRow + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    onDisplayMessage.value?()
                    let row = "1:500\u{1f}%12\u{1f}\(paneUUID.uuidString)\n"
                    return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                }
                if arguments.contains(where: { $0.contains("kill-pane") }) {
                    killCalls.withValue { $0.append(arguments) }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                try await MainActor.run {
                    try launch {
                        if arguments.contains(where: { $0.contains("kill-pane") }) {
                            killCalls.withValue { $0.append(arguments) }
                        }
                    }
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let gate = AgentWorkflowInputGate(now: { now })
            coordinator.agentWorkflowInputGate = gate
            let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID, inputGate: gate)
            coordinator.agentWorkflowStore = store
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in liveObs.value }
            coordinator.agentWorkflowService = AgentWorkflowService(
                store: store,
                scan: { _ in liveObs.value },
                schedule: { _ in },
                now: { now }
            )

            // R1a: Unbound launching role whose live Agent is missing (shell fallback) MUST NOT be killed.
            liveObs.setValue([])
            let missingOutcome = await coordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: runID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: nil,
                boundProcessRuntimeID: nil,
                boundConversationID: nil,
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            if case .skipped = missingOutcome {} else { Issue.record("Expected .skipped for missing unbound live Agent") }
            #expect(killCalls.value.isEmpty)

            // R1b: Unbound role with .unavailable readiness MUST NOT be killed.
            let unavailObs = AgentWorkflowObservation(
                pluginID: "codex",
                processID: 120,
                processRuntimeID: "rt-120",
                workspacePane: wsIdentity,
                paneID: "%12",
                conversationID: "conv-120",
                displayName: "Worker",
                workingDirectory: "/work/repo",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .unavailable
            )
            liveObs.setValue([unavailObs])
            let unavailOutcome = await coordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: runID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: nil,
                boundProcessRuntimeID: nil,
                boundConversationID: nil,
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            if case .skipped = unavailOutcome {} else { Issue.record("Expected .skipped for .unavailable unbound Agent") }
            #expect(killCalls.value.isEmpty)

            // R1c: Unbound role with capabilityIssue != nil MUST NOT be killed.
            let capIssueObs: AgentWorkflowObservation = {
                var copy = unavailObs
                copy.readiness = .ready
                copy.capabilityIssue = "Hook unverified"
                return copy
            }()
            liveObs.setValue([capIssueObs])
            let capIssueOutcome = await coordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: runID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: nil,
                boundProcessRuntimeID: nil,
                boundConversationID: nil,
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            if case .skipped = capIssueOutcome {} else { Issue.record("Expected .skipped for capabilityIssue unbound Agent") }
            #expect(killCalls.value.isEmpty)

            // R1d: Bound role with non-empty boundConversationID when live conversationID is empty MUST NOT be killed.
            let emptyConvObs: AgentWorkflowObservation = {
                var copy = capIssueObs
                copy.capabilityIssue = nil
                copy.conversationID = ""
                return copy
            }()
            liveObs.setValue([emptyConvObs])
            let boundAgentID = AgentID(hostID: hostID, paneID: paneUUID)
            let emptyConvOutcome = await coordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: runID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: boundAgentID,
                boundProcessRuntimeID: "rt-120",
                boundConversationID: "conv-120",
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            if case .skipped = emptyConvOutcome {} else { Issue.record("Expected .skipped when live conversationID is empty") }
            #expect(killCalls.value.isEmpty)

            // R1e (Round 2): Unbound launching role with nil processRuntimeID MUST NOT close even if live Agent is .ready.
            let healthyObs: AgentWorkflowObservation = {
                var copy = emptyConvObs
                copy.conversationID = "conv-120"
                return copy
            }()
            liveObs.setValue([healthyObs])
            let unboundNoRuntimeOutcome = await coordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: runID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: nil,
                boundProcessRuntimeID: nil,
                boundConversationID: nil,
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            if case .skipped = unboundNoRuntimeOutcome {} else { Issue.record("Expected .skipped for unbound role without recorded runtimeID") }
            #expect(killCalls.value.isEmpty)

            // R1f (Round 2): Unbound launching role whose original process ("rt-120") was replaced by a same-engine
            // .ready process ("rt-999") MUST NOT close!
            let replacedObs = AgentWorkflowObservation(
                pluginID: "codex",
                processID: 999,
                processRuntimeID: "rt-999",
                workspacePane: wsIdentity,
                paneID: "%12",
                conversationID: "conv-999",
                displayName: "Replaced Worker",
                workingDirectory: "/work/repo",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            liveObs.setValue([replacedObs])
            let replacedOutcome = await coordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: runID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: nil,
                boundProcessRuntimeID: "rt-120",
                boundConversationID: nil,
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            if case .skipped = replacedOutcome {} else { Issue.record("Expected .skipped when unbound launching process was replaced") }
            #expect(killCalls.value.isEmpty)

            // R1g (Round 2): Store records first observed processRuntimeID write-once, propagates it to
            // pendingAutoRecycles on terminal transition, refuses post-End backfill, and latches .skipped on process change.
            let r1DevRole = UUID(), r1RevRole = UUID()
            let r1Node1 = AgentWorkflowNode(name: "Dev", agentInstanceID: r1DevRole)
            let r1Node2 = AgentWorkflowNode(name: "Rev", agentInstanceID: r1RevRole)
            let r1DevObs = makeObservation(pid: 121, paneID: "%1", displayName: "Dev")
            let r1Catalog = try await store.reconcile([r1DevObs])
            var r1Def = AgentWorkflowDefinition(
                name: "R1 Provenance",
                hostID: hostID,
                nodes: [r1Node1, r1Node2],
                edges: [.init(source: r1Node1.id, target: r1Node2.id)],
                entryNodeID: r1Node1.id,
                participants: [.init(agentInstanceID: r1DevRole, name: "Dev"), .init(agentInstanceID: r1RevRole, name: "Rev")]
            )
            r1Def.usesRoles = true
            r1Def.bind(r1Catalog[0].target, to: r1DevRole)
            r1Def.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, autoRecycle: true), for: r1RevRole)
            let r1Saved = try await store.saveDefinition(r1Def, expectedRevision: nil)

            let r1RunA = try await store.start(definitionID: r1Saved.id, expectedRevision: r1Saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            let r1CreationA = UUID()
            _ = try await store.update(runID: r1RunA.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: r1RevRole, creationID: r1CreationA, pluginID: "codex", workingDirectory: "/work/repo", now: now)
                try execution.recordProvisionedRolePane(roleID: r1RevRole, paneID: "%12", serverID: "1:500", workingDirectory: "/work/repo")
            }
            try await store.recordObservedProvisionedProcessIfLaunching(runID: r1RunA.id, roleID: r1RevRole, expectedCreationID: r1CreationA, processRuntimeID: "rt-120")
            try await store.recordObservedProvisionedProcessIfLaunching(runID: r1RunA.id, roleID: r1RevRole, expectedCreationID: r1CreationA, processRuntimeID: "rt-999")
            _ = try await store.update(runID: r1RunA.id) { $0.end() }
            let queuedA = try await store.pendingAutoRecycles().first { $0.creationID == r1CreationA }
            #expect(queuedA?.boundProcessRuntimeID == "rt-120")

            let r1RunB = try await store.start(definitionID: r1Saved.id, expectedRevision: r1Saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            let r1CreationB = UUID()
            _ = try await store.update(runID: r1RunB.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: r1RevRole, creationID: r1CreationB, pluginID: "codex", workingDirectory: "/work/repo", now: now)
                try execution.recordProvisionedRolePane(roleID: r1RevRole, paneID: "%12", serverID: "1:500", workingDirectory: "/work/repo")
            }
            try await store.markProvisionedRoleProcessChanged(runID: r1RunB.id, roleID: r1RevRole, expectedCreationID: r1CreationB)
            _ = try await store.update(runID: r1RunB.id) { $0.end() }
            #expect(try await store.pendingAutoRecycles().contains(where: { $0.creationID == r1CreationB }) == false)
            let r1EndedB = try #require(try await store.snapshot().runs.first { $0.id == r1RunB.id })
            #expect(r1EndedB.provisionedRoles?[r1RevRole]?.recycleStatus == .skipped)

            let r1RunC = try await store.start(definitionID: r1Saved.id, expectedRevision: r1Saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            let r1CreationC = UUID()
            _ = try await store.update(runID: r1RunC.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: r1RevRole, creationID: r1CreationC, pluginID: "codex", workingDirectory: "/work/repo", now: now)
                try execution.recordProvisionedRolePane(roleID: r1RevRole, paneID: "%12", serverID: "1:500", workingDirectory: "/work/repo")
            }
            _ = try await store.update(runID: r1RunC.id) { $0.end() }
            try await store.recordObservedProvisionedProcessIfLaunching(runID: r1RunC.id, roleID: r1RevRole, expectedCreationID: r1CreationC, processRuntimeID: "rt-late")
            let queuedC = try await store.pendingAutoRecycles().first { $0.creationID == r1CreationC }
            #expect(queuedC?.boundProcessRuntimeID == nil)

            // R3a: Concurrent human edit arriving during close preparation (display-message) aborts killPane!
            liveObs.setValue([healthyObs])
            onDisplayMessage.setValue {
                _ = gate.admitEdit(paneID: "%12")
            }
            let raceEditOutcome = await coordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: runID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: boundAgentID,
                boundProcessRuntimeID: "rt-120",
                boundConversationID: "conv-120",
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            if case .skipped = raceEditOutcome {} else { Issue.record("Expected .skipped when human edit races killPane") }
            #expect(killCalls.value.isEmpty)

            // R3b: Concurrent workflow reservation claim during close preparation aborts killPane!
            let freshGate = AgentWorkflowInputGate(now: { now })
            coordinator.agentWorkflowInputGate = freshGate
            let claimID = UUID()
            onDisplayMessage.setValue {
                _ = freshGate.tryClaimLocalWorkflowAgents([boundAgentID], claimID: claimID)
            }
            let raceClaimOutcome = await coordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: runID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: boundAgentID,
                boundProcessRuntimeID: "rt-120",
                boundConversationID: "conv-120",
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            freshGate.releaseLocalWorkflowClaim(claimID: claimID)
            if case .skipped = raceClaimOutcome {} else { Issue.record("Expected .skipped when new workflow claim races killPane") }
            #expect(killCalls.value.isEmpty)

            // Preserved path: healthy bound idle .ready tab with no edits or reservations closes once with @ctrlx-creation-id guard.
            onDisplayMessage.setValue(nil)
            let okOutcome = await coordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: runID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: boundAgentID,
                boundProcessRuntimeID: "rt-120",
                boundConversationID: "conv-120",
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            if case .recycled = okOutcome {} else { Issue.record("Expected .recycled for verified idle tab, got \(okOutcome)") }
            #expect(killCalls.value.count == 1)
            #expect(killCalls.value.first?.joined(separator: " ").contains("#{@ctrlx-creation-id},\(creationID.uuidString)") == true)
        }
    }

    @Test
    func busyAgentAtEndTimePermanentlySkipsAutoRecycleLocalAndRemote() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-busy-end-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID(), remoteHostID = UUID(), roomID = UUID()
        let gate = AgentWorkflowInputGate(now: { now })
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID, inputGate: gate)
        let devObs = makeObservation(pid: 201, paneID: "%1", displayName: "Dev", readiness: .ready)
        let revObsReady = makeObservation(pid: 202, paneID: "%2", displayName: "Rev", readiness: .ready)
        let revObsBusy: AgentWorkflowObservation = {
            var copy = revObsReady
            copy.readiness = .busy
            return copy
        }()
        let catalog = try await store.reconcile([devObs, revObsReady])
        let dev = catalog[0], rev = catalog[1]

        let devRole = UUID(), revRole = UUID()
        let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
        let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
        var def = AgentWorkflowDefinition(
            name: "R2 Busy End",
            hostID: hostID,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
        )
        def.usesRoles = true
        def.bind(dev.target, to: devRole)
        def.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole, autoRecycle: true), for: revRole)
        let saved = try await store.saveDefinition(def, expectedRevision: nil)
        let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        _ = try await store.update(runID: run.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: revRole, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: revRole, paneID: rev.paneID, serverID: rev.workspacePane.serverID, workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: revRole, instance: rev)
        }

        // Local R2: Agent is .busy at the moment End runs -> store latches .skipped BEFORE enqueue,
        // and even after Agent becomes .ready later, performAutoRecycle is NEVER called!
        let isBusy = LockIsolated(true)
        let recycleCalls = LockIsolated(0)
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [devObs, isBusy.value ? revObsBusy : revObsReady] },
            schedule: { _ in },
            performAutoRecycle: { _ in
                recycleCalls.withValue { $0 += 1 }
                return .recycled(detail: "Should never close")
            },
            now: { now }
        )
        let snapBeforeEnd = try #require(try await store.snapshot().runs.first { $0.id == run.id })
        _ = try await service.end(runID: run.id, expectedRevision: snapBeforeEnd.revision)
        #expect(recycleCalls.value == 0)
        #expect(try await store.pendingAutoRecycles().isEmpty)
        let ended = try #require(try await store.snapshot().runs.first { $0.id == run.id })
        #expect(ended.provisionedRoles?[revRole]?.recycleStatus == .skipped)
        #expect(ended.provisionedRoles?[revRole]?.recycleDetail?.contains("busy") == true)

        // Agent turns .ready later -> checkActiveRuns MUST NOT close it.
        isBusy.setValue(false)
        try await service.checkActiveRuns()
        #expect(recycleCalls.value == 0)

        // R3 synchronous human-edit check in store.commit: human edit recorded on gate BEFORE async store persistence
        // prevents auto-recycle enqueue immediately when End runs.
        let run2 = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        _ = try await store.update(runID: run2.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: revRole, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: revRole, paneID: rev.paneID, serverID: rev.workspacePane.serverID, workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: revRole, instance: rev)
        }
        _ = gate.admitEdit(paneID: rev.paneID)
        let run2Snap = try #require(try await store.snapshot().runs.first { $0.id == run2.id })
        _ = try await service.end(runID: run2.id, expectedRevision: run2Snap.revision)
        let ended2 = try #require(try await store.snapshot().runs.first { $0.id == run2.id })
        #expect(ended2.provisionedRoles?[revRole]?.recycleStatus == .skipped)
        #expect(ended2.provisionedRoles?[revRole]?.humanTakenOver == true)
        #expect(recycleCalls.value == 0)

        // Remote Participant R2: releaseReservation while remote Agent is .busy latches .skipped durably,
        // so recycleProvisionedRole arriving after Agent finishes NEVER closes it.
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: dir.appendingPathComponent("delegated.json"), hostID: remoteHostID, now: { now })
        let remoteObsReady = makeObservation(pid: 203, paneID: "%3", displayName: "Remote Rev", readiness: .ready)
        let remoteInstReady = remoteObsReady.instance(hostID: remoteHostID, id: UUID())
        let remoteInstBusy: AgentWorkflowInstance = {
            var copy = remoteInstReady
            copy.readiness = .busy
            return copy
        }()
        let remoteIsBusy = LockIsolated(true)
        let remoteRecycleCalls = LockIsolated(0)
        let caller = DelegatedWorkflowCaller(pairID: "coord-r2", publicKey: "pk", keyID: "kid")
        let remoteRunID = UUID(), remoteCreationID = UUID()
        let runtime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: AgentWorkflowInputGate(now: { now }),
            temporaryDirectory: dir.appendingPathComponent("tmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [remoteInstReady.agentID] },
            bindProvisionedMember: { _, _ in },
            localOccupiedAgents: { [] },
            refreshCatalog: { [remoteIsBusy.value ? remoteInstBusy : remoteInstReady] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provisionRole: { _, _, _, onPaneCreated in
                try await onPaneCreated(remoteInstReady.paneID, remoteInstReady.workspacePane.serverID, remoteInstReady.workingDirectory)
                return .init(instance: remoteInstReady, launchedModelSelection: nil)
            },
            recyclePane: { _, _ in
                remoteRecycleCalls.withValue { $0 += 1 }
                return .recycled(detail: "Should not close")
            },
            now: { now }
        )
        _ = try await runtime.handle(
            .provisionRole(.init(
                roomID: roomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "codex", destination: .followBoundRole, autoRecycle: true),
                record: .init(roleID: revRole, creationID: remoteCreationID, pluginID: "codex", workingDirectory: "/work/repo", startedAt: now, autoRecycle: true),
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )),
            caller: caller
        )
        // Release while busy -> durably latches .skipped.
        _ = try await runtime.handle(.releaseReservation(runID: remoteRunID), caller: caller)
        // Remote Agent becomes idle later -> recycleProvisionedRole MUST still return .skipped with 0 closes!
        remoteIsBusy.setValue(false)
        let recResp = try await runtime.handle(
            .recycleProvisionedRole(.init(roomID: roomID, runID: remoteRunID, roleID: revRole, creationID: remoteCreationID)),
            caller: caller
        )
        if case let .skipped(reason) = recResp.recycleOutcome {
            #expect(reason.contains("busy"))
        } else {
            Issue.record("Expected .skipped from Participant Host, got \(String(describing: recResp.recycleOutcome))")
        }
        #expect(remoteRecycleCalls.value == 0)
    }

    @Test
    func delegatedRuntimeEnforcesAutoRecycleOptInRoomMembershipAndDurableForkRecovery() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r4-r5-r7-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("delegated.json")
        let hostID = UUID(), roomID = UUID(), runID = UUID(), roleID = UUID()
        let caller = DelegatedWorkflowCaller(pairID: "coord-1", publicKey: "pk-1", keyID: "kid-1")
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: fileURL, hostID: hostID, now: { now })
        let sourceAgent = makeObservation(pid: 301, paneID: "%1", displayName: "Source").instance(hostID: hostID, id: UUID())
        let createdAgent = makeObservation(pid: 302, paneID: "%2", displayName: "Child").instance(hostID: hostID, id: UUID())
        let roomMemberIDs = LockIsolated<Set<AgentID>>([sourceAgent.agentID])
        let provisionAttempts = LockIsolated(0)
        let recycleCalls = LockIsolated(0)
        let removeMemberBeforeVerify = LockIsolated(false)
        let failForkCreationID = UUID()
        let nonRecycleCreationID = UUID()
        let concurrentCreationID = UUID()

        let runtime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: AgentWorkflowInputGate(now: { now }),
            temporaryDirectory: dir.appendingPathComponent("tmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in roomMemberIDs.value },
            bindProvisionedMember: { _, _ in },
            localOccupiedAgents: { [] },
            refreshCatalog: { [sourceAgent, createdAgent] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provisionRole: { req, _, verifyBeforeLaunch, onPaneCreated in
                provisionAttempts.withValue { $0 += 1 }
                if req.record.creationID == concurrentCreationID {
                    try await Task.sleep(for: .milliseconds(80))
                }
                if removeMemberBeforeVerify.value {
                    roomMemberIDs.setValue([])
                    try await verifyBeforeLaunch()
                }
                if req.record.creationID == failForkCreationID {
                    throw AgentForkService.WorkflowForkCreatedSessionError(
                        underlyingMessage: "Window creation failed after copy",
                        createdSession: .init(sessionID: "ses-r7-remote", targetAccountLabel: "Codex", recoveryCommand: "codex resume ses-r7-remote")
                    )
                }
                try await onPaneCreated(createdAgent.paneID, createdAgent.workspacePane.serverID, createdAgent.workingDirectory)
                return .init(instance: createdAgent, launchedModelSelection: nil)
            },
            recyclePane: { _, _ in
                recycleCalls.withValue { $0 += 1 }
                return .recycled(detail: "Closed")
            },
            now: { now }
        )

        // R4: Provision with autoRecycle == false -> recycleProvisionedRole MUST be skipped without closing,
        // and replaying .provisionRole with autoRecycle == true MUST be rejected without mutating stored opt-in!
        _ = try await runtime.handle(
            .provisionRole(.init(
                roomID: roomID,
                runID: runID,
                roleID: roleID,
                roleName: "Dev",
                spec: .init(pluginID: "codex", destination: .followBoundRole, autoRecycle: false),
                record: .init(roleID: roleID, creationID: nonRecycleCreationID, pluginID: "codex", workingDirectory: "/work/repo", startedAt: now, autoRecycle: false),
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )),
            caller: caller
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await runtime.handle(
                .provisionRole(.init(
                    roomID: roomID,
                    runID: runID,
                    roleID: roleID,
                    roleName: "Dev",
                    spec: .init(pluginID: "codex", destination: .followBoundRole, autoRecycle: true),
                    record: .init(roleID: roleID, creationID: nonRecycleCreationID, pluginID: "codex", workingDirectory: "/work/repo", startedAt: now, autoRecycle: true),
                    authorizationExpiresAt: now.addingTimeInterval(3_600)
                )),
                caller: caller
            )
        }
        let persistedNonRecycle = try await delegatedStore.provisionedPane(creationID: nonRecycleCreationID, coordinatorPairID: caller.pairID, runID: runID)
        #expect(persistedNonRecycle?.autoRecycle == false)
        let r4Resp = try await runtime.handle(
            .recycleProvisionedRole(.init(roomID: roomID, runID: runID, roleID: roleID, creationID: nonRecycleCreationID)),
            caller: caller
        )
        if case .skipped = r4Resp.recycleOutcome {} else { Issue.record("Expected .skipped for autoRecycle=false pane") }
        #expect(recycleCalls.value == 0)

        // R5a: Fork source removed from Room before provisionRole -> rejected with 0 provision attempts.
        let attemptsBeforeR5 = provisionAttempts.value
        roomMemberIDs.setValue([])
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await runtime.handle(
                .provisionRole(.init(
                    roomID: roomID,
                    runID: runID,
                    roleID: roleID,
                    roleName: "Rev",
                    spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(sourceAgent.target)),
                    record: .init(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/repo", startedAt: now),
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    pinnedForkSource: AgentWorkflowPinnedForkSource(sourceAgent)
                )),
                caller: caller
            )
        }
        #expect(provisionAttempts.value == attemptsBeforeR5)

        // R5c (Round 2): `.role` Fork with conflicting pinnedForkSource (in Room) vs forkSource (outside Room)
        // MUST reject before launching; `.role` Fork whose forkSource is outside the Room MUST also reject!
        let outsiderAgent = makeObservation(pid: 303, paneID: "%3", displayName: "Outsider").instance(hostID: hostID, id: UUID())
        let upstreamRoleID = UUID()
        roomMemberIDs.setValue([sourceAgent.agentID])
        let attemptsBeforeR5Role = provisionAttempts.value
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await runtime.handle(
                .provisionRole(.init(
                    roomID: roomID,
                    runID: runID,
                    roleID: roleID,
                    roleName: "Rev",
                    spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(upstreamRoleID)),
                    record: .init(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/repo", startedAt: now),
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    forkSource: outsiderAgent,
                    pinnedForkSource: AgentWorkflowPinnedForkSource(sourceAgent)
                )),
                caller: caller
            )
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await runtime.handle(
                .provisionRole(.init(
                    roomID: roomID,
                    runID: runID,
                    roleID: roleID,
                    roleName: "Rev",
                    spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(upstreamRoleID)),
                    record: .init(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/repo", startedAt: now),
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    forkSource: outsiderAgent,
                    pinnedForkSource: nil
                )),
                caller: caller
            )
        }
        #expect(provisionAttempts.value == attemptsBeforeR5Role)
        // Preserved path: `.role` Fork with in-Room `forkSource` succeeds!
        let validRoleForkResp = try await runtime.handle(
            .provisionRole(.init(
                roomID: roomID,
                runID: runID,
                roleID: roleID,
                roleName: "Rev",
                spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(upstreamRoleID)),
                record: .init(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/repo", startedAt: now),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                forkSource: sourceAgent,
                pinnedForkSource: nil
            )),
            caller: caller
        )
        #expect(validRoleForkResp.provisionedInstance?.agentID == createdAgent.agentID)

        // R5b: Fork source removed between initial check and verifyBeforeLaunch -> rejected inside verifyBeforeLaunch.
        roomMemberIDs.setValue([sourceAgent.agentID])
        removeMemberBeforeVerify.setValue(true)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await runtime.handle(
                .provisionRole(.init(
                    roomID: roomID,
                    runID: runID,
                    roleID: roleID,
                    roleName: "Rev",
                    spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(sourceAgent.target)),
                    record: .init(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/repo", startedAt: now),
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    pinnedForkSource: AgentWorkflowPinnedForkSource(sourceAgent)
                )),
                caller: caller
            )
        }
        removeMemberBeforeVerify.setValue(false)
        roomMemberIDs.setValue([sourceAgent.agentID])

        // R7a: Post-copy Fork failure persists forkRecoverySession on Participant Host; retry (even after store reload)
        // returns cached recovery session without re-running provisionRole!
        let attemptsBeforeR7 = provisionAttempts.value
        let forkReq = RemoteWorkflowProvisionRequest(
            roomID: roomID,
            runID: runID,
            roleID: roleID,
            roleName: "Rev",
            spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(sourceAgent.target)),
            record: .init(roleID: roleID, creationID: failForkCreationID, pluginID: "codex", workingDirectory: "/work/repo", startedAt: now),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            pinnedForkSource: AgentWorkflowPinnedForkSource(sourceAgent)
        )
        let firstFail = try await runtime.handle(.provisionRole(forkReq), caller: caller)
        #expect(firstFail.forkRecoverySession?.sessionID == "ses-r7-remote")
        #expect(provisionAttempts.value == attemptsBeforeR7 + 1)

        // Reload store from disk to verify persistence across Participant restart.
        let reloadedStore = AgentWorkflowDelegatedStore(fileURL: fileURL, hostID: hostID, now: { now })
        let reloadedRuntime = AgentWorkflowDelegatedRuntime(
            delegatedStore: reloadedStore,
            gate: AgentWorkflowInputGate(now: { now }),
            temporaryDirectory: dir.appendingPathComponent("tmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [sourceAgent.agentID] },
            bindProvisionedMember: { _, _ in },
            localOccupiedAgents: { [] },
            refreshCatalog: { [sourceAgent] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provisionRole: { _, _, _, _ in
                Issue.record("Retry after persisted forkRecoverySession must not re-run provisionRole")
                throw AgentWorkflowError("Unexpected duplicate fork")
            },
            now: { now }
        )
        let retryResp = try await reloadedRuntime.handle(.provisionRole(forkReq), caller: caller)
        #expect(retryResp.forkRecoverySession?.sessionID == "ses-r7-remote")

        // R7b: Concurrent duplicate creationID request is rejected while first launch is in flight.
        let concurrentReq = RemoteWorkflowProvisionRequest(
            roomID: roomID,
            runID: runID,
            roleID: roleID,
            roleName: "Concurrent",
            spec: .init(pluginID: "codex", destination: .followBoundRole),
            record: .init(roleID: roleID, creationID: concurrentCreationID, pluginID: "codex", workingDirectory: "/work/repo", startedAt: now),
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        async let firstCall = runtime.handle(.provisionRole(concurrentReq), caller: caller)
        try await Task.sleep(for: .milliseconds(15))
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await runtime.handle(.provisionRole(concurrentReq), caller: caller)
        }
        _ = try await firstCall
    }

    @Test
    @MainActor
    func delegatedProvisioningContextUsesStartPinnedForkSourceAndFailsClosedWhenMissing() {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            let hostB = UUID(), roomID = UUID(), runID = UUID(), roleID = UUID()
            let sourceA = makeObservation(pid: 401, paneID: "%1", displayName: "Src", conversationID: "conv-A").instance(hostID: hostB, id: UUID())
            var sourceB = sourceA
            sourceB.conversationID = "conv-B"
            let pinnedA = AgentWorkflowPinnedForkSource(sourceA)

            // R6: Explicit pinnedForkSource (session A) is preserved even if forkSource were mutated to session B.
            let reqWithPin = RemoteWorkflowProvisionRequest(
                roomID: roomID,
                runID: runID,
                roleID: roleID,
                roleName: "Rev",
                spec: .init(pluginID: "codex", destination: .followBoundRole, hostID: hostB, mode: .fork, forkSource: .agent(sourceA.target)),
                record: .init(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/repo", startedAt: now),
                forkSource: sourceB,
                pinnedForkSource: pinnedA
            )
            let ctxWithPin = coordinator.makeDelegatedProvisioningContext(reqWithPin, localHostID: hostB, panes: [])
            #expect(ctxWithPin.run.pinnedForkSources?[roleID] == pinnedA)
            #expect(ctxWithPin.run.pinnedForkSources?[roleID]?.conversationID == "conv-A")

            // R6: Omitting pinnedForkSource for `.agent` Fork does NOT fabricate a pin from mutable forkSource (fails closed).
            let reqWithoutPin = RemoteWorkflowProvisionRequest(
                roomID: roomID,
                runID: runID,
                roleID: roleID,
                roleName: "Rev",
                spec: .init(pluginID: "codex", destination: .followBoundRole, hostID: hostB, mode: .fork, forkSource: .agent(sourceA.target)),
                record: .init(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/repo", startedAt: now),
                forkSource: sourceB,
                pinnedForkSource: nil
            )
            let ctxWithoutPin = coordinator.makeDelegatedProvisioningContext(reqWithoutPin, localHostID: hostB, panes: [])
            #expect(ctxWithoutPin.run.pinnedForkSources?[roleID] == nil)
        }
    }

    @Test
    @MainActor
    func workflowForkWithCustomModelAndNilProviderInheritsSourceProvider() async throws {
        let wsIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sourcePane = PaneState(
            paneId: "%1",
            sessionName: "work",
            tmuxWindowId: "@1",
            currentPath: "/work/repo",
            agentSession: .init(paneId: "%1", pluginID: "codex"),
            claudeSessionID: UUID().uuidString,
            workspaceIdentity: wsIdentity
        )
        let source = try #require(AgentForkSource(pane: sourcePane))
        let core = WorkflowForkTestCore(forkHasSideEffects: false)
        let customSelection = AgentModelSelection(model: "gpt-5.4", effort: "high")

        let service = AgentForkService(
            source: { $0 == source.paneID ? source : nil },
            core: { _ in core },
            refresh: { },
            inherit: { src, dir in
                try await core.commandForFork(sessionID: src.sessionID, projectPath: dir)
            },
            sourceInvocationWithOptions: { _, _, _ in
                AgentResumeInvocation(executable: "/usr/local/bin/codex", arguments: [], providerID: "custom-pro")
            },
            launch: { _, _, _, _, _, _ in "%2" },
            launchForWorkflow: { _, _, _, prep, _, _ in
                .init(paneID: "%3", serverID: "srv-1", workingDirectory: prep.workingDirectory ?? "/work/repo")
            }
        )

        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
        } operation: {
            // R8: targetProviderID == nil + custom model must inherit source's providerID ("custom-pro"), NOT nil!
            try await service.validateWorkflowFork(
                source: source,
                expectedWorkspacePane: wsIdentity,
                projectPath: "/work/repo",
                targetProviderID: nil,
                modelPolicy: .custom,
                modelSelection: customSelection
            )
            #expect(await core.lastValidatedTargetProviderID == "custom-pro")

            _ = try await service.forkForWorkflow(
                source: source,
                expectedWorkspacePane: wsIdentity,
                options: .init(
                    creationID: UUID(),
                    workingDirectory: "/work/repo",
                    targetSession: nil,
                    preferredRoomName: nil,
                    targetProviderID: nil,
                    modelPolicy: .custom,
                    modelSelection: customSelection,
                    extraLaunchEnvironment: [:],
                    trustLease: nil,
                    verifyBeforeLaunch: { },
                    fallbackTitleName: "Codex",
                    extraPluginPlaceholderNames: ["codex"]
                )
            )
            #expect(await core.lastForkTargetProviderID == "custom-pro")
        }
    }

    @Test
    func legacyViewerWithoutEnhancementsVersionIsIsolatedFromBuiltInsAndEnhancedDefinitions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r9-legacy-viewer-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let devObs = makeObservation(pid: 501, paneID: "%1", displayName: "Dev")
        let revObs = makeObservation(pid: 502, paneID: "%2", displayName: "Rev")
        let catalog = try await store.reconcile([devObs, revObs])
        let service = AgentWorkflowService(store: store, scan: { _ in [devObs, revObs] }, schedule: { _ in }, now: { now })

        // Create 1 plain legacy Fresh definition and 1 enhanced (Fork + autoRecycle) definition.
        var plainDef = try AgentWorkflowScenario.bugfix.definition(hostID: hostID)
        plainDef.name = "Legacy Plain"
        plainDef.bind(catalog[0].target, to: plainDef.agents[0].id)
        plainDef.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole), for: plainDef.agents[1].id)
        let savedPlain = try await store.saveDefinition(plainDef, expectedRevision: nil)

        var enhancedDef = try AgentWorkflowScenario.bugfix.definition(hostID: hostID)
        enhancedDef.name = "Enhanced Fork"
        enhancedDef.bind(catalog[0].target, to: enhancedDef.agents[0].id)
        enhancedDef.setLaunchSpec(
            .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .role(enhancedDef.agents[0].id), autoRecycle: true),
            for: enhancedDef.agents[1].id
        )
        let savedEnhanced = try await store.saveDefinition(enhancedDef, expectedRevision: nil)

        // Legacy Viewer (workflowEnhancementsVersion == nil) sees ONLY plainDef — built-ins & enhancedDef hidden!
        let legacyList = try await service.handle(ManageAgentWorkflows(
            .definitions(offset: 0),
            expectedHostID: hostID,
            workflowEnhancementsVersion: nil
        ))
        #expect(legacyList.definitions?.items.map(\.id) == [savedPlain.id])

        // Legacy Viewer blocked from reading, overwriting, deleting, or starting built-ins or enhanced defs!
        for targetID in [AgentWorkflowScenario.feature.presetID, savedEnhanced.id] {
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.handle(ManageAgentWorkflows(.definition(targetID), expectedHostID: hostID, workflowEnhancementsVersion: nil))
            }
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.handle(ManageAgentWorkflows(.deleteDefinition(targetID, expectedRevision: 1), expectedHostID: hostID, workflowEnhancementsVersion: nil))
            }
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await service.handle(ManageAgentWorkflows(
                    .start(definitionID: targetID, expectedRevision: 1, requestID: UUID(), authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
                    expectedHostID: hostID,
                    workflowEnhancementsVersion: nil
                ))
            }
        }
        // Overwriting savedEnhanced with a downgraded plain copy from an old Viewer is also blocked!
        var downgraded = savedEnhanced
        downgraded.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole), for: savedEnhanced.agents[1].id)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.handle(ManageAgentWorkflows(
                .save(downgraded, expectedRevision: savedEnhanced.revision),
                expectedHostID: hostID,
                workflowEnhancementsVersion: nil
            ))
        }

        // Preserved path: Legacy Viewer can still read, edit, and start savedPlain!
        let loadedPlain = try await service.handle(ManageAgentWorkflows(.definition(savedPlain.id), expectedHostID: hostID, workflowEnhancementsVersion: nil))
        #expect(loadedPlain.definition?.id == savedPlain.id)
        var editedPlain = savedPlain
        editedPlain.name = "Legacy Plain Updated"
        let resaved = try await service.handle(ManageAgentWorkflows(
            .save(editedPlain, expectedRevision: savedPlain.revision),
            expectedHostID: hostID,
            workflowEnhancementsVersion: nil
        ))
        #expect(resaved.definition?.name == "Legacy Plain Updated")

        // Modern Viewer (workflowEnhancementsVersion == 1) sees all 10 definitions (2 custom + 8 built-ins).
        let modernList = try await service.handle(ManageAgentWorkflows(.definitions(offset: 0), expectedHostID: hostID))
        #expect(modernList.definitions?.items.count == 10)
    }

    @Test
    @MainActor
    func newRoomForkInheritsSourceWorkingDirectoryWhileFreshStillRequiresDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r11-newroom-fork-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentCLIClient.self].inspect = { _, _ in
                // swiftlint:disable:next custom_no_number_decimals - Keep all components of the version fixture.
                .available(path: "/usr/local/bin/codex", version: "codex-cli 0.165.0")
            }
            $0[AgentResumeExecutableClient.self].resolve = { _, configured in "/usr/local/bin/\(configured)" }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/usr/local/bin/opencode", arguments: [])
            }
            $0[ProcessRunner.self].run = { _, _, _, _ in
                ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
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

            let hostID = UUID(), devRole = UUID(), revRole = UUID()
            let devInstance = makeObservation(pid: 601, paneID: "%1", displayName: "Dev", directory: root.path).instance(hostID: hostID, id: UUID())
            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
            var def = AgentWorkflowDefinition(
                name: "NewRoom Fork",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
            )
            def.usesRoles = true
            def.bind(devInstance.target, to: devRole)

            // R11: .newRoom + Fork with nil explicit/workflow directory inherits source's workingDirectory in launch destination!
            let forkSpec = AgentWorkflowAgentLaunchSpec(
                pluginID: "codex",
                destination: .newRoom,
                workingDirectory: nil,
                mode: .fork,
                forkSource: .role(devRole)
            )
            def.setLaunchSpec(forkSpec, for: revRole)
            let run = AgentWorkflowRun(definition: def, instances: [devInstance], createdAt: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
            let resolved = try coordinator.resolveWorkflowLaunchDestination(
                run: run,
                roleID: revRole,
                roleName: "Rev",
                spec: forkSpec,
                panes: []
            )
            #expect(resolved.session == nil)
            #expect(resolved.workingDirectory == root.path)

            // R11 validation path: .newRoom + Fork with nil explicit/workflow directory inherits upstream auto-created source's dir!
            var chainedForkDef = def
            chainedForkDef.agentTargets = nil
            chainedForkDef.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: root.path), for: devRole)
            chainedForkDef.setLaunchSpec(forkSpec, for: revRole)
            let validatedCaps = try await coordinator.validateWorkflowAutoCreateRoles(chainedForkDef, instances: [])
            #expect(validatedCaps[revRole] != nil)

            // Preserved path: .newRoom + Fresh with nil explicit/workflow directory STILL rejects in BOTH validation & destination!
            let freshSpec = AgentWorkflowAgentLaunchSpec(
                pluginID: "codex",
                destination: .newRoom,
                workingDirectory: nil,
                mode: .fresh
            )
            var freshDef = def
            freshDef.setLaunchSpec(freshSpec, for: revRole)
            await #expect(throws: AgentWorkflowStartRejection.self) {
                _ = try await coordinator.validateWorkflowAutoCreateRoles(freshDef, instances: [devInstance])
            }
            #expect(throws: AgentWorkflowError.self) {
                _ = try coordinator.resolveWorkflowLaunchDestination(
                    run: AgentWorkflowRun(definition: freshDef, instances: [devInstance], createdAt: now, authorizationExpiresAt: now.addingTimeInterval(3_600)),
                    roleID: revRole,
                    roleName: "Rev",
                    spec: freshSpec,
                    panes: []
                )
            }

            // R11 (Round 2): When definition.workingDirectory differs from Fork source's directory,
            // OpenCode Fork with spec.workingDirectory == nil inherits source's directory (NOT definition.workingDirectory)
            // in BOTH .newRoom and .followBoundRole, while explicit mismatched spec.workingDirectory still rejects!
            let otherDir = root.appendingPathComponent("other-workspace")
            try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
            let ocCore = OpenCodePluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("opencode", core: ocCore)

            let ocDev = makeObservation(pluginID: "opencode", pid: 602, paneID: "%2", displayName: "OC Dev", directory: root.path, conversationID: "ses_r11opencode01").instance(hostID: hostID, id: UUID())
            let ocPane = PaneState(
                paneId: "%2",
                sessionName: "work",
                tmuxWindowId: "@2",
                currentPath: root.path,
                agentSession: .init(paneId: "%2", pluginID: "opencode"),
                claudeSessionID: ocDev.conversationID,
                workspaceIdentity: ocDev.workspacePane
            )
            coordinator.windowManager.setPaneStatesForPreview([ocPane])
            coordinator.agentForkService = AgentForkService(
                source: { $0 == "%2" ? AgentForkSource(pane: ocPane) : nil },
                core: { _ in WorkflowForkTestCore(forkHasSideEffects: false) },
                refresh: { },
                inherit: { _, _ in .init(command: LaunchCommand(command: "opencode", args: [])) },
                launch: { _, _, _, _, _, _ in "%9" }
            )

            for dest in [AgentWorkflowAgentLaunchSpec.Destination.newRoom, .followBoundRole] {
                var ocDef = def
                ocDef.workingDirectory = otherDir.path
                ocDef.agentTargets = nil
                ocDef.bind(ocDev.target, to: devRole)
                let ocForkSpec = AgentWorkflowAgentLaunchSpec(
                    pluginID: "opencode",
                    destination: dest,
                    workingDirectory: nil,
                    mode: .fork,
                    forkSource: .role(devRole)
                )
                ocDef.setLaunchSpec(ocForkSpec, for: revRole)
                let ocCaps = try await coordinator.validateWorkflowAutoCreateRoles(ocDef, instances: [ocDev])
                #expect(ocCaps[revRole] != nil)
                let ocRun = AgentWorkflowRun(definition: ocDef, instances: [ocDev], createdAt: now, authorizationExpiresAt: now.addingTimeInterval(3_600))
                let ocDest = try coordinator.resolveWorkflowLaunchDestination(
                    run: ocRun,
                    roleID: revRole,
                    roleName: "Rev",
                    spec: ocForkSpec,
                    panes: []
                )
                #expect(ocDest.workingDirectory == root.path)
            }

            // Preserved path: explicit spec.workingDirectory != source dir still rejects for OpenCode Fork.
            var ocExplicitMismatch = def
            ocExplicitMismatch.workingDirectory = otherDir.path
            ocExplicitMismatch.agentTargets = nil
            ocExplicitMismatch.bind(ocDev.target, to: devRole)
            ocExplicitMismatch.setLaunchSpec(
                .init(pluginID: "opencode", destination: .newRoom, workingDirectory: otherDir.path, mode: .fork, forkSource: .role(devRole)),
                for: revRole
            )
            await #expect(throws: AgentWorkflowStartRejection.self) {
                _ = try await coordinator.validateWorkflowAutoCreateRoles(ocExplicitMismatch, instances: [ocDev])
            }
        }
    }

    // MARK: - Review Round 2 Regressions (R2, R3, R7, R8)

    @Test
    func normalReplyEndedCompletionEnqueuesAutoRecycleEvenWithStaleBusyCatalogWhileParallelBusySkips() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-normal-complete-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID, inputGate: .init())
        let devObsReady = makeObservation(pid: 701, paneID: "%1", displayName: "Dev", readiness: .ready)
        let revObsReady = makeObservation(pid: 702, paneID: "%2", displayName: "Rev", readiness: .ready)
        let devObsBusy: AgentWorkflowObservation = {
            var copy = devObsReady
            copy.readiness = .busy
            return copy
        }()
        let revObsBusy: AgentWorkflowObservation = {
            var copy = revObsReady
            copy.readiness = .busy
            return copy
        }()
        let catalog = try await store.reconcile([devObsReady, revObsReady])
        let dev = catalog[0], rev = catalog[1]

        // 1. Single-role default .replyEnded auto-recycle run settling .running -> .succeeded & .completed in one commit
        // MUST enqueue auto-recycle even if the cached catalog still holds stale .busy!
        let devRole = UUID()
        let singleNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
        var singleDef = AgentWorkflowDefinition(
            name: "R2 Single ReplyEnded",
            hostID: hostID,
            nodes: [singleNode],
            edges: [],
            entryNodeID: singleNode.id,
            participants: [.init(agentInstanceID: devRole, name: "Dev")]
        )
        singleDef.usesRoles = true
        singleDef.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/repo", autoRecycle: true), for: devRole)
        let savedSingle = try await store.saveDefinition(singleDef, expectedRevision: nil)
        let runSingle = try await store.start(definitionID: savedSingle.id, expectedRevision: savedSingle.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let creationSingle = UUID()
        let updatedSingle = try await store.update(runID: runSingle.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: devRole, creationID: creationSingle, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: devRole, paneID: dev.paneID, serverID: dev.workspacePane.serverID, workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: devRole, instance: dev)
            let call = try execution.prepareInvocation(nodeID: singleNode.id, now: now)
            try execution.beginWriting(invocationID: call.id, instance: dev, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: dev, nativeTurnID: "turn-single")
        }
        // Catalog reflects .busy while the Agent is working, and has not refreshed yet when Stop settles!
        _ = try await store.reconcile([devObsBusy, revObsBusy])
        let callID = try #require(updatedSingle.invocations.first(where: { $0.nodeID == singleNode.id })?.id)
        _ = try await store.update(runID: runSingle.id) { execution in
            try execution.succeed(.init(invocationID: callID, nativeTurnID: "turn-single", text: "Done", completedAt: now), instance: dev, now: now)
        }
        let completedSingle = try #require(try await store.snapshot().runs.first { $0.id == runSingle.id })
        #expect(completedSingle.status == .completed)
        #expect(completedSingle.provisionedRoles?[devRole]?.recycleStatus == .pending)
        #expect(try await store.pendingAutoRecycles().contains { $0.creationID == creationSingle })

        let recycleCalls = LockIsolated(0)
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [devObsReady] },
            schedule: { _ in },
            performAutoRecycle: { item in
                recycleCalls.withValue { $0 += 1 }
                return .recycled(detail: "Closed \(item.paneID ?? "")")
            },
            now: { now }
        )
        try await service.checkActiveRuns()
        #expect(recycleCalls.value == 1)
        let recycledSingle = try #require(try await store.snapshot().runs.first { $0.id == runSingle.id })
        #expect(recycledSingle.provisionedRoles?[devRole]?.recycleStatus == .recycled)

        // 2. Preserved path: Parallel 2-role fan-out where role A completes via finishRequest while role B is still .running
        // -> role A enqueues for auto-recycle, while still-running role B is permanently .skipped!
        let leadObs = makeObservation(pid: 703, paneID: "%3", displayName: "Lead", readiness: .ready)
        let leadCatalog = try await store.reconcile([devObsReady, revObsReady, leadObs])
        let lead = try #require(leadCatalog.first { $0.paneID == "%3" })
        let leadRole = UUID(), roleA = UUID(), roleB = UUID()
        let leadNode = AgentWorkflowNode(name: "Fan Out", agentInstanceID: leadRole)
        let nodeA: AgentWorkflowNode = {
            var n = AgentWorkflowNode(name: "Branch A", agentInstanceID: roleA)
            n.allowsFinish = true
            return n
        }()
        let nodeB = AgentWorkflowNode(name: "Branch B", agentInstanceID: roleB)
        var parallelDef = AgentWorkflowDefinition(
            name: "R2 Parallel Finish",
            hostID: hostID,
            nodes: [leadNode, nodeA, nodeB],
            edges: [
                .init(source: leadNode.id, target: nodeA.id),
                .init(source: leadNode.id, target: nodeB.id),
            ],
            entryNodeID: leadNode.id,
            participants: [
                .init(agentInstanceID: leadRole, name: "Lead"),
                .init(agentInstanceID: roleA, name: "A"),
                .init(agentInstanceID: roleB, name: "B"),
            ]
        )
        parallelDef.usesRoles = true
        parallelDef.bind(lead.target, to: leadRole)
        parallelDef.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/repo", autoRecycle: true), for: roleA)
        parallelDef.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/repo", autoRecycle: true), for: roleB)
        let savedParallel = try await store.saveDefinition(parallelDef, expectedRevision: nil)
        let runParallel = try await store.start(definitionID: savedParallel.id, expectedRevision: savedParallel.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let creationA = UUID(), creationB = UUID()
        let updatedParallel = try await store.update(runID: runParallel.id) { execution in
            let leadCall = try execution.prepareInvocation(nodeID: leadNode.id, now: now)
            try execution.beginWriting(invocationID: leadCall.id, instance: lead, now: now)
            try execution.didWrite(invocationID: leadCall.id)
            try execution.accept(invocationID: leadCall.id, instance: lead, nativeTurnID: "turn-lead")
            try execution.succeed(.init(invocationID: leadCall.id, nativeTurnID: "turn-lead", text: "Go", completedAt: now), instance: lead, now: now)

            _ = try execution.beginProvisioningRole(roleID: roleA, creationID: creationA, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleA, paneID: dev.paneID, serverID: dev.workspacePane.serverID, workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: roleA, instance: dev)
            _ = try execution.beginProvisioningRole(roleID: roleB, creationID: creationB, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleB, paneID: rev.paneID, serverID: rev.workspacePane.serverID, workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: roleB, instance: rev)

            let callA = try execution.prepareInvocation(nodeID: nodeA.id, now: now)
            try execution.beginWriting(invocationID: callA.id, instance: dev, now: now)
            try execution.didWrite(invocationID: callA.id)
            try execution.accept(invocationID: callA.id, instance: dev, nativeTurnID: "turn-A")

            let callB = try execution.prepareInvocation(nodeID: nodeB.id, now: now)
            try execution.beginWriting(invocationID: callB.id, instance: rev, now: now)
            try execution.didWrite(invocationID: callB.id)
            try execution.accept(invocationID: callB.id, instance: rev, nativeTurnID: "turn-B")
        }
        let finishedCallA = try #require(updatedParallel.invocations.first(where: { $0.nodeID == nodeA.id })?.id)
        _ = try await store.update(runID: runParallel.id) { execution in
            try execution.requestFinish(invocationID: finishedCallA, instance: dev, reason: "A finished early", now: now)
            try execution.succeed(.init(invocationID: finishedCallA, nativeTurnID: "turn-A", text: "Done", completedAt: now), instance: dev, now: now)
        }
        let completedParallel = try #require(try await store.snapshot().runs.first { $0.id == runParallel.id })
        #expect(completedParallel.status == .completed)
        #expect(completedParallel.provisionedRoles?[roleB]?.recycleStatus == .skipped)
        #expect(completedParallel.provisionedRoles?[roleB]?.recycleDetail?.contains("busy") == true)
        let pendingParallel = try await store.pendingAutoRecycles()
        #expect(pendingParallel.contains { $0.creationID == creationA })
        #expect(!pendingParallel.contains { $0.creationID == creationB })

        // 3. R2 (Round 3): Parallel 2-role fan-out where BOTH A and B succeed normally across two separate
        // commits while the catalog still caches stale `.busy` for BOTH -> BOTH A (earlier commit) and B
        // (final commit) MUST enqueue `.pending` and recycle once live readiness is verified!
        let runParallelBoth = try await store.start(definitionID: savedParallel.id, expectedRevision: savedParallel.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let creationA2 = UUID(), creationB2 = UUID()
        let updatedBoth = try await store.update(runID: runParallelBoth.id) { execution in
            let leadCall = try execution.prepareInvocation(nodeID: leadNode.id, now: now)
            try execution.beginWriting(invocationID: leadCall.id, instance: lead, now: now)
            try execution.didWrite(invocationID: leadCall.id)
            try execution.accept(invocationID: leadCall.id, instance: lead, nativeTurnID: "turn-lead-2")
            try execution.succeed(.init(invocationID: leadCall.id, nativeTurnID: "turn-lead-2", text: "Go", completedAt: now), instance: lead, now: now)

            _ = try execution.beginProvisioningRole(roleID: roleA, creationID: creationA2, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleA, paneID: dev.paneID, serverID: dev.workspacePane.serverID, workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: roleA, instance: dev)
            _ = try execution.beginProvisioningRole(roleID: roleB, creationID: creationB2, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleB, paneID: rev.paneID, serverID: rev.workspacePane.serverID, workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: roleB, instance: rev)

            let callA = try execution.prepareInvocation(nodeID: nodeA.id, now: now)
            try execution.beginWriting(invocationID: callA.id, instance: dev, now: now)
            try execution.didWrite(invocationID: callA.id)
            try execution.accept(invocationID: callA.id, instance: dev, nativeTurnID: "turn-A2")

            let callB = try execution.prepareInvocation(nodeID: nodeB.id, now: now)
            try execution.beginWriting(invocationID: callB.id, instance: rev, now: now)
            try execution.didWrite(invocationID: callB.id)
            try execution.accept(invocationID: callB.id, instance: rev, nativeTurnID: "turn-B2")
        }
        // Both A and B are cached stale `.busy` before either Stop refreshes the catalog.
        _ = try await store.reconcile([devObsBusy, revObsBusy, leadObs])
        let callA2ID = try #require(updatedBoth.invocations.first(where: { $0.nodeID == nodeA.id })?.id)
        let callB2ID = try #require(updatedBoth.invocations.first(where: { $0.nodeID == nodeB.id })?.id)
        // Commit 1: A succeeds; run stays `.running`.
        _ = try await store.update(runID: runParallelBoth.id) { execution in
            try execution.succeed(.init(invocationID: callA2ID, nativeTurnID: "turn-A2", text: "A done", completedAt: now), instance: dev, now: now)
        }
        // Commit 2: B succeeds before catalog refreshes -> run becomes `.completed`.
        _ = try await store.update(runID: runParallelBoth.id) { execution in
            try execution.succeed(.init(invocationID: callB2ID, nativeTurnID: "turn-B2", text: "B done", completedAt: now), instance: rev, now: now)
        }
        let completedBoth = try #require(try await store.snapshot().runs.first { $0.id == runParallelBoth.id })
        #expect(completedBoth.status == .completed)
        #expect(completedBoth.provisionedRoles?[roleA]?.recycleStatus == .pending)
        #expect(completedBoth.provisionedRoles?[roleB]?.recycleStatus == .pending)
        let pendingBoth = try await store.pendingAutoRecycles()
        #expect(pendingBoth.contains { $0.creationID == creationA2 })
        #expect(pendingBoth.contains { $0.creationID == creationB2 })

        // 4. R2 (Round 4): Manual `End` when parallel A has already succeeded (stale `.busy` cache)
        // and B is still `.running`, while live scan reports A `.ready` and B `.busy`:
        // A MUST enqueue and recycle; B MUST permanently `.skipped`!
        let runManualEnd = try await store.start(definitionID: savedParallel.id, expectedRevision: savedParallel.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let creationA3 = UUID(), creationB3 = UUID()
        let updatedManualEnd = try await store.update(runID: runManualEnd.id) { execution in
            let leadCall = try execution.prepareInvocation(nodeID: leadNode.id, now: now)
            try execution.beginWriting(invocationID: leadCall.id, instance: lead, now: now)
            try execution.didWrite(invocationID: leadCall.id)
            try execution.accept(invocationID: leadCall.id, instance: lead, nativeTurnID: "turn-lead-3")
            try execution.succeed(.init(invocationID: leadCall.id, nativeTurnID: "turn-lead-3", text: "Go", completedAt: now), instance: lead, now: now)

            _ = try execution.beginProvisioningRole(roleID: roleA, creationID: creationA3, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleA, paneID: dev.paneID, serverID: dev.workspacePane.serverID, workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: roleA, instance: dev)
            _ = try execution.beginProvisioningRole(roleID: roleB, creationID: creationB3, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleB, paneID: rev.paneID, serverID: rev.workspacePane.serverID, workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: roleB, instance: rev)

            let callA = try execution.prepareInvocation(nodeID: nodeA.id, now: now)
            try execution.beginWriting(invocationID: callA.id, instance: dev, now: now)
            try execution.didWrite(invocationID: callA.id)
            try execution.accept(invocationID: callA.id, instance: dev, nativeTurnID: "turn-A3")

            let callB = try execution.prepareInvocation(nodeID: nodeB.id, now: now)
            try execution.beginWriting(invocationID: callB.id, instance: rev, now: now)
            try execution.didWrite(invocationID: callB.id)
            try execution.accept(invocationID: callB.id, instance: rev, nativeTurnID: "turn-B3")
        }
        _ = try await store.reconcile([devObsBusy, revObsBusy, leadObs])
        let callA3ID = try #require(updatedManualEnd.invocations.first(where: { $0.nodeID == nodeA.id })?.id)
        let afterA3 = try await store.update(runID: runManualEnd.id) { execution in
            try execution.succeed(.init(invocationID: callA3ID, nativeTurnID: "turn-A3", text: "A3 done", completedAt: now), instance: dev, now: now)
        }
        let endRecycledCreationIDs = LockIsolated<[UUID]>([])
        let manualEndService = AgentWorkflowService(
            store: store,
            scan: { _ in [devObsReady, revObsBusy, leadObs] },
            schedule: { _ in },
            performAutoRecycle: { item in
                endRecycledCreationIDs.withValue { $0.append(item.creationID) }
                return .recycled(detail: "Closed \(item.paneID ?? "")")
            },
            now: { now }
        )
        let endedManual = try await manualEndService.end(runID: runManualEnd.id, expectedRevision: afterA3.revision)
        #expect(endedManual.status == .ended)
        let afterDrainManual = try #require(try await store.snapshot().runs.first { $0.id == runManualEnd.id })
        #expect(afterDrainManual.provisionedRoles?[roleA]?.recycleStatus == .recycled)
        #expect(afterDrainManual.provisionedRoles?[roleB]?.recycleStatus == .skipped)
        #expect(endRecycledCreationIDs.value.contains(creationA3))
        #expect(!endRecycledCreationIDs.value.contains(creationB3))

        // 5. R2 (Round 4): Approval rejection (`decideApproval(approve: false)`) with stale `.busy` cache
        // while live scan reports A `.ready` MUST also recycle A instead of skipping!
        let approvalRole = UUID()
        let workNode = AgentWorkflowNode(name: "Work", agentInstanceID: approvalRole)
        let releaseNode = AgentWorkflowNode(
            name: "Release",
            agentInstanceID: approvalRole,
            input: .init(text: "Run release"),
            completion: .replyEnded
        )
        var approvalDef = AgentWorkflowDefinition(
            name: "R2 Approval Reject",
            hostID: hostID,
            nodes: [workNode, releaseNode],
            edges: [.init(source: workNode.id, target: releaseNode.id)],
            entryNodeID: workNode.id,
            participants: [.init(agentInstanceID: approvalRole, name: "Worker")]
        )
        try approvalDef.insertApproval(before: releaseNode.id)
        let gateNodeID = try #require(approvalDef.nodes.first(where: { $0.kind == .approval })?.id)
        approvalDef.usesRoles = true
        approvalDef.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/repo", autoRecycle: true), for: approvalRole)
        let savedApproval = try await store.saveDefinition(approvalDef, expectedRevision: nil)
        let runApproval = try await store.start(definitionID: savedApproval.id, expectedRevision: savedApproval.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let creationApproval = UUID()
        let afterWork = try await store.update(runID: runApproval.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: approvalRole, creationID: creationApproval, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: approvalRole, paneID: dev.paneID, serverID: dev.workspacePane.serverID, workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: approvalRole, instance: dev)
            let workCall = try execution.prepareInvocation(nodeID: workNode.id, now: now)
            try execution.beginWriting(invocationID: workCall.id, instance: dev, now: now)
            try execution.didWrite(invocationID: workCall.id)
            try execution.accept(invocationID: workCall.id, instance: dev, nativeTurnID: "turn-work")
            try execution.succeed(.init(invocationID: workCall.id, nativeTurnID: "turn-work", text: "Proposal", completedAt: now), instance: dev, now: now)
            _ = try execution.prepareInvocation(nodeID: gateNodeID, now: now)
        }
        _ = try await store.reconcile([devObsBusy, revObsBusy, leadObs])
        let pendingApprovalCallID = try #require(afterWork.pendingApproval?.id)
        let rejected = try await manualEndService.decideApproval(
            runID: runApproval.id,
            invocationID: pendingApprovalCallID,
            expectedRevision: afterWork.revision,
            approve: false
        )
        #expect(rejected.status == .ended)
        let afterDrainReject = try #require(try await store.snapshot().runs.first { $0.id == runApproval.id })
        #expect(afterDrainReject.provisionedRoles?[approvalRole]?.recycleStatus == .recycled)
        #expect(endRecycledCreationIDs.value.contains(creationApproval))
    }

    @Test
    @MainActor
    func ordinaryAgentMessageClaimDuringCatalogRefreshAbortsAutoRecycle() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r3-msg-race-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID(), runID = UUID(), creationID = UUID()
        let sessionUUID = UUID(), windowUUID = UUID(), paneUUID = UUID()
        let wsIdentity = WorkspacePaneIdentity(serverID: "1:500", sessionID: sessionUUID, windowID: windowUUID, paneID: paneUUID)
        let sep = String(PaneInfo.fieldSeparator)
        let paneRow = [
            "%12", "Work", "1", "0", "codex", "/work/repo", "120", "40", "1", "codex", "", "codex",
            "1", "", "", "", "@2", "1:500", sessionUUID.uuidString, windowUUID.uuidString, paneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let healthyObs = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 120,
            processRuntimeID: "rt-120",
            workspacePane: wsIdentity,
            paneID: "%12",
            conversationID: "conv-120",
            displayName: "Worker",
            workingDirectory: "/work/repo",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let boundAgentID = AgentID(hostID: hostID, paneID: paneUUID)
        let killCalls = LockIsolated<[[String]]>([])
        let catalogScanCount = LockIsolated(0)
        let onSecondScan = LockIsolated<(@Sendable () async -> Void)?>(nil)
        let onDisplayMessage = LockIsolated<(@Sendable () -> Void)?>(nil)
        let onBeforeRunWithLaunch = LockIsolated<(@Sendable () -> Void)?>(nil)

        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes") {
                    if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                        let row = "1:500\u{1f}%12\u{1f}\(creationID.uuidString)\u{1f}/work/repo\n"
                        return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((paneRow + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    onDisplayMessage.value?()
                    let row = "1:500\u{1f}%12\u{1f}\(paneUUID.uuidString)\n"
                    return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                }
                if arguments.contains(where: { $0.contains("kill-pane") }) {
                    killCalls.withValue { $0.append(arguments) }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                onBeforeRunWithLaunch.value?()
                try await MainActor.run {
                    try launch {
                        if arguments.contains(where: { $0.contains("kill-pane") }) {
                            killCalls.withValue { $0.append(arguments) }
                        }
                    }
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let gate = AgentWorkflowInputGate(now: { now })
            coordinator.agentWorkflowInputGate = gate
            let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID, inputGate: gate)
            coordinator.agentWorkflowStore = store
            let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in
                let count = catalogScanCount.withValue { value -> Int in
                    value += 1
                    return value
                }
                if count == 2, let hook = onSecondScan.value {
                    await hook()
                }
                return [healthyObs]
            }
            coordinator.agentRuntimeCatalog = catalog
            coordinator.agentWorkflowService = AgentWorkflowService(
                store: store,
                scan: { _ in
                    try await catalog.snapshot(refresh: true).map { _ in healthyObs }
                },
                schedule: { _ in },
                now: { now }
            )
            let msgStore = AgentMessageStore(directory: dir.appendingPathComponent("messages"))
            let writer = AgentInputWriter(
                gate: gate,
                inspect: { $0 },
                submit: { _, _, _, _, _ in }
            )
            let msgService = AgentMessageService(
                store: msgStore,
                catalog: catalog,
                writer: writer,
                temporaryDirectory: dir.appendingPathComponent("msg-tmp"),
                inspect: { $0 },
                occupied: { _ in nil },
                provider: { _ in nil },
                onFailure: { _ in }
            )
            coordinator.agentMessages = msgService
            let liveInstance = healthyObs.instance(hostID: hostID, id: UUID())

            // Scenario 1: Ordinary Agent chat sent during the 2nd catalog refresh inside close lock
            // inserts a .pending message and claims the gate -> auto-recycle MUST abort with 0 kills!
            onSecondScan.setValue {
                try? await msgService.sendChat(
                    id: UUID(),
                    instance: liveInstance,
                    text: "Follow up from user",
                    followUp: false
                )
            }
            let raceAfterRefresh = await coordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: runID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: boundAgentID,
                boundProcessRuntimeID: "rt-120",
                boundConversationID: "conv-120",
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            if case .skipped = raceAfterRefresh {} else { Issue.record("Expected .skipped when sendChat races catalog refresh, got \(raceAfterRefresh)") }
            #expect(killCalls.value.isEmpty)

            // Scenario 2: Active message claim beginning right before tmux kill-pane (during display-message)
            // BEFORE store.insert even completes STILL aborts via synchronous beforePhysicalCloseCheck!
            onSecondScan.setValue(nil)
            coordinator.agentMessages = nil
            let claimID = UUID()
            onDisplayMessage.setValue {
                gate.beginMessageClaim(agentID: boundAgentID, claimID: claimID)
            }
            let raceBeforeKill = await coordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: runID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: boundAgentID,
                boundProcessRuntimeID: "rt-120",
                boundConversationID: "conv-120",
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            gate.endMessageClaim(claimID: claimID)
            if case .skipped = raceBeforeKill {} else { Issue.record("Expected .skipped when message claim races physical kill-pane, got \(raceBeforeKill)") }
            #expect(killCalls.value.isEmpty)

            // Scenario 3 (R3 Round 3): Claim or human edit arriving AFTER `beforePhysicalCloseCheck`
            // right before `Process.run()` inside `ProcessRunner.runWithLaunch` STILL aborts under gate lock!
            onDisplayMessage.setValue(nil)
            let launchClaimID = UUID()
            onBeforeRunWithLaunch.setValue {
                gate.beginMessageClaim(agentID: boundAgentID, claimID: launchClaimID)
            }
            let raceAtSpawnMessage = await coordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: runID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: boundAgentID,
                boundProcessRuntimeID: "rt-120",
                boundConversationID: "conv-120",
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            gate.endMessageClaim(claimID: launchClaimID)
            if case .skipped = raceAtSpawnMessage {} else { Issue.record("Expected .skipped when message claim arrives inside runWithLaunch, got \(raceAtSpawnMessage)") }
            #expect(killCalls.value.isEmpty)

            onBeforeRunWithLaunch.setValue {
                _ = gate.admitEdit(paneID: "%12")
            }
            let raceAtSpawnEdit = await coordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: runID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: boundAgentID,
                boundProcessRuntimeID: "rt-120",
                boundConversationID: "conv-120",
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            if case .skipped = raceAtSpawnEdit {} else { Issue.record("Expected .skipped when human edit arrives inside runWithLaunch, got \(raceAtSpawnEdit)") }
            #expect(killCalls.value.isEmpty)
        }
    }

    @Test
    @MainActor
    func forkWindowCreatedThenExitedBeforeReadyPreservesRecoveryAndRefusesDuplicateForkLocalAndRemote() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r7-exited-fork-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let hostID = UUID(), devRole = UUID(), revRole = UUID(), creationID = UUID()
        let srcSessionUUID = UUID(), srcWindowUUID = UUID(), srcPaneUUID = UUID()
        let srcWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: srcSessionUUID, windowID: srcWindowUUID, paneID: srcPaneUUID)
        let devObs = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 801,
            processRuntimeID: "rt-801",
            workspacePane: srcWS,
            paneID: "%1",
            conversationID: UUID().uuidString,
            displayName: "Dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let sep = String(PaneInfo.fieldSeparator)
        let srcPaneRow = [
            "%1", "Work", "1", "0", "codex", root.path, "120", "40", "1", "codex", "", "codex",
            "1", "", "", "", "@1", "1:500", srcSessionUUID.uuidString, srcWindowUUID.uuidString, srcPaneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let childPaneAlive = LockIsolated(false)
        let createdSession = AgentForkCreatedSession(
            pluginID: "codex",
            targetAccountLabel: "Codex Default",
            targetConfigRoot: root.path,
            targetUsesDefaultRoot: true,
            sessionID: "ses-r7-local-exited",
            projectPath: root.path,
            recoveryCommand: "codex resume ses-r7-local-exited"
        )
        let core = WorkflowForkTestCore(forkHasSideEffects: true, createdSession: createdSession)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes") {
                    if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                        if childPaneAlive.value {
                            let row = "1:500\u{1f}%12\u{1f}\(creationID.uuidString)\u{1f}\(root.path)\n"
                            return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                        }
                        let row = "1:500\u{1f}%1\u{1f}\u{1f}\(root.path)\n"
                        return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                    }
                    // Authoritative tmux snapshot with only %1 -> %12 exited before becoming ready!
                    return ProcessResult(exitCode: 0, stdout: Data((srcPaneRow + "\n").utf8), stderr: Data())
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

            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
            let catalog = try await store.reconcile([devObs])
            let dev = catalog[0]
            coordinator.agentWorkflowStore = store
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in [devObs] }
            coordinator.agentWorkflowService = AgentWorkflowService(store: store, scan: { _ in [devObs] }, schedule: { _ in }, now: { now })

            let srcPaneState = PaneState(
                paneId: "%1",
                sessionName: "Work",
                tmuxWindowId: "@1",
                currentPath: root.path,
                agentSession: .init(paneId: "%1", pluginID: "codex"),
                claudeSessionID: dev.conversationID,
                workspaceIdentity: srcWS
            )
            coordinator.windowManager.setPaneStatesForPreview([srcPaneState])
            coordinator.agentForkService = AgentForkService(
                source: { $0 == "%1" ? AgentForkSource(pane: srcPaneState) : nil },
                core: { _ in core },
                refresh: { },
                inherit: { src, dir in try await core.commandForFork(sessionID: src.sessionID, projectPath: dir) },
                launch: { _, _, _, _, _, _ in "%12" },
                launchForWorkflow: { _, _, _, prep, _, _ in
                    .init(paneID: "%12", serverID: "1:500", workingDirectory: prep.workingDirectory ?? root.path)
                }
            )

            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
            var def = AgentWorkflowDefinition(
                name: "R7 Exited Fork",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
            )
            def.usesRoles = true
            def.bind(dev.target, to: devRole)
            let forkSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .role(devRole))
            def.setLaunchSpec(forkSpec, for: revRole)
            let saved = try await store.saveDefinition(def, expectedRevision: nil)
            let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            let record = try await store.update(runID: run.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: revRole, creationID: creationID, pluginID: "codex", workingDirectory: root.path, now: now)
            }.provisionedRoles![revRole]!

            // 1. Local: Fork succeeds, pane %12 created, then exits before ready -> throws WorkflowForkCreatedSessionError
            // AND persists forkRecoverySession on the Run!
            do {
                _ = try await coordinator.provisionWorkflowRole(
                    run: run,
                    roleID: revRole,
                    spec: forkSpec,
                    record: record,
                    readinessPollInterval: .milliseconds(5),
                    verifyForkSourceRoomMembership: false,
                    onPaneCreated: { paneID, serverID, dir in
                        _ = try await store.recordProvisionedRolePaneIfActive(
                            runID: run.id,
                            roleID: revRole,
                            expectedCreationID: creationID,
                            paneID: paneID,
                            serverID: serverID,
                            workingDirectory: dir
                        )
                    }
                )
                Issue.record("Expected WorkflowForkCreatedSessionError when forked pane exited before ready")
            } catch let error as AgentForkService.WorkflowForkCreatedSessionError {
                #expect(error.createdSession.sessionID == "ses-r7-local-exited")
            }
            #expect(await core.forkCalls == 1)
            let persistedRun = try #require(try await store.snapshot().runs.first { $0.id == run.id })
            let persistedRecord = try #require(persistedRun.provisionedRoles?[revRole])
            #expect(persistedRecord.forkRecoverySession?.sessionID == "ses-r7-local-exited")

            // 2. Local retry after pane exited: MUST refuse duplicate fork (forkCalls stays 1)!
            do {
                _ = try await coordinator.provisionWorkflowRole(
                    run: persistedRun,
                    roleID: revRole,
                    spec: forkSpec,
                    record: persistedRecord,
                    readinessPollInterval: .milliseconds(5),
                    verifyForkSourceRoomMembership: false,
                    onPaneCreated: { _, _, _ in }
                )
                Issue.record("Expected retry after exited forked pane to refuse duplicate fork")
            } catch let error as AgentForkService.WorkflowForkCreatedSessionError {
                #expect(error.createdSession.sessionID == "ses-r7-local-exited")
            }
            #expect(await core.forkCalls == 1)

            // 3. Remote Participant Host: persisted paneID + forkRecoverySession survives store reload and propagates
            // forkRecoverySession into retry's effectiveProvision.record so an exited pane never duplicates the fork!
            let remoteFile = root.appendingPathComponent("delegated-r7.json")
            let remoteHostID = UUID(), remoteRoomID = UUID(), remoteRunID = UUID(), remoteCreationID = UUID()
            let caller = DelegatedWorkflowCaller(pairID: "coord-r7", publicKey: "pk", keyID: "kid")
            let remoteStore1 = AgentWorkflowDelegatedStore(fileURL: remoteFile, hostID: remoteHostID, now: { now })
            try await remoteStore1.recordProvisionedPane(
                coordinatorPairID: caller.pairID,
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                creationID: remoteCreationID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                autoRecycle: false
            )
            try await remoteStore1.recordProvisionedPaneForkRecoveryByCreationID(
                creationID: remoteCreationID,
                runID: remoteRunID,
                session: .init(sessionID: "ses-r7-remote-exited", targetAccountLabel: "Codex", recoveryCommand: "codex resume ses-r7-remote-exited")
            )
            let remoteStore2 = AgentWorkflowDelegatedStore(fileURL: remoteFile, hostID: remoteHostID, now: { now })
            let remoteSource = makeObservation(pid: 802, paneID: "%2", displayName: "Remote Src").instance(hostID: remoteHostID, id: UUID())
            let seenRecoverySessionID = LockIsolated<String?>(nil)
            let remoteRuntime = AgentWorkflowDelegatedRuntime(
                delegatedStore: remoteStore2,
                gate: AgentWorkflowInputGate(now: { now }),
                temporaryDirectory: root.appendingPathComponent("remote-tmp"),
                isAuthorized: { _, _ in true },
                roomMembers: { _ in [remoteSource.agentID] },
                bindProvisionedMember: { _, _ in },
                localOccupiedAgents: { [] },
                refreshCatalog: { [remoteSource] },
                inspectInput: { $0 },
                submit: { _, _, _, _, _ in },
                provisionRole: { req, _, _, _ in
                    seenRecoverySessionID.setValue(req.record.forkRecoverySession?.sessionID)
                    if let recovery = req.record.forkRecoverySession {
                        throw AgentForkService.WorkflowForkCreatedSessionError(
                            underlyingMessage: "Remote forked pane exited before ready",
                            createdSession: recovery
                        )
                    }
                    throw AgentWorkflowError("Should have propagated forkRecoverySession")
                },
                now: { now }
            )
            let remoteRetry = try await remoteRuntime.handle(
                .provisionRole(.init(
                    roomID: remoteRoomID,
                    runID: remoteRunID,
                    roleID: revRole,
                    roleName: "Rev",
                    spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(remoteSource.target)),
                    record: .init(roleID: revRole, creationID: remoteCreationID, pluginID: "codex", workingDirectory: root.path, startedAt: now),
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    pinnedForkSource: AgentWorkflowPinnedForkSource(remoteSource)
                )),
                caller: caller
            )
            #expect(seenRecoverySessionID.value == "ses-r7-remote-exited")
            #expect(remoteRetry.forkRecoverySession?.sessionID == "ses-r7-remote-exited")

            // 4. R7 (Round 3 & 4) — Remote Room bind failure MUST NOT clear persisted forkRecoverySession;
            // if pane then closes, retry returns forkRecoverySession without re-forking!
            let bindFailCreationID = UUID()
            let remoteChild = makeObservation(pid: 803, paneID: "%13", displayName: "Remote Child", conversationID: "ses-r7-bind-fail").instance(hostID: remoteHostID, id: UUID())
            let bindFailStore = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("delegated-r7-bindfail.json"), hostID: remoteHostID, now: { now })
            let shouldFailBind = LockIsolated(true)
            let remoteChildAlive = LockIsolated(true)
            let bindFailProvisionCalls = LockIsolated(0)
            let bindFailRuntime = AgentWorkflowDelegatedRuntime(
                delegatedStore: bindFailStore,
                gate: AgentWorkflowInputGate(now: { now }),
                temporaryDirectory: root.appendingPathComponent("remote-bindfail-tmp"),
                isAuthorized: { _, _ in true },
                roomMembers: { _ in [remoteSource.agentID] },
                bindProvisionedMember: { _, _ in
                    if shouldFailBind.value {
                        throw AgentWorkflowError("Transient Room bind failure")
                    }
                },
                localOccupiedAgents: { [] },
                refreshCatalog: { remoteChildAlive.value ? [remoteSource, remoteChild] : [remoteSource] },
                inspectInput: { $0 },
                submit: { _, _, _, _, _ in },
                provisionRole: { req, _, _, onPaneCreated in
                    bindFailProvisionCalls.withValue { $0 += 1 }
                    if let recovery = req.record.forkRecoverySession {
                        throw AgentForkService.WorkflowForkCreatedSessionError(
                            underlyingMessage: "Pane closed after bind failure",
                            createdSession: recovery
                        )
                    }
                    try await onPaneCreated(remoteChild.paneID, remoteChild.workspacePane.serverID, remoteChild.workingDirectory)
                    try await bindFailStore.recordProvisionedPaneForkRecoveryByCreationID(
                        creationID: req.record.creationID,
                        runID: req.runID,
                        session: .init(sessionID: "ses-r7-bind-fail", targetAccountLabel: "Codex", recoveryCommand: "codex resume ses-r7-bind-fail")
                    )
                    return .init(instance: remoteChild, launchedModelSelection: nil)
                },
                now: { now }
            )
            let bindFailReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(remoteSource.target)),
                record: .init(roleID: revRole, creationID: bindFailCreationID, pluginID: "codex", workingDirectory: root.path, startedAt: now),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                pinnedForkSource: AgentWorkflowPinnedForkSource(remoteSource)
            )
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await bindFailRuntime.handle(.provisionRole(bindFailReq), caller: caller)
            }
            let afterBindFail = try await bindFailStore.provisionedPane(creationID: bindFailCreationID, coordinatorPairID: caller.pairID, runID: remoteRunID)
            #expect(afterBindFail?.forkRecoverySession?.sessionID == "ses-r7-bind-fail")
            remoteChildAlive.setValue(false)
            let retryAfterBindFail = try await bindFailRuntime.handle(.provisionRole(bindFailReq), caller: caller)
            #expect(retryAfterBindFail.forkRecoverySession?.sessionID == "ses-r7-bind-fail")
            #expect(bindFailProvisionCalls.value == 1)

            // 4b. R5/R7 (Round 4 & Round 5) — Remote success reply lost in transit after bind & reserve succeeded:
            // - While Run is active and Agent remains in Room: retry returns bound instance idempotently (0 extra binds/provisions).
            // - Mismatched roomID/roleID or user moving Agent out of Room (active OR after Run ended): rejects with 0 extra binds!
            // - Initial creation whose Run ends right before `bindProvisionedMember`: rejects with 0 binds!
            // - Pane exits before Coordinator retries on active Run: returns preserved forkRecoverySession without re-forking!
            let lostReplyCreationID = UUID()
            let lostReplyChild = makeObservation(pid: 805, paneID: "%14", displayName: "Remote Bound", conversationID: "ses-r7-lost-reply").instance(hostID: remoteHostID, id: UUID())
            let lostReplyChildAlive = LockIsolated(true)
            let lostReplyProvisionCalls = LockIsolated(0)
            let lostReplyBindCalls = LockIsolated(0)
            let lostReplyRoomMembers = LockIsolated<Set<AgentID>>([remoteSource.agentID])
            let lostReplyStore = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("delegated-r7-lostreply.json"), hostID: remoteHostID, now: { now })
            let lostReplyRuntime = AgentWorkflowDelegatedRuntime(
                delegatedStore: lostReplyStore,
                gate: AgentWorkflowInputGate(now: { now }),
                temporaryDirectory: root.appendingPathComponent("remote-lostreply-tmp"),
                isAuthorized: { _, _ in true },
                roomMembers: { pid in pid == remoteRoomID ? lostReplyRoomMembers.value : [] },
                bindProvisionedMember: { pid, inst in
                    lostReplyBindCalls.withValue { $0 += 1 }
                    if pid == remoteRoomID {
                        lostReplyRoomMembers.withValue { _ = $0.insert(inst.agentID) }
                    }
                },
                localOccupiedAgents: { [] },
                refreshCatalog: { lostReplyChildAlive.value ? [remoteSource, lostReplyChild] : [remoteSource] },
                inspectInput: { $0 },
                submit: { _, _, _, _, _ in },
                provisionRole: { req, _, _, onPaneCreated in
                    lostReplyProvisionCalls.withValue { $0 += 1 }
                    try await onPaneCreated(lostReplyChild.paneID, lostReplyChild.workspacePane.serverID, lostReplyChild.workingDirectory)
                    try await lostReplyStore.recordProvisionedPaneForkRecoveryByCreationID(
                        creationID: req.record.creationID,
                        runID: req.runID,
                        session: .init(sessionID: "ses-r7-lost-reply", targetAccountLabel: "Codex", recoveryCommand: "codex resume ses-r7-lost-reply")
                    )
                    return .init(instance: lostReplyChild, launchedModelSelection: nil)
                },
                now: { now }
            )
            let lostReplyReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(remoteSource.target)),
                record: .init(roleID: revRole, creationID: lostReplyCreationID, pluginID: "codex", workingDirectory: root.path, startedAt: now),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                pinnedForkSource: AgentWorkflowPinnedForkSource(remoteSource)
            )
            let firstSuccess = try await lostReplyRuntime.handle(.provisionRole(lostReplyReq), caller: caller)
            #expect(firstSuccess.provisionedInstance?.agentID == lostReplyChild.agentID)
            #expect(lostReplyProvisionCalls.value == 1)
            #expect(lostReplyBindCalls.value == 1)
            // Simulate lost reply while pane is alive and still in remoteRoomID -> idempotent return, 0 extra binds/provisions.
            let retryWhileAlive = try await lostReplyRuntime.handle(.provisionRole(lostReplyReq), caller: caller)
            #expect(retryWhileAlive.provisionedInstance?.agentID == lostReplyChild.agentID)
            #expect(lostReplyProvisionCalls.value == 1)
            #expect(lostReplyBindCalls.value == 1)
            // Replay with mismatched roomID or roleID -> rejected with 0 extra binds.
            let wrongRoleReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: UUID(),
                roleName: "Other",
                spec: lostReplyReq.spec,
                record: lostReplyReq.record,
                authorizationExpiresAt: lostReplyReq.authorizationExpiresAt,
                pinnedForkSource: lostReplyReq.pinnedForkSource
            )
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await lostReplyRuntime.handle(.provisionRole(wrongRoleReq), caller: caller)
            }
            #expect(lostReplyBindCalls.value == 1)
            // User moves live Agent out of remoteRoomID while Run is active -> rejected with 0 extra binds (never yanks it back!).
            lostReplyRoomMembers.withValue { _ = $0.remove(lostReplyChild.agentID) }
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await lostReplyRuntime.handle(.provisionRole(lostReplyReq), caller: caller)
            }
            #expect(lostReplyBindCalls.value == 1)
            // Restore membership, simulate pane exiting while Run is still active -> returns preserved forkRecoverySession, 0 duplicate Fork!
            lostReplyRoomMembers.withValue { _ = $0.insert(lostReplyChild.agentID) }
            lostReplyChildAlive.setValue(false)
            let retryAfterExit = try await lostReplyRuntime.handle(.provisionRole(lostReplyReq), caller: caller)
            #expect(retryAfterExit.provisionedInstance == nil)
            #expect(retryAfterExit.forkRecoverySession?.sessionID == "ses-r7-lost-reply")
            #expect(lostReplyProvisionCalls.value == 1)
            #expect(lostReplyBindCalls.value == 1)
            // R5/R7 (Round 5): Run ends (`releaseReservation`), Agent stays alive and user moves it to another Room ->
            // late replay of original request MUST fail with 0 extra `bindProvisionedMember` calls!
            lostReplyChildAlive.setValue(true)
            try await lostReplyStore.releaseReservation(runID: remoteRunID, coordinatorPairID: caller.pairID)
            lostReplyRoomMembers.withValue { _ = $0.remove(lostReplyChild.agentID) }
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await lostReplyRuntime.handle(.provisionRole(lostReplyReq), caller: caller)
            }
            #expect(lostReplyBindCalls.value == 1)
            #expect(!lostReplyRoomMembers.value.contains(lostReplyChild.agentID))

            // Sibling path (Round 5): Initial creation where Run ends after `provisionRole` finishes
            // but BEFORE `bindProvisionedMember` -> must reject with 0 binds!
            let endedMidBindRunID = UUID()
            let endedMidBindCreationID = UUID()
            let endedMidBindCalls = LockIsolated(0)
            let endedMidBindStore = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("delegated-r5-end-before-bind.json"), hostID: remoteHostID, now: { now })
            let endedMidBindRuntime = AgentWorkflowDelegatedRuntime(
                delegatedStore: endedMidBindStore,
                gate: AgentWorkflowInputGate(now: { now }),
                temporaryDirectory: root.appendingPathComponent("remote-end-before-bind-tmp"),
                isAuthorized: { _, _ in true },
                roomMembers: { _ in [remoteSource.agentID] },
                bindProvisionedMember: { _, _ in endedMidBindCalls.withValue { $0 += 1 } },
                localOccupiedAgents: { [] },
                refreshCatalog: { [remoteSource, lostReplyChild] },
                inspectInput: { $0 },
                submit: { _, _, _, _, _ in },
                provisionRole: { _, _, _, onPaneCreated in
                    try await onPaneCreated(lostReplyChild.paneID, lostReplyChild.workspacePane.serverID, lostReplyChild.workingDirectory)
                    // Simulate Run ending right before initial bind runs!
                    try await endedMidBindStore.releaseReservation(runID: endedMidBindRunID, coordinatorPairID: caller.pairID)
                    return .init(instance: lostReplyChild, launchedModelSelection: nil)
                },
                now: { now }
            )
            let endedMidBindReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: endedMidBindRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(remoteSource.target)),
                record: .init(roleID: revRole, creationID: endedMidBindCreationID, pluginID: "codex", workingDirectory: root.path, startedAt: now),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                pinnedForkSource: AgentWorkflowPinnedForkSource(remoteSource)
            )
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await endedMidBindRuntime.handle(.provisionRole(endedMidBindReq), caller: caller)
            }
            #expect(endedMidBindCalls.value == 0)

            // 5. R7 (Round 3) — Post-copy `validateForkProcess` error preserves createdSession in BOTH
            // Workflow Fork AND ordinary manual Fork!
            let postCopyErr = AgentForkService.WorkflowForkCreatedSessionError(
                underlyingMessage: "Source process check failed transiently after copy",
                createdSession: .init(sessionID: "ses-r7-postcopy", targetAccountLabel: "Codex", recoveryCommand: "codex resume ses-r7-postcopy")
            )
            let postCopyForkService = AgentForkService(
                source: { $0 == "%1" ? AgentForkSource(pane: srcPaneState) : nil },
                core: { _ in core },
                refresh: { },
                inherit: { _, _ in throw postCopyErr },
                inheritWithOptions: { _, _, _ in throw postCopyErr },
                launch: { _, _, _, _, _, _ in "%99" },
                launchForWorkflow: { _, _, _, prep, _, _ in
                    .init(paneID: "%99", serverID: "1:500", workingDirectory: prep.workingDirectory ?? root.path)
                }
            )
            do {
                _ = try await postCopyForkService.forkForWorkflow(
                    source: try #require(AgentForkSource(pane: srcPaneState)),
                    expectedWorkspacePane: srcWS,
                    options: .init(
                        creationID: UUID(),
                        workingDirectory: root.path,
                        targetSession: nil,
                        preferredRoomName: nil,
                        targetProviderID: nil,
                        modelPolicy: .inheritSource,
                        modelSelection: nil,
                        extraLaunchEnvironment: [:],
                        trustLease: nil,
                        verifyBeforeLaunch: { },
                        fallbackTitleName: "Codex",
                        extraPluginPlaceholderNames: ["codex"]
                    )
                )
                Issue.record("Expected WorkflowForkCreatedSessionError from post-copy inheritWithOptions")
            } catch let err as AgentForkService.WorkflowForkCreatedSessionError {
                #expect(err.createdSession.sessionID == "ses-r7-postcopy")
            }
            do {
                _ = try await postCopyForkService.fork(
                    .init(source: try #require(AgentForkSource(pane: srcPaneState)), inheritsSourceConfiguration: true),
                    creationID: nil
                )
                Issue.record("Expected ordinary Fork to format post-copy recovery message")
            } catch {
                #expect(error.localizedDescription.contains("ses-r7-postcopy"))
                #expect(error.localizedDescription.contains("codex resume ses-r7-postcopy"))
            }

            // 6. R7 (Round 3) — Fork startup wait rejects switched conversation instead of binding wrong session!
            childPaneAlive.setValue(true)
            let wrongChildWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let wrongChildObs = AgentWorkflowObservation(
                pluginID: "codex",
                processID: 804,
                processRuntimeID: "rt-804",
                workspacePane: wrongChildWS,
                paneID: "%12",
                conversationID: "ses-r7-WRONG",
                displayName: "Switched Child",
                workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in [devObs, wrongChildObs] }
            coordinator.agentWorkflowService = AgentWorkflowService(store: store, scan: { _ in [devObs, wrongChildObs] }, schedule: { _ in }, now: { now })
            do {
                _ = try await coordinator.provisionWorkflowRole(
                    run: persistedRun,
                    roleID: revRole,
                    spec: forkSpec,
                    record: persistedRecord,
                    readyComposerSettleDelay: .zero,
                    readinessPollInterval: .milliseconds(5),
                    verifyForkSourceRoomMembership: false,
                    onPaneCreated: { _, _, _ in }
                )
                Issue.record("Expected switched conversation to fail with WorkflowForkCreatedSessionError")
            } catch let err as AgentForkService.WorkflowForkCreatedSessionError {
                #expect(err.createdSession.sessionID == "ses-r7-local-exited")
            }
        }
    }

    @Test
    @MainActor
    func forkFromUncreatedAutoCreateRoleInheritsUpstreamProviderForPreflightModelValidation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r8-provider-preflight-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let customProvider = CodexProviderProfile(
            id: "provider-b",
            name: "Provider B",
            baseURL: "https://example.invalid/v1",
            model: "provider-b-only",
            models: ["provider-b-only"],
            environmentKey: "PROVIDER_B_KEY"
        )
        let codexSettings = try JSONEncoder().encode(CodexSettings(exportTelemetry: false, providers: [customProvider]))

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentCLIClient.self].inspect = { _, _ in
                // swiftlint:disable:next custom_no_number_decimals - Keep all components of the version fixture.
                .available(path: "/usr/local/bin/codex", version: "codex-cli 0.165.0")
            }
            $0[AgentResumeExecutableClient.self].resolve = { _, configured in "/usr/local/bin/\(configured)" }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/usr/local/bin/opencode", arguments: [])
            }
            $0[ProcessRunner.self].run = { _, _, _, _ in
                ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            await registry.enable("codex", host: MockPluginHost(), env: PluginEnv(
                pluginRoot: root.appendingPathComponent("plugin"),
                stateDir: root,
                appVersion: "test",
                settings: codexSettings,
                marketplaceSource: root
            ))
            coordinator.pluginRegistry = registry
            defer { Task { await registry.disable("codex") } }

            let nowLive = Date()
            coordinator.orbieModelCatalogCache["codex|provider-b"] = OrbieModelCatalogCacheEntry(
                settingsRevision: coordinator.pluginSettingsRevision,
                fetchedAt: nowLive,
                models: [.init(id: "provider-b-only", name: "Provider B Only", efforts: ["high"], defaultEffort: "high")]
            )
            coordinator.orbieModelCatalogCache["codex|openai"] = OrbieModelCatalogCacheEntry(
                settingsRevision: coordinator.pluginSettingsRevision,
                fetchedAt: nowLive,
                models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["high"], defaultEffort: "high")]
            )
            coordinator.orbieModelCatalogCache["codex|"] = OrbieModelCatalogCacheEntry(
                settingsRevision: coordinator.pluginSettingsRevision,
                fetchedAt: nowLive,
                models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["high"], defaultEffort: "high")]
            )

            let hostID = UUID(), devRole = UUID(), revRole = UUID()
            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
            var def = AgentWorkflowDefinition(
                name: "R8 Upstream Provider",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
            )
            def.usesRoles = true
            def.setLaunchSpec(
                .init(pluginID: "codex", providerID: "provider-b", destination: .newRoom, workingDirectory: root.path, mode: .fresh),
                for: devRole
            )
            def.setLaunchSpec(
                .init(
                    pluginID: "codex",
                    providerID: nil,
                    modelSelection: .init(model: "provider-b-only", effort: nil),
                    destination: .newRoom,
                    workingDirectory: nil,
                    mode: .fork,
                    forkSource: .role(devRole),
                    forkModelPolicy: .custom
                ),
                for: revRole
            )

            // R8: Fork role B with providerID == nil inherits upstream auto-created role A's "provider-b" catalog!
            let caps = try await coordinator.validateWorkflowAutoCreateRoles(def, instances: [])
            #expect(caps[devRole] != nil && caps[revRole] != nil)

            // Negative path: unknown model on inherited provider-b still rejects!
            var badDef = def
            badDef.setLaunchSpec(
                .init(
                    pluginID: "codex",
                    providerID: nil,
                    modelSelection: .init(model: "missing-model", effort: nil),
                    destination: .newRoom,
                    workingDirectory: nil,
                    mode: .fork,
                    forkSource: .role(devRole),
                    forkModelPolicy: .custom
                ),
                for: revRole
            )
            await #expect(throws: AgentWorkflowStartRejection.self) {
                _ = try await coordinator.validateWorkflowAutoCreateRoles(badDef, instances: [])
            }

            // R8 (Round 3): Upstream Fresh role with `providerID == nil` whose directory X is bound to
            // `provider-p` while downstream Fork role's directory Y is bound to `provider-q`:
            // preflight MUST validate downstream Fork's custom model against X's `provider-p`, NOT Y's `provider-q`!
            let dirX = root.appendingPathComponent("project-x")
            let dirY = root.appendingPathComponent("project-y")
            try FileManager.default.createDirectory(at: dirX, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirY, withIntermediateDirectories: true)
            let providerP = CodexProviderProfile(
                id: "provider-p",
                name: "Provider P",
                baseURL: "https://example.invalid/p/v1",
                model: "provider-p-only",
                models: ["provider-p-only"],
                environmentKey: "PROVIDER_P_KEY"
            )
            let providerQ = CodexProviderProfile(
                id: "provider-q",
                name: "Provider Q",
                baseURL: "https://example.invalid/q/v1",
                model: "provider-q-only",
                models: ["provider-q-only"],
                environmentKey: "PROVIDER_Q_KEY"
            )
            let pqSettings = try JSONEncoder().encode(CodexSettings(exportTelemetry: false, providers: [providerP, providerQ]))
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[RoomDirectoryClient.self].resolve = { $0 }
                $0[AgentCLIClient.self].inspect = { _, _ in
                    // swiftlint:disable:next custom_no_number_decimals - Keep all components of the version fixture.
                    .available(path: "/usr/local/bin/codex", version: "codex-cli 0.165.0")
                }
                $0[AgentResumeExecutableClient.self].resolve = { _, configured in "/usr/local/bin/\(configured)" }
                $0[AccountRegistryClient.self].resolveLaunchTarget = { pluginID, explicit, cwd in
                    guard pluginID == "codex", explicit == nil, let cwd else { return nil }
                    if cwd == dirX.path {
                        return ResolvedSubscriptionLaunch(
                            plugin: .codex,
                            accountID: "acct-p",
                            alias: "P",
                            configDirectory: dirX,
                            usesDefaultDirectory: false,
                            providerID: "provider-p",
                            matchedProjectBinding: true,
                            isExplicitOrConfigured: true
                        )
                    }
                    if cwd == dirY.path {
                        return ResolvedSubscriptionLaunch(
                            plugin: .codex,
                            accountID: "acct-q",
                            alias: "Q",
                            configDirectory: dirY,
                            usesDefaultDirectory: false,
                            providerID: "provider-q",
                            matchedProjectBinding: true,
                            isExplicitOrConfigured: true
                        )
                    }
                    return nil
                }
            } operation: {
                let pqCoordinator = AppCoordinator()
                pqCoordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
                let pqRegistry = PluginRegistry()
                await pqRegistry.enable("codex", host: MockPluginHost(), env: PluginEnv(
                    pluginRoot: root.appendingPathComponent("plugin-pq"),
                    stateDir: root,
                    appVersion: "test",
                    settings: pqSettings,
                    marketplaceSource: root
                ))
                pqCoordinator.pluginRegistry = pqRegistry
                defer { Task { await pqRegistry.disable("codex") } }

                pqCoordinator.orbieModelCatalogCache["codex|provider-p"] = OrbieModelCatalogCacheEntry(
                    settingsRevision: pqCoordinator.pluginSettingsRevision,
                    fetchedAt: nowLive,
                    models: [.init(id: "provider-p-only", name: "Provider P Only", efforts: ["high"], defaultEffort: "high")]
                )
                pqCoordinator.orbieModelCatalogCache["codex|provider-q"] = OrbieModelCatalogCacheEntry(
                    settingsRevision: pqCoordinator.pluginSettingsRevision,
                    fetchedAt: nowLive,
                    models: [.init(id: "provider-q-only", name: "Provider Q Only", efforts: ["high"], defaultEffort: "high")]
                )

                var dirBoundDef = def
                dirBoundDef.setLaunchSpec(
                    .init(pluginID: "codex", providerID: nil, destination: .newRoom, workingDirectory: dirX.path, mode: .fresh),
                    for: devRole
                )
                dirBoundDef.setLaunchSpec(
                    .init(
                        pluginID: "codex",
                        providerID: nil,
                        modelSelection: .init(model: "provider-p-only", effort: nil),
                        destination: .newRoom,
                        workingDirectory: dirY.path,
                        mode: .fork,
                        forkSource: .role(devRole),
                        forkModelPolicy: .custom
                    ),
                    for: revRole
                )
                do {
                    let pqCaps = try await pqCoordinator.validateWorkflowAutoCreateRoles(dirBoundDef, instances: [])
                    #expect(pqCaps[revRole] != nil)
                } catch {
                    Issue.record("Expected upstream directory-bound provider-p model to pass preflight, got \(error)")
                }

                // Downstream dir Y's provider-q model MUST reject because B inherits A's dir X (provider-p)!
                var wrongDirBoundDef = dirBoundDef
                wrongDirBoundDef.setLaunchSpec(
                    .init(
                        pluginID: "codex",
                        providerID: nil,
                        modelSelection: .init(model: "provider-q-only", effort: nil),
                        destination: .newRoom,
                        workingDirectory: dirY.path,
                        mode: .fork,
                        forkSource: .role(devRole),
                        forkModelPolicy: .custom
                    ),
                    for: revRole
                )
                await #expect(throws: AgentWorkflowStartRejection.self) {
                    _ = try await pqCoordinator.validateWorkflowAutoCreateRoles(wrongDirBoundDef, instances: [])
                }

                // R8 (Round 4): Bound live Codex source with `providerID == nil` (native default catalog)
                // while downstream Fork target dir Y is bound to `provider-q`: BOTH preflight AND runtime
                // lazy launch (`provisionWorkflowRole`) MUST validate against native default (NOT Y's `provider-q`)!
                pqCoordinator.orbieModelCatalogCache["codex|openai"] = OrbieModelCatalogCacheEntry(
                    settingsRevision: pqCoordinator.pluginSettingsRevision,
                    fetchedAt: nowLive,
                    models: [.init(id: "default-only", name: "Default Only", efforts: ["high"], defaultEffort: "high")]
                )
                pqCoordinator.orbieModelCatalogCache["codex|"] = OrbieModelCatalogCacheEntry(
                    settingsRevision: pqCoordinator.pluginSettingsRevision,
                    fetchedAt: nowLive,
                    models: [.init(id: "default-only", name: "Default Only", efforts: ["high"], defaultEffort: "high")]
                )
                let srcWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                let boundSrcObs = AgentWorkflowObservation(
                    pluginID: "codex",
                    processID: 888,
                    processRuntimeID: "rt-888",
                    workspacePane: srcWS,
                    paneID: "%88",
                    conversationID: UUID().uuidString,
                    displayName: "Default Codex",
                    workingDirectory: dirX.path,
                    capabilities: .init(maximumInputBytes: 100_000),
                    readiness: .ready
                )
                let boundSrc = boundSrcObs.instance(hostID: hostID, id: UUID())
                let boundSrcPane = PaneState(
                    paneId: "%88",
                    sessionName: "Work",
                    tmuxWindowId: "@88",
                    currentPath: dirX.path,
                    agentSession: .init(paneId: "%88", pluginID: "codex", state: .idle, processRuntimeID: "rt-888"),
                    claudeSessionID: boundSrc.conversationID,
                    workspaceIdentity: srcWS
                )
                let r8Store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger-r8-bound.json"), hostID: hostID)
                _ = try? await r8Store.reconcile([boundSrcObs])
                let r8ForkCore = WorkflowForkTestCore(forkHasSideEffects: false)
                let r8ForkReached = LockIsolated(false)
                let r8InvocationCalled = LockIsolated(0)
                let savedSrcIdentity = AgentSessionIdentity(
                    source: try #require(AgentForkSource(pane: boundSrcPane)),
                    processID: "888",
                    runtimeID: "rt-888"
                )
                let r8Sep = String(PaneInfo.fieldSeparator)
                let r8BaseFields = [
                    "%88", "Work", "0", "0", "codex", dirX.path, "120", "40", "1", "Codex", "", "Codex", "1",
                    "", "", "", "@88", "1:500",
                    srcWS.sessionID.uuidString, srcWS.windowID.uuidString, srcWS.paneID.uuidString,
                    "$1", "", "0", "", "", "",
                ]
                let r8PaneRow27 = r8BaseFields.joined(separator: r8Sep)
                let r8PaneRow29 = (r8BaseFields + ["880", "0"]).joined(separator: r8Sep)
                let r8ProcessRow6 = ["%88", "880", "codex", "0", "1:500", dirX.path].joined(separator: r8Sep)
                try await withDependencies {
                    $0[AgentSessionIdentityClient.self].load = { paneID in paneID == "%88" ? savedSrcIdentity : nil }
                    $0[AgentSessionIdentityClient.self].runtimeID = { pid in pid == "888" ? "rt-888" : nil }
                    $0[AgentSessionIdentityClient.self].codexSessionID = { pid, rt in
                        pid == "888" && rt == "rt-888" ? boundSrc.conversationID : nil
                    }
                    $0[WorkspaceAgentProcessClient.self].invocation = { pid, rt in
                        if pid == "888", rt == "rt-888" {
                            r8InvocationCalled.withValue { $0 += 1 }
                        }
                        return .init(executable: "/usr/local/bin/codex", arguments: [], providerID: nil)
                    }
                    $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                        if executable == "/bin/ps" {
                            return ProcessResult(exitCode: 0, stdout: Data("880 1 zsh\n888 880 codex\n".utf8), stderr: Data())
                        }
                        if arguments.contains("list-panes") {
                            if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                                return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%88\u{1f}\u{1f}\(dirX.path)\n".utf8), stderr: Data())
                            }
                            if let fmt = arguments.last, fmt.contains("#{pane_pid}") {
                                return ProcessResult(exitCode: 0, stdout: Data((r8ProcessRow6 + "\n").utf8), stderr: Data())
                            }
                            return ProcessResult(exitCode: 0, stdout: Data((r8PaneRow27 + "\n").utf8), stderr: Data())
                        }
                        if arguments.contains("display-message") {
                            if let fmt = arguments.last, fmt.contains("#{pane_pid}") {
                                return ProcessResult(exitCode: 0, stdout: Data((r8PaneRow29 + "\n").utf8), stderr: Data())
                            }
                            return ProcessResult(exitCode: 0, stdout: Data((r8PaneRow27 + "\n").utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                } operation: {
                    pqCoordinator.windowManager.setPaneStatesForPreview([boundSrcPane])
                    pqCoordinator.agentWorkflowStore = r8Store
                    pqCoordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in [boundSrcObs] }
                    pqCoordinator.agentWorkflowService = AgentWorkflowService(store: r8Store, scan: { _ in [boundSrcObs] }, schedule: { _ in }, now: { now })
                    pqCoordinator.agentForkService = AgentForkService(
                        source: { $0 == "%88" ? AgentForkSource(pane: boundSrcPane) : nil },
                        core: { _ in r8ForkCore },
                        refresh: { },
                        sourceInvocationWithOptions: { _, _, _ in
                            .init(executable: "/usr/local/bin/codex", arguments: [], providerID: nil)
                        },
                        launch: { _, _, _, _, _, _ in "%89" },
                        launchForWorkflow: { _, _, _, _, _, _ in
                            r8ForkReached.setValue(true)
                            throw AgentWorkflowError("Stopped after validating runtime model")
                        }
                    )

                    var boundDefaultDef = def
                    boundDefaultDef.bind(boundSrc.target, to: devRole)
                    let boundForkSpec = AgentWorkflowAgentLaunchSpec(
                        pluginID: "codex",
                        providerID: nil,
                        modelSelection: .init(model: "default-only", effort: nil),
                        destination: .newRoom,
                        workingDirectory: dirX.path,
                        mode: .fork,
                        forkSource: .role(devRole),
                        forkModelPolicy: .custom
                    )
                    boundDefaultDef.setLaunchSpec(boundForkSpec, for: revRole)
                    // Preflight passes with default-only even though dirX is bound to provider-p in AccountRegistry.
                    do {
                        let capsBound = try await pqCoordinator.validateWorkflowAutoCreateRoles(boundDefaultDef, instances: [boundSrc])
                        #expect(capsBound[revRole] != nil)
                    } catch {
                        Issue.record("Expected bound nil-provider preflight to accept default-only, got \(error)")
                    }
                    // Runtime lazy launch ALSO validates against default-only (NOT dirX's provider-p) and reaches forkForWorkflow!
                    let savedBoundDef = try await r8Store.saveDefinition(boundDefaultDef, expectedRevision: nil)
                    let r8Run = try await r8Store.start(
                        definitionID: savedBoundDef.id,
                        expectedRevision: savedBoundDef.revision,
                        requestID: UUID(),
                        now: now,
                        authorizationExpiresAt: now.addingTimeInterval(3_600),
                        startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
                    )
                    let r8RunStarted = try await r8Store.update(runID: r8Run.id) { execution in
                        _ = try execution.beginProvisioningRole(roleID: revRole, creationID: UUID(), pluginID: "codex", workingDirectory: dirX.path, now: now)
                    }
                    let r8Rec = try #require(r8RunStarted.provisionedRoles?[revRole])
                    do {
                        _ = try await pqCoordinator.provisionWorkflowRole(
                            run: r8RunStarted,
                            roleID: revRole,
                            spec: boundForkSpec,
                            record: r8Rec,
                            verifyForkSourceRoomMembership: false,
                            onPaneCreated: { _, _, _ in }
                        )
                        Issue.record("Expected sentinel stop error after runtime model validation")
                    } catch {
                        #expect(error.localizedDescription.contains("Stopped after validating runtime model"))
                    }
                    #expect(r8ForkReached.value)
                    _ = try await r8Store.update(runID: r8Run.id) { $0.end() }
                    // Downstream dirX's provider-p-only model MUST be rejected at runtime too!
                    let wrongRuntimeForkSpec = AgentWorkflowAgentLaunchSpec(
                        pluginID: "codex",
                        providerID: nil,
                        modelSelection: .init(model: "provider-p-only", effort: nil),
                        destination: .newRoom,
                        workingDirectory: dirX.path,
                        mode: .fork,
                        forkSource: .role(devRole),
                        forkModelPolicy: .custom
                    )
                    var wrongRuntimeDef = savedBoundDef
                    wrongRuntimeDef.setLaunchSpec(wrongRuntimeForkSpec, for: revRole)
                    let savedWrongRuntimeDef = try await r8Store.saveDefinition(wrongRuntimeDef, expectedRevision: savedBoundDef.revision)
                    let wrongRuntimeRun = try await r8Store.start(
                        definitionID: savedWrongRuntimeDef.id,
                        expectedRevision: savedWrongRuntimeDef.revision,
                        requestID: UUID(),
                        now: now,
                        authorizationExpiresAt: now.addingTimeInterval(3_600),
                        startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
                    )
                    let wrongRuntimeStarted = try await r8Store.update(runID: wrongRuntimeRun.id) { execution in
                        _ = try execution.beginProvisioningRole(roleID: revRole, creationID: UUID(), pluginID: "codex", workingDirectory: dirX.path, now: now)
                    }
                    let wrongRuntimeRec = try #require(wrongRuntimeStarted.provisionedRoles?[revRole])
                    r8ForkReached.setValue(false)
                    do {
                        _ = try await pqCoordinator.provisionWorkflowRole(
                            run: wrongRuntimeStarted,
                            roleID: revRole,
                            spec: wrongRuntimeForkSpec,
                            record: wrongRuntimeRec,
                            verifyForkSourceRoomMembership: false,
                            onPaneCreated: { _, _, _ in }
                        )
                        Issue.record("Expected runtime lazy launch to reject downstream dirY provider-q-only model")
                    } catch {
                        #expect(error is AgentModelError)
                    }
                    #expect(!r8ForkReached.value)
                    #expect(r8InvocationCalled.value >= 3)
                }
            }
        }
    }

    // MARK: - Review Round 3 Regressions (R1, R5, R11)

    @Test
    @MainActor
    func remoteRetryPropagatesObservedProcessAndRejectsReplacementWhileLocalFreshRecreationResetsProvenance() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-round3-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // 1. Remote: Participant persisted process A ("rt-A") on pane %12. On retry, Coordinator's request
        // carries observedProcessRuntimeID == nil, yet DelegatedRuntime propagates "rt-A" and "%12" into
        // effectiveProvision.record, and DelegatedStore rejects overwriting "rt-A" with "rt-B" on same pane %12!
        let hostID = UUID(), roomID = UUID(), runID = UUID(), roleID = UUID(), creationID = UUID()
        let caller = DelegatedWorkflowCaller(pairID: "coord-r1", publicKey: "pk", keyID: "kid")
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("delegated-r1.json"), hostID: hostID, now: { now })
        try await delegatedStore.recordProvisionedPane(
            coordinatorPairID: caller.pairID,
            roomID: roomID,
            runID: runID,
            roleID: roleID,
            creationID: creationID,
            paneID: "%12",
            serverID: "1:500",
            pluginID: "codex",
            autoRecycle: true
        )
        try await delegatedStore.recordObservedProcessRuntimeID(
            creationID: creationID,
            runID: runID,
            processRuntimeID: "rt-A"
        )
        let seenObservedRuntimeID = LockIsolated<String?>(nil)
        let seenPaneID = LockIsolated<String?>(nil)
        let replacedAgent = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 912,
            processRuntimeID: "rt-B",
            workspacePane: .init(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%12",
            conversationID: UUID().uuidString,
            displayName: "Replaced",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        ).instance(hostID: hostID, id: UUID())

        let runtime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: AgentWorkflowInputGate(now: { now }),
            temporaryDirectory: root.appendingPathComponent("tmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [] },
            bindProvisionedMember: { _, _ in },
            localOccupiedAgents: { [] },
            refreshCatalog: { [replacedAgent] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provisionRole: { req, _, _, _ in
                seenObservedRuntimeID.setValue(req.record.observedProcessRuntimeID)
                seenPaneID.setValue(req.record.paneID)
                // Even if a buggy provisioner returned replacement B on same pane %12,
                // DelegatedStore.recordProvisionedPane refuses to overwrite "rt-A" with "rt-B"!
                return .init(instance: replacedAgent, launchedModelSelection: nil)
            },
            now: { now }
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await runtime.handle(
                .provisionRole(.init(
                    roomID: roomID,
                    runID: runID,
                    roleID: roleID,
                    roleName: "Rev",
                    spec: .init(pluginID: "codex", destination: .newRoom, workingDirectory: root.path, autoRecycle: true),
                    record: .init(roleID: roleID, creationID: creationID, pluginID: "codex", workingDirectory: root.path, startedAt: now, autoRecycle: true),
                    authorizationExpiresAt: now.addingTimeInterval(3_600)
                )),
                caller: caller
            )
        }
        #expect(seenObservedRuntimeID.value == "rt-A")
        #expect(seenPaneID.value == "%12")
        let preservedRecord = try await delegatedStore.provisionedPane(creationID: creationID, coordinatorPairID: caller.pairID, runID: runID)
        #expect(preservedRecord?.processRuntimeID == "rt-A")

        // 2. Local Fresh controlled pane recreation: previous pane %10 (observed "rt-A") disappeared;
        // recreating a brand-new Fresh pane %11 resets observedProcessRuntimeID so "rt-new" binds cleanly!
        let localHostID = UUID(), devRole = UUID(), freshRole = UUID(), freshCreationID = UUID()
        let newWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let newObs = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 913,
            processRuntimeID: "rt-new",
            workspacePane: newWS,
            paneID: "%11",
            conversationID: UUID().uuidString,
            displayName: "Fresh Recreated",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let sep = String(PaneInfo.fieldSeparator)
        let newPaneRow = [
            "%11", "FreshRoom", "1", "0", "codex", root.path, "120", "40", "1", "codex", "", "codex",
            "1", "", "", "", "@11", "1:500", newWS.sessionID.uuidString, newWS.windowID.uuidString, newWS.paneID.uuidString,
            "$11", "", "",
        ].joined(separator: sep)
        let recreated = LockIsolated(false)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in nil }
            $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes") {
                    if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                        if recreated.value {
                            return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%11\u{1f}\(freshCreationID.uuidString)\u{1f}\(root.path)\n".utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%1\u{1f}\u{1f}\(root.path)\n".utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((newPaneRow + "\n").utf8), stderr: Data())
                }
                if arguments.contains(where: { $0.contains("new-session") || $0.contains("new-window") }) {
                    recreated.setValue(true)
                    return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%11\n".utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    let row = "1:500\u{1f}%11\u{1f}\(newWS.sessionID.uuidString)\u{1f}\(newWS.windowID.uuidString)\u{1f}\(newWS.paneID.uuidString)\n"
                    return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            await registry.enable("codex", host: MockPluginHost(), env: PluginEnv(
                pluginRoot: root.appendingPathComponent("plugin-r1"),
                stateDir: root,
                appVersion: "test",
                settings: Data(#"{"autoRun":true}"#.utf8),
                marketplaceSource: root
            ))
            coordinator.pluginRegistry = registry
            defer { Task { await registry.disable("codex") } }

            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger-r1.json"), hostID: localHostID)
            let devObs = makeObservation(pid: 910, paneID: "%1", displayName: "Dev", directory: root.path)
            let catalog = try await store.reconcile([devObs])
            coordinator.agentWorkflowStore = store
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: localHostID) { _ in recreated.value ? [devObs, newObs] : [devObs] }
            coordinator.agentWorkflowService = AgentWorkflowService(store: store, scan: { _ in recreated.value ? [devObs, newObs] : [devObs] }, schedule: { _ in }, now: { now })

            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
            let n2 = AgentWorkflowNode(name: "Fresh", agentInstanceID: freshRole)
            var def = AgentWorkflowDefinition(
                name: "R1 Fresh Recreate",
                hostID: localHostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: freshRole, name: "Fresh")]
            )
            def.usesRoles = true
            def.bind(catalog[0].target, to: devRole)
            let freshSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: root.path, autoRecycle: true)
            def.setLaunchSpec(freshSpec, for: freshRole)
            let saved = try await store.saveDefinition(def, expectedRevision: nil)
            let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            _ = try await store.update(runID: run.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: freshRole, creationID: freshCreationID, pluginID: "codex", workingDirectory: root.path, now: now)
                try execution.recordProvisionedRolePane(roleID: freshRole, paneID: "%10", serverID: "1:500", workingDirectory: root.path)
                execution.recordObservedProvisionedProcess(roleID: freshRole, processRuntimeID: "rt-A")
            }
            let staleRun = try #require(try await store.snapshot().runs.first { $0.id == run.id })
            let staleRecord = try #require(staleRun.provisionedRoles?[freshRole])
            #expect(staleRecord.observedProcessRuntimeID == "rt-A")

            let provisioned = try await coordinator.provisionWorkflowRole(
                run: staleRun,
                roleID: freshRole,
                spec: freshSpec,
                record: staleRecord,
                readyComposerSettleDelay: .zero,
                readinessPollInterval: .milliseconds(5),
                onPaneCreated: { paneID, serverID, dir in
                    _ = try await store.recordProvisionedRolePaneIfActive(
                        runID: run.id,
                        roleID: freshRole,
                        expectedCreationID: freshCreationID,
                        paneID: paneID,
                        serverID: serverID,
                        workingDirectory: dir
                    )
                }
            )
            #expect(provisioned.instance.paneID == "%11")
            #expect(provisioned.instance.processRuntimeID == "rt-new")
            let updatedRun = try #require(try await store.snapshot().runs.first { $0.id == run.id })
            #expect(updatedRun.provisionedRoles?[freshRole]?.observedProcessRuntimeID == "rt-new")
        }
    }

    @Test
    @MainActor
    func localRoomForkReverifiesRoomMembershipBeforeCopyAndLaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r5-local-room-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let hostID = UUID(), roomID = UUID(), devRole = UUID(), revRole = UUID(), creationID = UUID()
        let srcWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let srcObs = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 951,
            processRuntimeID: "rt-951",
            workspacePane: srcWS,
            paneID: "%1",
            conversationID: UUID().uuidString,
            displayName: "Source",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let memberInRoom = LockIsolated(true)
        let listCalls = LockIsolated(0)
        let snapWithMember = WorkspaceRoomsSnapshot(
            accountID: "acct-r5",
            revision: 1,
            rooms: [.init(id: roomID, name: "Lab", members: [.init(hostID: hostID, paneID: srcWS.paneID)])]
        )
        let quotaR5 = RelayQuotaStatus(
            accountID: "acct-r5",
            accountName: "R5Account",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let forkCore = WorkflowForkTestCore(forkHasSideEffects: true)
        let r5Sep = String(PaneInfo.fieldSeparator)
        let r5BaseFields = [
            "%1", "Lab", "0", "0", "codex", root.path, "120", "40", "1", "Codex", "", "Codex", "1",
            "", "", "", "@1", "1:500",
            srcWS.sessionID.uuidString, srcWS.windowID.uuidString, srcWS.paneID.uuidString,
            "$1", "", "0", "", "", "",
        ]
        let r5PaneRow27 = r5BaseFields.joined(separator: r5Sep)
        let r5PaneRow29 = (r5BaseFields + ["950", "0"]).joined(separator: r5Sep)
        let r5ProcessRow6 = ["%1", "950", "codex", "0", "1:500", root.path].joined(separator: r5Sep)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[RelayAccessClient.self] = RelayAccessClient(
                status: { _, _, _ in RelayAccessStatus(metered: true, quota: quotaR5) },
                removePair: { _, _, _ in },
                validateKey: { _, _ in RelayAccessStatus(metered: true, quota: quotaR5) }
            )
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                // Simulate removing the source Agent from the Room during async Provider inspection!
                memberInRoom.setValue(false)
                return .init(executable: "/usr/local/bin/codex", arguments: [], providerID: nil)
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    return ProcessResult(exitCode: 0, stdout: Data("950 1 zsh\n951 950 codex\n".utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                        return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%1\u{1f}\u{1f}\(root.path)\n".utf8), stderr: Data())
                    }
                    if let fmt = arguments.last, fmt.contains("#{pane_pid}") {
                        return ProcessResult(exitCode: 0, stdout: Data((r5ProcessRow6 + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((r5PaneRow27 + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    if let fmt = arguments.last, fmt.contains("#{pane_pid}") {
                        return ProcessResult(exitCode: 0, stdout: Data((r5PaneRow29 + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((r5PaneRow27 + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in
                    let rev = listCalls.withValue {
                        $0 += 1
                        return $0
                    }
                    return WorkspaceRoomsSnapshot(
                        accountID: "acct-r5",
                        revision: rev,
                        rooms: [.init(id: roomID, name: "Lab", members: memberInRoom.value ? [.init(hostID: hostID, paneID: srcWS.paneID)] : [])]
                    )
                },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) }
            )
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            coordinator.settings.externalServerURL = "https://relay.ctrlx.io"
            await coordinator.refreshWorkspaceRoomSource()

            let registry = PluginRegistry()
            await registry.enable("codex", host: MockPluginHost(), env: PluginEnv(
                pluginRoot: root.appendingPathComponent("plugin-r5"),
                stateDir: root,
                appVersion: "test",
                settings: Data(#"{"autoRun":true}"#.utf8),
                marketplaceSource: root
            ))
            coordinator.pluginRegistry = registry
            defer { Task { await registry.disable("codex") } }

            coordinator.orbieModelCatalogCache["codex|openai"] = OrbieModelCatalogCacheEntry(
                settingsRevision: coordinator.pluginSettingsRevision,
                fetchedAt: Date(),
                models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["high"], defaultEffort: "high")]
            )
            coordinator.orbieModelCatalogCache["codex|"] = OrbieModelCatalogCacheEntry(
                settingsRevision: coordinator.pluginSettingsRevision,
                fetchedAt: Date(),
                models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["high"], defaultEffort: "high")]
            )

            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger-r5.json"), hostID: hostID)
            let catalog = try await store.reconcile([srcObs])
            let srcInstance = catalog[0]
            coordinator.agentWorkflowStore = store
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in [srcObs] }
            coordinator.agentWorkflowService = AgentWorkflowService(store: store, scan: { _ in [srcObs] }, schedule: { _ in }, now: { now })

            let srcPaneState = PaneState(
                paneId: "%1",
                sessionName: "Lab",
                tmuxWindowId: "@1",
                currentPath: root.path,
                agentSession: .init(paneId: "%1", pluginID: "codex"),
                claudeSessionID: srcInstance.conversationID,
                workspaceIdentity: srcWS
            )
            coordinator.windowManager.setPaneStatesForPreview([srcPaneState])
            coordinator.agentForkService = AgentForkService(
                source: { $0 == "%1" ? AgentForkSource(pane: srcPaneState) : nil },
                core: { _ in forkCore },
                refresh: { },
                inherit: { src, dir in try await forkCore.commandForFork(sessionID: src.sessionID, projectPath: dir) },
                sourceInvocationWithOptions: { _, _, _ in
                    // Simulate removing the source Agent from the Room during async Provider inspection!
                    memberInRoom.setValue(false)
                    return .init(executable: "/usr/local/bin/codex", arguments: [], providerID: nil)
                },
                launch: { _, _, _, _, _, _ in "%22" },
                launchForWorkflow: { _, _, _, prep, _, _ in
                    .init(paneID: "%22", serverID: "1:500", workingDirectory: prep.workingDirectory ?? root.path)
                }
            )

            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
            var def = AgentWorkflowDefinition(
                name: "R5 Local Room Fork",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
            )
            def.usesRoles = true
            def.bind(srcInstance.target, to: devRole)
            let forkSpec = AgentWorkflowAgentLaunchSpec(
                pluginID: "codex",
                modelSelection: .init(model: "gpt-5.4", effort: nil),
                destination: .newRoom,
                workingDirectory: root.path,
                mode: .fork,
                forkSource: .agent(srcInstance.target),
                forkModelPolicy: .custom
            )
            def.setLaunchSpec(forkSpec, for: revRole)
            let saved = try await store.saveDefinition(def, expectedRevision: nil)
            let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: roomID)
            let record = try await store.update(runID: run.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: revRole, creationID: creationID, pluginID: "codex", workingDirectory: root.path, now: now)
            }.provisionedRoles![revRole]!

            // Source member is removed during async Provider inspection -> verifyBeforeLaunch MUST block
            // BEFORE native fork copy (`forkCore.forkCalls == 0`) with a Room membership error!
            do {
                _ = try await coordinator.provisionWorkflowRole(
                    run: run,
                    roleID: revRole,
                    spec: forkSpec,
                    record: record,
                    verifyForkSourceRoomMembership: true,
                    onPaneCreated: { _, _, _ in }
                )
                Issue.record("Expected Room membership error before native Fork copy")
            } catch let error as AgentWorkflowError {
                #expect(error.localizedDescription.contains("Room") || error.localizedDescription.contains("member"))
            }
            #expect(await forkCore.forkCalls == 0)
            #expect(listCalls.value >= 2)

            // R5 (Round 4): Default `.inheritSource` Fork MUST ALSO re-verify Room membership after
            // async `inheritedAgentForkLaunch` source inspection and BEFORE `commandForFork` runs!
            _ = try await store.update(runID: run.id) { $0.end() }
            memberInRoom.setValue(true)
            let inheritSourceIdentity = AgentSessionIdentity(
                source: try #require(AgentForkSource(pane: srcPaneState)),
                processID: "951",
                runtimeID: "rt-951"
            )
            let inheritForkCore = WorkflowForkTestCore(forkHasSideEffects: true)
            let inheritListCallsBefore = listCalls.value
            let inheritInvocationCalled = LockIsolated(false)
            let inheritSpec = AgentWorkflowAgentLaunchSpec(
                pluginID: "codex",
                destination: .newRoom,
                workingDirectory: root.path,
                mode: .fork,
                forkSource: .agent(srcInstance.target),
                forkModelPolicy: nil
            )
            var inheritDef = def
            inheritDef.setLaunchSpec(inheritSpec, for: revRole)
            let savedInherit = try await store.saveDefinition(inheritDef, expectedRevision: saved.revision)
            let inheritRun = try await store.start(definitionID: savedInherit.id, expectedRevision: savedInherit.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: roomID)
            let inheritRecord = try await store.update(runID: inheritRun.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: revRole, creationID: UUID(), pluginID: "codex", workingDirectory: root.path, now: now)
            }.provisionedRoles![revRole]!

            await withDependencies {
                $0[AgentSessionIdentityClient.self].load = { paneID in paneID == "%1" ? inheritSourceIdentity : nil }
                $0[AgentSessionIdentityClient.self].runtimeID = { pid in pid == "951" ? "rt-951" : nil }
                $0[AgentSessionIdentityClient.self].codexSessionID = { pid, rt in
                    pid == "951" && rt == "rt-951" ? srcInstance.conversationID : nil
                }
                $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                    // Remove source Agent from Room during async `inheritedAgentForkLaunch` inspection!
                    inheritInvocationCalled.setValue(true)
                    memberInRoom.setValue(false)
                    return .init(executable: "/usr/local/bin/codex", arguments: [], providerID: nil)
                }
            } operation: {
                registry.installCoreForTesting("codex", core: inheritForkCore)
                let inheritPane = PaneState(
                    paneId: "%1",
                    sessionName: "Lab",
                    tmuxWindowId: "@1",
                    currentPath: root.path,
                    agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "rt-951"),
                    claudeSessionID: srcInstance.conversationID,
                    workspaceIdentity: srcWS
                )
                coordinator.windowManager.setPaneStatesForPreview([inheritPane])
                coordinator.agentForkService = AgentForkService(
                    source: { $0 == "%1" ? AgentForkSource(pane: inheritPane) : nil },
                    core: { _ in inheritForkCore },
                    refresh: { },
                    refreshScan: {
                        coordinator.windowManager.updatePaneStates(from: await coordinator.tmuxService.refreshPanes())
                        return await coordinator.refreshAgentCommandIdentity()
                    },
                    inheritWithOptions: { src, projectPath, scanMode in
                        try await coordinator.inheritedAgentForkLaunch(src, projectPath: projectPath, scanMode: scanMode)
                    },
                    launch: { _, _, _, _, _, _ in "%23" },
                    launchForWorkflow: { _, _, _, prep, _, _ in
                        .init(paneID: "%23", serverID: "1:500", workingDirectory: prep.workingDirectory ?? root.path)
                    }
                )
                do {
                    _ = try await coordinator.provisionWorkflowRole(
                        run: inheritRun,
                        roleID: revRole,
                        spec: inheritSpec,
                        record: inheritRecord,
                        verifyForkSourceRoomMembership: true,
                        onPaneCreated: { _, _, _ in }
                    )
                    Issue.record("Expected default .inheritSource Fork to block when Room member is removed before commandForFork")
                } catch {
                    #expect(
                        error.localizedDescription.contains("Room") || error.localizedDescription.contains("member"),
                        "Unexpected error: \(error.localizedDescription)"
                    )
                }
                #expect(inheritInvocationCalled.value)
                #expect(await inheritForkCore.forkCalls == 0)
                #expect(listCalls.value >= inheritListCallsBefore + 3)
            }
        }
    }

    @Test(arguments: [
        "version",
        "lostReply",
        "unverifiedChild",
        "customVersion",
        "customMissingKey",
        "customLostReply",
        "customUnverifiedChild",
    ])
    @MainActor
    func antigravityForkPostCopyAndUnknownOutcomePreventDuplicateCopyOnContinue(failure: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r7-agy-\(failure)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let isCustomProvider = failure.hasPrefix("custom")
        let hostID = UUID(), devRole = UUID(), revRole = UUID(), creationID = UUID()
        let srcWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let childWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let srcSessionID = UUID().uuidString
        let childSessionID = UUID().uuidString
        let srcObs = AgentWorkflowObservation(
            pluginID: "antigravity",
            processID: 971,
            processRuntimeID: "rt-971",
            workspacePane: srcWS,
            paneID: "%1",
            conversationID: srcSessionID,
            displayName: "Agy Dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let childObs = AgentWorkflowObservation(
            pluginID: "antigravity",
            processID: 972,
            processRuntimeID: "rt-972",
            workspacePane: childWS,
            paneID: "%2",
            conversationID: childSessionID,
            displayName: "Agy Rev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let failing = LockIsolated(true)
        let acpCopies = LockIsolated(0)
        let launchedChildPane = LockIsolated(false)
        let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())
        let inMemorySecrets = SecretsService.inMemory()
        if isCustomProvider, failure != "customMissingKey" {
            try await inMemorySecrets.storeSecret("AIza-TEST-KEY", AntigravityAuthentication.geminiKeychainAccount)
        }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = inMemorySecrets
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentResumeExecutableClient.self].resolve = { configured, fallback in configured ?? fallback }
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in nil }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes"), arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                    if launchedChildPane.value {
                        return ProcessResult(
                            exitCode: 0,
                            stdout: Data("1:500\u{1f}%1\u{1f}\u{1f}\(root.path)\n1:500\u{1f}%2\u{1f}\(creationID.uuidString)\u{1f}\(root.path)\n".utf8),
                            stderr: Data()
                        )
                    }
                    return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%1\u{1f}\u{1f}\(root.path)\n".utf8), stderr: Data())
                }
                let isVersionFail = failing.value && (failure == "version" || failure == "customVersion")
                let version = isVersionFail ? "1.5.25" : "1.5.26"
                return ProcessResult(exitCode: 0, stdout: Data(version.utf8), stderr: Data())
            }
            $0[AntigravitySessionClient.self].verify = { _, id in
                if id == childSessionID && failing.value && (failure == "unverifiedChild" || failure == "customUnverifiedChild") {
                    throw AgentResumeConfigurationError("Child unavailable")
                }
            }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                acpCopies.withValue { $0 += 1 }
                if failing.value && (failure == "lostReply" || failure == "customLostReply") {
                    throw AntigravityACPError.timeout
                }
                return childSessionID
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            registry.installCoreForTesting("antigravity", core: agyCore)
            coordinator.pluginRegistry = registry

            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger-r7-agy.json"), hostID: hostID)
            let catalog = try await store.reconcile([srcObs])
            let dev = catalog[0]
            coordinator.agentWorkflowStore = store
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in
                launchedChildPane.value ? [srcObs, childObs] : [srcObs]
            }
            coordinator.agentWorkflowService = AgentWorkflowService(
                store: store,
                scan: { _ in launchedChildPane.value ? [srcObs, childObs] : [srcObs] },
                schedule: { _ in },
                now: { now }
            )

            let srcPaneState = PaneState(
                paneId: "%1",
                sessionName: "Work",
                tmuxWindowId: "@1",
                currentPath: root.path,
                agentSession: .init(paneId: "%1", pluginID: "antigravity", state: .idle, processRuntimeID: "rt-971"),
                claudeSessionID: srcSessionID,
                workspaceIdentity: srcWS
            )
            coordinator.windowManager.setPaneStatesForPreview([srcPaneState])
            coordinator.agentForkService = AgentForkService(
                source: { $0 == "%1" ? AgentForkSource(pane: srcPaneState) : nil },
                core: { _ in agyCore },
                refresh: { },
                inherit: { src, dir in
                    try await agyCore.commandForFork(
                        sessionID: src.sessionID,
                        projectPath: dir,
                        inheriting: .init(executable: "/fixture/agy", arguments: [], version: "1.5.26", processVersion: "1.5.26")
                    )
                },
                sourceInvocationWithOptions: { _, _, _ in
                    .init(executable: "/fixture/agy", arguments: [], version: "1.5.26", processVersion: "1.5.26")
                },
                launch: { _, _, _, _, _, _ in "%2" },
                launchForWorkflow: { _, _, _, prep, _, _ in
                    launchedChildPane.setValue(true)
                    return .init(paneID: "%2", serverID: "1:500", workingDirectory: prep.workingDirectory ?? root.path)
                }
            )

            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
            var def = AgentWorkflowDefinition(
                name: "R7 Antigravity Fork",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
            )
            def.usesRoles = true
            def.bind(dev.target, to: devRole)
            let forkSpec = AgentWorkflowAgentLaunchSpec(
                pluginID: "antigravity",
                providerID: isCustomProvider ? "gemini" : nil,
                destination: .newRoom,
                workingDirectory: root.path,
                mode: .fork,
                forkSource: .role(devRole),
                forkModelPolicy: isCustomProvider ? .targetDefault : nil
            )
            def.setLaunchSpec(forkSpec, for: revRole)
            let saved = try await store.saveDefinition(def, expectedRevision: nil)
            let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            _ = try await store.update(runID: run.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: revRole, creationID: creationID, pluginID: "antigravity", workingDirectory: root.path, now: now)
            }

            func runProvisionAttempt() async throws -> AgentWorkflowProvisionedResult {
                let currentRun = try #require(try await store.snapshot().runs.first { $0.id == run.id })
                let currentRec = try #require(currentRun.provisionedRoles?[revRole])
                do {
                    return try await coordinator.provisionWorkflowRole(
                        run: currentRun,
                        roleID: revRole,
                        spec: forkSpec,
                        record: currentRec,
                        readyComposerSettleDelay: .zero,
                        readinessPollInterval: .milliseconds(5),
                        verifyForkSourceRoomMembership: false,
                        onPaneCreated: { _, _, _ in }
                    )
                } catch let created as AgentForkService.WorkflowForkCreatedSessionError {
                    try await store.recordForkRecoverySession(
                        runID: run.id,
                        roleID: revRole,
                        expectedCreationID: creationID,
                        session: created.createdSession
                    )
                    throw created
                } catch let unknown as AgentForkService.WorkflowForkOutcomeUnknownError {
                    try await store.recordForkCopyBlocked(
                        runID: run.id,
                        roleID: revRole,
                        expectedCreationID: creationID,
                        reason: unknown.reason
                    )
                    throw unknown
                }
            }

            // Attempt 1 fails with the injected failure and pauses the Run (matching AgentWorkflowRunner).
            await #expect(throws: (any Error).self) {
                _ = try await runProvisionAttempt()
            }
            let paused = try await store.update(runID: run.id) { execution in
                execution.pause(reason: "Provision failed")
            }
            let afterFirst = try #require(paused.provisionedRoles?[revRole])
            let isPreCopy = (failure == "version" || failure == "customVersion" || failure == "customMissingKey")
            // Simulate user clicking Continue (`store.resume`) after resolving the transient issue.
            failing.setValue(false)
            if failure == "customMissingKey" {
                try await inMemorySecrets.storeSecret("AIza-TEST-KEY", AntigravityAuthentication.geminiKeychainAccount)
            }
            _ = try await store.resume(runID: run.id, expectedRevision: paused.revision, roundLimit: nil, now: now)
            if isPreCopy {
                // Pre-copy error (BOTH inherited & custom Provider): 0 ACP copies, NO anti-duplicate lock persisted,
                // and once the issue is resolved, Continue MUST succeed with exactly 1 ACP copy!
                #expect(acpCopies.value == 0)
                #expect(afterFirst.forkRecoverySession == nil && afterFirst.forkCopyBlockedReason == nil)
                let recovered = try await runProvisionAttempt()
                #expect(recovered.instance.paneID == "%2")
                #expect(acpCopies.value == 1)
            } else {
                // Post-copy / outcome-unknown error (BOTH inherited & custom Provider): persisted anti-duplicate guard blocks Continue!
                #expect(acpCopies.value == 1)
                if failure == "unverifiedChild" || failure == "customUnverifiedChild" {
                    #expect(afterFirst.forkRecoverySession?.sessionID == childSessionID)
                } else {
                    #expect(afterFirst.forkCopyBlockedReason != nil)
                }
                await #expect(throws: (any Error).self) {
                    _ = try await runProvisionAttempt()
                }
                // Continue MUST NOT invoke `acp.fork` a second time!
                #expect(acpCopies.value == 1)
            }
        }
    }

    @Test
    @MainActor
    func existingRoomForkWithWorkflowDirectoryPinsAndReusesTargetRoom() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r11-existing-room-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let dirX = root.appendingPathComponent("dir-x")
        let dirY = root.appendingPathComponent("dir-y")
        try FileManager.default.createDirectory(at: dirX, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirY, withIntermediateDirectories: true)

        let hostID = UUID(), devRole = UUID(), revRole = UUID()
        let roomYSessionID = UUID(), roomYWindowID = UUID(), roomYPaneID = UUID()
        let roomYIdentity = WorkspacePaneIdentity(serverID: "1:500", sessionID: roomYSessionID, windowID: roomYWindowID, paneID: roomYPaneID)
        let roomYRef = AgentWorkflowSessionReference(roomYIdentity)
        let devObs = makeObservation(pid: 961, paneID: "%1", displayName: "Dev", directory: dirX.path)
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger-r11.json"), hostID: hostID)
        let catalog = try await store.reconcile([devObs])
        let dev = catalog[0]

        let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
        let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
        var def = AgentWorkflowDefinition(
            name: "R11 ExistingRoom Fork",
            hostID: hostID,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")],
            workingDirectory: dirX.path
        )
        def.usesRoles = true
        def.bind(dev.target, to: devRole)
        let forkSpec = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            destination: .existingRoom,
            session: roomYRef,
            workingDirectory: nil,
            mode: .fork,
            forkSource: .role(devRole)
        )
        def.setLaunchSpec(forkSpec, for: revRole)
        let saved = try await store.saveDefinition(def, expectedRevision: nil)

        let roomYDirectory = LockIsolated(dirY.path)
        let snapshotCalls = LockIsolated(0)
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [devObs] },
            schedule: { _ in },
            livePaneSnapshot: {
                snapshotCalls.withValue { $0 += 1 }
                return AgentWorkflowLivePaneSnapshot(sessionDirectories: [roomYRef: roomYDirectory.value])
            },
            now: { now }
        )
        // First start rejects Room Y (`dirY`) vs target (`dirX`), proving `needsRoomSessionDirectories` fetched Room Y!
        let mismatchFingerprint: String
        do {
            _ = try await service.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            Issue.record("Expected directory mismatch rejection reporting Room Y vs target X")
            return
        } catch let rejection as AgentWorkflowStartRejection {
            let check = try #require(rejection.directoryMismatch)
            let revCheck = try #require(check.roles.first { $0.roleID == revRole })
            #expect(revCheck.source == .autoCreateExistingRoom)
            #expect(revCheck.rawDirectory == dirY.path)
            mismatchFingerprint = check.fingerprint
        }
        #expect(snapshotCalls.value == 1)

        // D2: Even supplying the mismatch fingerprint MUST still reject cross-directory start!
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await service.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                confirmedDirectoryFingerprint: mismatchFingerprint,
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
        }
        #expect(snapshotCalls.value == 2)

        // Aligning Room Y to `dirX` lets Start succeed, pins `dirX`, and reuses Room Y at launch!
        roomYDirectory.setValue(dirX.path)
        let run = try await service.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        #expect(snapshotCalls.value == 3)
        #expect(run.pinnedAutoCreateDirectories?[revRole] == dirX.path)

        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            let roomYPane = PaneInfo(
                paneId: "%20",
                target: "RoomY:0.0",
                sessionName: "RoomY",
                windowIndex: 0,
                tmuxWindowId: "@20",
                paneIndex: 0,
                command: "zsh",
                currentPath: dirX.path,
                width: 120,
                height: 40,
                isActive: true,
                windowName: "shell",
                directoryPath: dirX.path,
                workspaceIdentity: roomYIdentity
            )
            let resolved = try coordinator.resolveWorkflowLaunchDestination(
                run: run,
                roleID: revRole,
                roleName: "Rev",
                spec: forkSpec,
                panes: [roomYPane]
            )
            #expect(resolved.session?.sessionName == "RoomY")
            #expect(resolved.workingDirectory == dirX.path)
        }
    }

    // MARK: - Review Round 6 Regressions (R5, R7)

    @Test
    @MainActor
    func antigravityRoomMembershipRevokedDuringSessionVerifyBlocksBeforeACPFork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r5-agy-verify-revoke-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let hostID = UUID(), roomID = UUID(), devRole = UUID(), revRole = UUID(), creationID = UUID()
        let srcWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let srcSessionID = UUID().uuidString
        let srcObs = AgentWorkflowObservation(
            pluginID: "antigravity",
            processID: 981,
            processRuntimeID: "rt-981",
            workspacePane: srcWS,
            paneID: "%1",
            conversationID: srcSessionID,
            displayName: "Agy Source",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let memberInRoom = LockIsolated(true)
        let listCalls = LockIsolated(0)
        let verifyRan = LockIsolated(false)
        let acpCopies = LockIsolated(0)
        let quota = RelayQuotaStatus(
            accountID: "acct-r5-agy",
            accountName: "R5Agy",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let snapWithMember = WorkspaceRoomsSnapshot(
            accountID: "acct-r5-agy",
            revision: 1,
            rooms: [.init(id: roomID, name: "Lab", members: [.init(hostID: hostID, paneID: srcWS.paneID)])]
        )
        let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentResumeExecutableClient.self].resolve = { configured, fallback in configured ?? fallback }
            $0[RelayAccessClient.self] = RelayAccessClient(
                status: { _, _, _ in RelayAccessStatus(metered: true, quota: quota) },
                removePair: { _, _, _ in },
                validateKey: { _, _ in RelayAccessStatus(metered: true, quota: quota) }
            )
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in
                    let rev = listCalls.withValue {
                        $0 += 1
                        return $0
                    }
                    return WorkspaceRoomsSnapshot(
                        accountID: "acct-r5-agy",
                        revision: rev,
                        rooms: [.init(id: roomID, name: "Lab", members: memberInRoom.value ? [.init(hostID: hostID, paneID: srcWS.paneID)] : [])]
                    )
                },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) }
            )
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes"), arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                    return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%1\u{1f}\u{1f}\(root.path)\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data("1.5.26\n".utf8), stderr: Data())
            }
            $0[AntigravitySessionClient.self].verify = { _, id in
                if id == srcSessionID {
                    // Simulate removing the source Agent from the Room DURING async `sessions.verify`!
                    verifyRan.setValue(true)
                    memberInRoom.setValue(false)
                }
            }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                acpCopies.withValue { $0 += 1 }
                return UUID().uuidString
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            coordinator.settings.externalServerURL = "https://relay.ctrlx.io"
            await coordinator.refreshWorkspaceRoomSource()

            let registry = PluginRegistry()
            registry.installCoreForTesting("antigravity", core: agyCore)
            coordinator.pluginRegistry = registry

            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger-r5-agy.json"), hostID: hostID)
            let catalog = try await store.reconcile([srcObs])
            let srcInstance = catalog[0]
            coordinator.agentWorkflowStore = store
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in [srcObs] }
            coordinator.agentWorkflowService = AgentWorkflowService(store: store, scan: { _ in [srcObs] }, schedule: { _ in }, now: { now })

            let srcPaneState = PaneState(
                paneId: "%1",
                sessionName: "Lab",
                tmuxWindowId: "@1",
                currentPath: root.path,
                agentSession: .init(paneId: "%1", pluginID: "antigravity", state: .idle, processRuntimeID: "rt-981"),
                claudeSessionID: srcSessionID,
                workspaceIdentity: srcWS
            )
            coordinator.windowManager.setPaneStatesForPreview([srcPaneState])
            coordinator.agentForkService = AgentForkService(
                source: { $0 == "%1" ? AgentForkSource(pane: srcPaneState) : nil },
                core: { _ in agyCore },
                refresh: { },
                inherit: { src, dir in
                    try await agyCore.commandForFork(
                        sessionID: src.sessionID,
                        projectPath: dir,
                        inheriting: .init(executable: "/fixture/agy", arguments: [], version: "1.5.26", processVersion: "1.5.26")
                    )
                },
                launch: { _, _, _, _, _, _ in "%2" },
                launchForWorkflow: { _, _, _, prep, _, _ in
                    .init(paneID: "%2", serverID: "1:500", workingDirectory: prep.workingDirectory ?? root.path)
                }
            )

            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
            var def = AgentWorkflowDefinition(
                name: "R5 Agy Verify Revoke",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
            )
            def.usesRoles = true
            def.bind(srcInstance.target, to: devRole)
            let forkSpec = AgentWorkflowAgentLaunchSpec(
                pluginID: "antigravity",
                destination: .newRoom,
                workingDirectory: root.path,
                mode: .fork,
                forkSource: .agent(srcInstance.target)
            )
            def.setLaunchSpec(forkSpec, for: revRole)
            let saved = try await store.saveDefinition(def, expectedRevision: nil)
            let run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: roomID)
            let record = try await store.update(runID: run.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: revRole, creationID: creationID, pluginID: "antigravity", workingDirectory: root.path, now: now)
            }.provisionedRoles![revRole]!

            do {
                _ = try await coordinator.provisionWorkflowRole(
                    run: run,
                    roleID: revRole,
                    spec: forkSpec,
                    record: record,
                    verifyForkSourceRoomMembership: true,
                    onPaneCreated: { _, _, _ in }
                )
                Issue.record("Expected Room membership revocation inside AntigravitySessionClient.verify to block before acp.fork")
            } catch let error as AgentWorkflowError {
                #expect(error.localizedDescription.contains("Room") || error.localizedDescription.contains("member"))
            } catch {
                Issue.record("Expected retryable AgentWorkflowError (NOT WorkflowForkOutcomeUnknownError), got \(error)")
            }
            #expect(verifyRan.value)
            #expect(acpCopies.value == 0)
        }
    }

    @Test
    @MainActor
    func antigravityLiveACPInitializeFailureRetriesWhileExitTimeoutPreservesRecoveryOnContinue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r7-live-acp-wf-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let hostID = UUID(), devRole = UUID(), revRole = UUID()
        let srcWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let childWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let srcSessionID = UUID().uuidString
        let childSessionID = UUID().uuidString
        let modeFile = root.appendingPathComponent("acp-mode.txt")
        let forkCountFile = root.appendingPathComponent("acp-forks.log")
        let acpBin = root.appendingPathComponent("fixture-agy-acp")
        // swiftlint:disable custom_no_number_decimals - JSON-RPC protocol version string.
        let script = """
        #!/usr/bin/python3
        import json, sys, time
        mode = open(\(String(reflecting: modeFile.path))).read().strip()
        for line in sys.stdin:
            req = json.loads(line)
            if req['method'] == 'initialize':
                if mode == 'initFail':
                    print(json.dumps({'jsonrpc': '2.0', 'id': req['id'], 'error': {'code': -32000, 'message': 'init failed'}}), flush=True)
                    sys.exit(0)
                print(json.dumps({'jsonrpc': '2.0', 'id': req['id'], 'result': {'protocolVersion': 1, 'agentCapabilities': {'sessionCapabilities': {'fork': {}}}}}), flush=True)
            elif req['method'] == 'session/fork':
                with open(\(String(reflecting: forkCountFile.path)), 'a') as f:
                    f.write('fork\\n')
                print(json.dumps({'jsonrpc': '2.0', 'id': req['id'], 'result': {'sessionId': \(String(reflecting: childSessionID))}}), flush=True)
                if mode == 'exitTimeout':
                    time.sleep(10)
        """
        // swiftlint:enable custom_no_number_decimals
        try Data(script.utf8).write(to: acpBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: acpBin.path)

        let srcObs = AgentWorkflowObservation(
            pluginID: "antigravity",
            processID: 985,
            processRuntimeID: "rt-985",
            workspacePane: srcWS,
            paneID: "%1",
            conversationID: srcSessionID,
            displayName: "Agy Dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let childObs = AgentWorkflowObservation(
            pluginID: "antigravity",
            processID: 986,
            processRuntimeID: "rt-986",
            workspacePane: childWS,
            paneID: "%2",
            conversationID: childSessionID,
            displayName: "Agy Rev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let launchedChild = LockIsolated(false)
        let activeCreationID = LockIsolated(UUID())
        let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())

        try await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in nil }
            $0[AgentResumeExecutableClient.self].resolve = { configured, fallback in configured ?? fallback }
            $0[AntigravityACPClient.self] = .liveValue
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes"), arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                    if launchedChild.value {
                        return ProcessResult(
                            exitCode: 0,
                            stdout: Data("1:500\u{1f}%1\u{1f}\u{1f}\(root.path)\n1:500\u{1f}%2\u{1f}\(activeCreationID.value.uuidString)\u{1f}\(root.path)\n".utf8),
                            stderr: Data()
                        )
                    }
                    return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%1\u{1f}\u{1f}\(root.path)\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data("1.5.26\n".utf8), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            registry.installCoreForTesting("antigravity", core: agyCore)
            coordinator.pluginRegistry = registry

            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger-r7-live-acp.json"), hostID: hostID)
            let catalog = try await store.reconcile([srcObs])
            let dev = catalog[0]
            coordinator.agentWorkflowStore = store
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in
                launchedChild.value ? [srcObs, childObs] : [srcObs]
            }
            coordinator.agentWorkflowService = AgentWorkflowService(
                store: store,
                scan: { _ in launchedChild.value ? [srcObs, childObs] : [srcObs] },
                schedule: { _ in },
                now: { now }
            )

            let srcPaneState = PaneState(
                paneId: "%1",
                sessionName: "Work",
                tmuxWindowId: "@1",
                currentPath: root.path,
                agentSession: .init(paneId: "%1", pluginID: "antigravity", state: .idle, processRuntimeID: "rt-985"),
                claudeSessionID: srcSessionID,
                workspaceIdentity: srcWS
            )
            coordinator.windowManager.setPaneStatesForPreview([srcPaneState])
            coordinator.agentForkService = AgentForkService(
                source: { $0 == "%1" ? AgentForkSource(pane: srcPaneState) : nil },
                core: { _ in agyCore },
                refresh: { },
                inherit: { src, dir in
                    try await agyCore.commandForFork(
                        sessionID: src.sessionID,
                        projectPath: dir,
                        inheriting: .init(executable: acpBin.path, arguments: [], version: "1.5.26", processVersion: "1.5.26")
                    )
                },
                launch: { _, _, _, _, _, _ in "%2" },
                launchForWorkflow: { _, _, _, prep, _, _ in
                    launchedChild.setValue(true)
                    return .init(paneID: "%2", serverID: "1:500", workingDirectory: prep.workingDirectory ?? root.path)
                }
            )

            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
            var def = AgentWorkflowDefinition(
                name: "R7 Live ACP Workflow",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
            )
            def.usesRoles = true
            def.bind(dev.target, to: devRole)
            let forkSpec = AgentWorkflowAgentLaunchSpec(
                pluginID: "antigravity",
                destination: .newRoom,
                workingDirectory: root.path,
                mode: .fork,
                forkSource: .role(devRole)
            )
            def.setLaunchSpec(forkSpec, for: revRole)
            let saved = try await store.saveDefinition(def, expectedRevision: nil)

            func forkCount() -> Int {
                let text = (try? String(contentsOf: forkCountFile, encoding: .utf8)) ?? ""
                return text.split(separator: "\n").count
            }

            // A. ACP `initialize` failure stays retryable (no `forkCopyBlockedReason`), then Continue succeeds!
            try Data("initFail".utf8).write(to: modeFile)
            let runA = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            let creationA = UUID()
            activeCreationID.setValue(creationA)
            let startedA = try await store.update(runID: runA.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: revRole, creationID: creationA, pluginID: "antigravity", workingDirectory: root.path, now: now)
            }
            do {
                _ = try await coordinator.provisionWorkflowRole(
                    run: startedA,
                    roleID: revRole,
                    spec: forkSpec,
                    record: try #require(startedA.provisionedRoles?[revRole]),
                    readyComposerSettleDelay: .zero,
                    readinessPollInterval: .milliseconds(5),
                    verifyForkSourceRoomMembership: false,
                    onPaneCreated: { _, _, _ in }
                )
                Issue.record("Expected ACP initialize failure")
            } catch is AgentForkService.WorkflowForkOutcomeUnknownError {
                Issue.record("ACP initialize failure must stay retryable, NOT WorkflowForkOutcomeUnknownError")
            } catch is AgentForkService.WorkflowForkCreatedSessionError {
                Issue.record("ACP initialize failure did not create a session")
            } catch {
                // Expected pre-copy retryable error.
            }
            #expect(forkCount() == 0)
            let pausedA = try await store.update(runID: runA.id) { $0.pause(reason: "init failed") }
            try Data("ok".utf8).write(to: modeFile)
            let resumedA = try await store.resume(runID: runA.id, expectedRevision: pausedA.revision, roundLimit: nil, now: now)
            let provisionedA = try await coordinator.provisionWorkflowRole(
                run: resumedA,
                roleID: revRole,
                spec: forkSpec,
                record: try #require(resumedA.provisionedRoles?[revRole]),
                readyComposerSettleDelay: .zero,
                readinessPollInterval: .milliseconds(5),
                verifyForkSourceRoomMembership: false,
                onPaneCreated: { _, _, _ in }
            )
            #expect(provisionedA.instance.paneID == "%2")
            #expect(forkCount() == 1)
            _ = try await store.update(runID: runA.id) { $0.end() }

            // B. Subprocess returns valid `childSessionID` then hangs on exit -> timeout preserves
            //    `WorkflowForkCreatedSessionError(childSessionID)` and blocks duplicate Fork on Continue!
            launchedChild.setValue(false)
            try Data("exitTimeout".utf8).write(to: modeFile)
            let runB = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            let creationB = UUID()
            activeCreationID.setValue(creationB)
            let startedB = try await store.update(runID: runB.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: revRole, creationID: creationB, pluginID: "antigravity", workingDirectory: root.path, now: now)
            }
            do {
                try await AntigravityACPClient.$timeoutOverride.withValue(.seconds(2)) {
                    _ = try await coordinator.provisionWorkflowRole(
                        run: startedB,
                        roleID: revRole,
                        spec: forkSpec,
                        record: try #require(startedB.provisionedRoles?[revRole]),
                        readyComposerSettleDelay: .zero,
                        readinessPollInterval: .milliseconds(5),
                        verifyForkSourceRoomMembership: false,
                        onPaneCreated: { _, _, _ in }
                    )
                }
                Issue.record("Expected exit-cleanup timeout after session/fork")
            } catch let created as AgentForkService.WorkflowForkCreatedSessionError {
                #expect(created.createdSession.sessionID == childSessionID)
                _ = try await store.pauseWithForkGuard(
                    runID: runB.id,
                    roleID: revRole,
                    expectedCreationID: creationB,
                    expectedControlRevision: startedB.controlRevision ?? 0,
                    guard: .recoverySession(created.createdSession),
                    pauseReason: created.localizedDescription
                )
            }
            #expect(forkCount() == 2)
            let pausedB = try #require(try await store.snapshot().runs.first { $0.id == runB.id })
            #expect(pausedB.status == .paused)
            #expect(pausedB.provisionedRoles?[revRole]?.forkRecoverySession?.sessionID == childSessionID)
            let resumedB = try await store.resume(runID: runB.id, expectedRevision: pausedB.revision, roundLimit: nil, now: now)
            await #expect(throws: AgentForkService.WorkflowForkCreatedSessionError.self) {
                _ = try await coordinator.provisionWorkflowRole(
                    run: resumedB,
                    roleID: revRole,
                    spec: forkSpec,
                    record: try #require(resumedB.provisionedRoles?[revRole]),
                    readyComposerSettleDelay: .zero,
                    readinessPollInterval: .milliseconds(5),
                    verifyForkSourceRoomMembership: false,
                    onPaneCreated: { _, _, _ in }
                )
            }
            #expect(forkCount() == 2)
        }
    }

    @Test
    func forkGuardPersistenceFailureHaltsLocalRunnerAndLatchesRemoteRetryWithoutDuplicateCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r7-persist-guard-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let localDir = root.appendingPathComponent("local-store", isDirectory: true)
        let remoteDir = root.appendingPathComponent("remote-store", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)

        // 1. Local real `AgentWorkflowRunner`: when persisting the anti-duplicate Fork guard fails
        //    transiently, Runner MUST NOT silently pause without the guard; it halts scheduling so
        //    restoring storage and calling `schedule` NEVER triggers a second Fork copy!
        let hostID = UUID(), devRole = UUID(), revRole = UUID()
        let localLedger = localDir.appendingPathComponent("ledger.json")
        let localStore = AgentWorkflowStore(fileURL: localLedger, hostID: hostID)
        let devObs = makeObservation(pid: 991, paneID: "%1", displayName: "Dev", directory: root.path)
        let catalog = try await localStore.reconcile([devObs])
        let dev = catalog[0]

        let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
        let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
        var def = AgentWorkflowDefinition(
            name: "R7 Guard Persistence",
            hostID: hostID,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
        )
        def.usesRoles = true
        def.bind(dev.target, to: devRole)
        def.setLaunchSpec(
            .init(pluginID: "antigravity", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .role(devRole)),
            for: revRole
        )
        let saved = try await localStore.saveDefinition(def, expectedRevision: nil)
        let run = try await localStore.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        // Finish node 1 so node 2 (`revRole`) is immediately eligible for lazy provisioning.
        _ = try await localStore.update(runID: run.id) { execution in
            let call1 = try execution.prepareInvocation(nodeID: n1.id, now: now)
            try execution.beginWriting(invocationID: call1.id, instance: dev, now: now)
            try execution.didWrite(invocationID: call1.id)
            try execution.accept(invocationID: call1.id, instance: dev, nativeTurnID: "turn-1")
            try execution.succeed(.init(invocationID: call1.id, nativeTurnID: "turn-1", text: "Done", completedAt: now), instance: dev, now: now)
        }

        let localCopyCount = LockIsolated(0)
        let runnerHaltedReason = LockIsolated<String?>(nil)
        let savedLedgerBackup = LockIsolated<Data?>(nil)
        let runner = AgentWorkflowRunner(
            store: localStore,
            transport: AgentWorkflowTransport(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            provisionRole: { _, _, _, _, _, _ in
                localCopyCount.withValue { $0 += 1 }
                // Sabotage storage right before Runner persists the anti-duplicate Fork guard!
                let backup = try Data(contentsOf: localLedger)
                savedLedgerBackup.setValue(backup)
                try FileManager.default.removeItem(at: localDir)
                try Data("not a directory".utf8).write(to: localDir)
                throw AgentForkService.WorkflowForkCreatedSessionError(
                    underlyingMessage: "Child verification failed after copy",
                    createdSession: .init(
                        sessionID: "ses-r7-persist-local",
                        targetAccountLabel: "Antigravity",
                        recoveryCommand: "agy --conversation ses-r7-persist-local"
                    )
                )
            },
            now: { now },
            onFailure: { reason in
                runnerHaltedReason.setValue(reason)
            }
        )
        await runner.schedule(runID: run.id)
        for _ in 0..<100 where runnerHaltedReason.value == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(localCopyCount.value == 1)
        #expect(runnerHaltedReason.value != nil)

        // Restore storage: Run must NOT have been silently paused without its fork guard, and
        // scheduling again on the halted Runner must NOT run a second Fork!
        try FileManager.default.removeItem(at: localDir)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        if let backup = savedLedgerBackup.value {
            try backup.write(to: localLedger)
        }
        let persistedLocal = try #require(try await localStore.snapshot().runs.first { $0.id == run.id })
        #expect(persistedLocal.status == .running)
        await runner.schedule(runID: run.id)
        try await Task.sleep(for: .milliseconds(40))
        #expect(localCopyCount.value == 1)

        // 2. Remote real `AgentWorkflowDelegatedRuntime`: persistence failure on Participant Host
        //    is NOT swallowed; after storage recovers, replaying `.provisionRole` flushes the latched
        //    guard to disk and returns the recovery/block response with 0 duplicate Fork copies!
        let remoteHostID = UUID(), remoteRoomID = UUID(), remoteRunID = UUID()
        let caller = DelegatedWorkflowCaller(pairID: "coord-r7-persist", publicKey: "pk", keyID: "kid")
        let remoteSource = makeObservation(pid: 992, paneID: "%10", displayName: "RemoteSrc", directory: root.path).instance(hostID: remoteHostID, id: UUID())
        let remoteLedger = remoteDir.appendingPathComponent("delegated.json")
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: remoteLedger, hostID: remoteHostID, now: { now })
        let remoteCopyCount = LockIsolated(0)
        let remoteBackup = LockIsolated<Data?>(nil)
        let remoteRuntime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: AgentWorkflowInputGate(now: { now }),
            temporaryDirectory: root.appendingPathComponent("remote-persist-tmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [remoteSource.agentID] },
            bindProvisionedMember: { _, _ in },
            localOccupiedAgents: { [] },
            refreshCatalog: { [remoteSource] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provisionRole: { _, _, _, _ in
                remoteCopyCount.withValue { $0 += 1 }
                remoteBackup.setValue(try? Data(contentsOf: remoteLedger))
                try FileManager.default.removeItem(at: remoteDir)
                try Data("not a directory".utf8).write(to: remoteDir)
                throw AgentForkService.WorkflowForkCreatedSessionError(
                    underlyingMessage: "Remote post-copy error",
                    createdSession: .init(
                        sessionID: "ses-r7-persist-remote",
                        targetAccountLabel: "Antigravity",
                        recoveryCommand: "agy --conversation ses-r7-persist-remote"
                    )
                )
            },
            now: { now }
        )
        let remoteCreationID = UUID()
        let remoteReq = RemoteWorkflowProvisionRequest(
            roomID: remoteRoomID,
            runID: remoteRunID,
            roleID: revRole,
            roleName: "Rev",
            spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(remoteSource.target)),
            record: .init(roleID: revRole, creationID: remoteCreationID, pluginID: "codex", workingDirectory: root.path, startedAt: now),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            pinnedForkSource: AgentWorkflowPinnedForkSource(remoteSource)
        )
        // Attempt 1 fails because persisting the recovery guard fails (never swallowed by `try?`).
        await #expect(throws: (any Error).self) {
            _ = try await remoteRuntime.handle(.provisionRole(remoteReq), caller: caller)
        }
        #expect(remoteCopyCount.value == 1)

        // Restore Participant storage and retry -> latched guard flushes to disk & returns recovery with 0 extra copies!
        try FileManager.default.removeItem(at: remoteDir)
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        if let backup = remoteBackup.value {
            try backup.write(to: remoteLedger)
        }
        let remoteRetryResp = try await remoteRuntime.handle(.provisionRole(remoteReq), caller: caller)
        #expect(remoteCopyCount.value == 1)
        #expect(remoteRetryResp.forkRecoverySession?.sessionID == "ses-r7-persist-remote")
        let persistedPane = try await delegatedStore.provisionedPane(creationID: remoteCreationID, coordinatorPairID: caller.pairID, runID: remoteRunID)
        #expect(persistedPane?.forkRecoverySession?.sessionID == "ses-r7-persist-remote")
    }

    // MARK: - Review Round 7 Regressions (R5, R7)

    @Test
    @MainActor
    func roomMembershipCallbackRevocationAndExpiryRejectBeforeNativeForkLocalAndRemote() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r5-callback-revoke-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // 1. Remote Participant Host: `releaseReservation` called DURING the final `roomMembers`
        //    callback (which still returns `[remoteSource.agentID]`) MUST fail `verifyBeforeLaunch`
        //    before native Fork copy runs; expired authorization MUST also fail `isProvisioningActive`!
        let remoteHostID = UUID(), remoteRoomID = UUID(), remoteRunID = UUID(), revRole = UUID()
        let caller = DelegatedWorkflowCaller(pairID: "coord-r5-cb", publicKey: "pk", keyID: "kid")
        let remoteSource = makeObservation(pid: 993, paneID: "%15", displayName: "RemoteSrc", directory: root.path).instance(hostID: remoteHostID, id: UUID())
        let remoteClock = LockIsolated(now)
        let delegatedStore = AgentWorkflowDelegatedStore(
            fileURL: root.appendingPathComponent("delegated-r5-cb.json"),
            hostID: remoteHostID,
            now: { remoteClock.value }
        )
        let roomMembersCalls = LockIsolated(0)
        let remoteCopyCalls = LockIsolated(0)
        let remoteRuntime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: AgentWorkflowInputGate(now: { remoteClock.value }),
            temporaryDirectory: root.appendingPathComponent("remote-cb-tmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in
                let call = roomMembersCalls.withValue {
                    $0 += 1
                    return $0
                }
                // Call 1 is pre-permit check; Call 2 is inside `verifyBeforeLaunch` right before launch.
                // Release the Run during Call 2 while still returning a snapshot containing `remoteSource`!
                if call == 2 {
                    try await delegatedStore.releaseReservation(runID: remoteRunID, coordinatorPairID: caller.pairID)
                }
                return [remoteSource.agentID]
            },
            bindProvisionedMember: { _, _ in },
            localOccupiedAgents: { [] },
            refreshCatalog: { [remoteSource] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provisionRole: { _, _, verifyBeforeLaunch, _ in
                try await verifyBeforeLaunch()
                remoteCopyCalls.withValue { $0 += 1 }
                return .init(instance: remoteSource, launchedModelSelection: nil)
            },
            now: { remoteClock.value }
        )
        let remoteReq = RemoteWorkflowProvisionRequest(
            roomID: remoteRoomID,
            runID: remoteRunID,
            roleID: revRole,
            roleName: "Rev",
            spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(remoteSource.target)),
            record: .init(roleID: revRole, creationID: UUID(), pluginID: "codex", workingDirectory: root.path, startedAt: now),
            authorizationExpiresAt: now.addingTimeInterval(600),
            pinnedForkSource: AgentWorkflowPinnedForkSource(remoteSource)
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await remoteRuntime.handle(.provisionRole(remoteReq), caller: caller)
        }
        #expect(roomMembersCalls.value >= 2)
        #expect(remoteCopyCalls.value == 0)

        // Expiry check inside `isProvisioningActive`: advancing clock past `authorizationExpiresAt`
        // during `roomMembers` MUST also fail `verifyBeforeLaunch`!
        let expiryRunID = UUID()
        let expiryRoomCalls = LockIsolated(0)
        let expiryRuntime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: AgentWorkflowInputGate(now: { remoteClock.value }),
            temporaryDirectory: root.appendingPathComponent("remote-exp-tmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in
                let call = expiryRoomCalls.withValue {
                    $0 += 1
                    return $0
                }
                if call == 2 {
                    remoteClock.setValue(now.addingTimeInterval(1_200))
                }
                return [remoteSource.agentID]
            },
            bindProvisionedMember: { _, _ in },
            localOccupiedAgents: { [] },
            refreshCatalog: { [remoteSource] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provisionRole: { _, _, verifyBeforeLaunch, _ in
                try await verifyBeforeLaunch()
                remoteCopyCalls.withValue { $0 += 1 }
                return .init(instance: remoteSource, launchedModelSelection: nil)
            },
            now: { remoteClock.value }
        )
        let expiryReq = RemoteWorkflowProvisionRequest(
            roomID: remoteRoomID,
            runID: expiryRunID,
            roleID: revRole,
            roleName: "Rev",
            spec: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork, forkSource: .agent(remoteSource.target)),
            record: .init(roleID: revRole, creationID: UUID(), pluginID: "codex", workingDirectory: root.path, startedAt: now),
            authorizationExpiresAt: now.addingTimeInterval(600),
            pinnedForkSource: AgentWorkflowPinnedForkSource(remoteSource)
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await expiryRuntime.handle(.provisionRole(expiryReq), caller: caller)
        }
        #expect(expiryRoomCalls.value >= 2)
        #expect(remoteCopyCalls.value == 0)

        // 2. Local Host: pausing the Run DURING `RelayRoomsClient.list` (which still returns
        //    the source Agent as a Room member!) MUST fail `forkVerifyBeforeLaunch`'s post-membership
        //    re-check with 0 native ACP copies!
        let localHostID = UUID(), localRoomID = UUID(), devRole = UUID(), localCreationID = UUID()
        let srcWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let srcSessionID = UUID().uuidString
        let srcObs = AgentWorkflowObservation(
            pluginID: "antigravity",
            processID: 994,
            processRuntimeID: "rt-994",
            workspacePane: srcWS,
            paneID: "%1",
            conversationID: srcSessionID,
            displayName: "LocalSrc",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let localStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("local-r5-cb.json"), hostID: localHostID)
        let catalog = try await localStore.reconcile([srcObs])
        let srcInstance = catalog[0]
        let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
        let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
        var def = AgentWorkflowDefinition(
            name: "Local R5 Post-Membership Recheck",
            hostID: localHostID,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
        )
        def.usesRoles = true
        def.bind(srcInstance.target, to: devRole)
        let forkSpec = AgentWorkflowAgentLaunchSpec(
            pluginID: "antigravity",
            destination: .newRoom,
            workingDirectory: root.path,
            mode: .fork,
            forkSource: .agent(srcInstance.target)
        )
        def.setLaunchSpec(forkSpec, for: revRole)
        let saved = try await localStore.saveDefinition(def, expectedRevision: nil)
        let localRun = try await localStore.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: localRoomID)
        let localRecord = try await localStore.update(runID: localRun.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: revRole, creationID: localCreationID, pluginID: "antigravity", workingDirectory: root.path, now: now)
        }.provisionedRoles![revRole]!

        let localRunPaused = LockIsolated(false)
        let localListCalls = LockIsolated(0)
        let localAcpCopies = LockIsolated(0)
        let quota = RelayQuotaStatus(
            accountID: "acct-r5-local-cb",
            accountName: "R5LocalCB",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let snapWithMember = WorkspaceRoomsSnapshot(
            accountID: "acct-r5-local-cb",
            revision: 1,
            rooms: [.init(id: localRoomID, name: "Lab", members: [.init(hostID: localHostID, paneID: srcWS.paneID)])]
        )
        let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentResumeExecutableClient.self].resolve = { configured, fallback in configured ?? fallback }
            $0[RelayAccessClient.self] = RelayAccessClient(
                status: { _, _, _ in RelayAccessStatus(metered: true, quota: quota) },
                removePair: { _, _, _ in },
                validateKey: { _, _ in RelayAccessStatus(metered: true, quota: quota) }
            )
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in
                    let rev = localListCalls.withValue {
                        $0 += 1
                        return $0
                    }
                    // Call 1 = initial refresh, Call 2 = resolveLiveForkSourceInstance, Call 3 = forkVerifyBeforeLaunch.
                    // Pause the Run during Call 3 while still returning a snapshot with `srcInstance` in the Room!
                    if rev == 3 {
                        localRunPaused.setValue(true)
                        _ = try? await localStore.update(runID: localRun.id) { $0.pause(reason: "Paused mid-room-check") }
                    }
                    return WorkspaceRoomsSnapshot(
                        accountID: "acct-r5-local-cb",
                        revision: rev,
                        rooms: [.init(id: localRoomID, name: "Lab", members: [.init(hostID: localHostID, paneID: srcWS.paneID)])]
                    )
                },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: snapWithMember) }
            )
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes"), arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                    return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%1\u{1f}\u{1f}\(root.path)\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data("1.5.26\n".utf8), stderr: Data())
            }
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                localAcpCopies.withValue { $0 += 1 }
                return UUID().uuidString
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            coordinator.settings.externalServerURL = "https://relay.ctrlx.io"
            await coordinator.refreshWorkspaceRoomSource()

            let registry = PluginRegistry()
            registry.installCoreForTesting("antigravity", core: agyCore)
            coordinator.pluginRegistry = registry
            coordinator.agentWorkflowStore = localStore
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: localHostID) { _ in [srcObs] }
            coordinator.agentWorkflowService = AgentWorkflowService(store: localStore, scan: { _ in [srcObs] }, schedule: { _ in }, now: { now })

            let srcPaneState = PaneState(
                paneId: "%1",
                sessionName: "Lab",
                tmuxWindowId: "@1",
                currentPath: root.path,
                agentSession: .init(paneId: "%1", pluginID: "antigravity", state: .idle, processRuntimeID: "rt-994"),
                claudeSessionID: srcSessionID,
                workspaceIdentity: srcWS
            )
            coordinator.windowManager.setPaneStatesForPreview([srcPaneState])
            coordinator.agentForkService = AgentForkService(
                source: { $0 == "%1" ? AgentForkSource(pane: srcPaneState) : nil },
                core: { _ in agyCore },
                refresh: { },
                inherit: { src, dir in
                    try await agyCore.commandForFork(
                        sessionID: src.sessionID,
                        projectPath: dir,
                        inheriting: .init(executable: "/fixture/agy", arguments: [], version: "1.5.26", processVersion: "1.5.26")
                    )
                },
                launch: { _, _, _, _, _, _ in "%2" },
                launchForWorkflow: { _, _, _, prep, _, _ in
                    .init(paneID: "%2", serverID: "1:500", workingDirectory: prep.workingDirectory ?? root.path)
                }
            )
            await #expect(throws: CancellationError.self) {
                _ = try await coordinator.provisionWorkflowRole(
                    run: localRun,
                    roleID: revRole,
                    spec: forkSpec,
                    record: localRecord,
                    verifyForkSourceRoomMembership: true,
                    verifyBeforeLaunch: {
                        let latest = try await localStore.snapshot().runs.first { $0.id == localRun.id }
                        guard latest?.status == .running else { throw CancellationError() }
                    },
                    onPaneCreated: { _, _, _ in }
                )
            }
            #expect(localRunPaused.value)
            #expect(localAcpCopies.value == 0)
        }
    }

    @Test
    @MainActor
    func onPaneCreatedFailurePreservesCreatedForkSessionAndWALBlocksDuplicateAcrossHostRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r7-pane-wal-restart-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let localDir = root.appendingPathComponent("local-store", isDirectory: true)
        let remoteDir = root.appendingPathComponent("remote-store", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)

        let hostID = UUID(), devRole = UUID(), revRole = UUID()
        let srcWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let srcSessionID = UUID().uuidString
        let childSessionID1 = UUID().uuidString
        let childSessionID2 = UUID().uuidString
        let srcObs = AgentWorkflowObservation(
            pluginID: "antigravity",
            processID: 995,
            processRuntimeID: "rt-995",
            workspacePane: srcWS,
            paneID: "%1",
            conversationID: srcSessionID,
            displayName: "Agy Dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())
        let acpCopies = LockIsolated(0)
        let nextChildID = LockIsolated(childSessionID1)
        let sabotageStorageInVerify = LockIsolated<(@Sendable () throws -> Void)?>(nil)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in nil }
            $0[AgentResumeExecutableClient.self].resolve = { configured, fallback in configured ?? fallback }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes"), arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                    return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%1\u{1f}\u{1f}\(root.path)\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data("1.5.26\n".utf8), stderr: Data())
            }
            $0[AntigravitySessionClient.self].verify = { _, id in
                if id == nextChildID.value, let sabotage = sabotageStorageInVerify.value {
                    try sabotage()
                }
            }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                acpCopies.withValue { $0 += 1 }
                return nextChildID.value
            }
        } operation: {
            @MainActor
            func makeCoordinator(store: AgentWorkflowStore) -> AppCoordinator {
                let coord = AppCoordinator()
                coord.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
                let registry = PluginRegistry()
                registry.installCoreForTesting("antigravity", core: agyCore)
                coord.pluginRegistry = registry
                coord.agentWorkflowStore = store
                coord.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in [srcObs] }
                coord.agentWorkflowService = AgentWorkflowService(store: store, scan: { _ in [srcObs] }, schedule: { _ in }, now: { now })
                let srcPaneState = PaneState(
                    paneId: "%1",
                    sessionName: "Work",
                    tmuxWindowId: "@1",
                    currentPath: root.path,
                    agentSession: .init(paneId: "%1", pluginID: "antigravity", state: .idle, processRuntimeID: "rt-995"),
                    claudeSessionID: srcSessionID,
                    workspaceIdentity: srcWS
                )
                coord.windowManager.setPaneStatesForPreview([srcPaneState])
                coord.agentForkService = AgentForkService(
                    source: { $0 == "%1" ? AgentForkSource(pane: srcPaneState) : nil },
                    core: { _ in agyCore },
                    refresh: { },
                    inherit: { src, dir in
                        try await agyCore.commandForFork(
                            sessionID: src.sessionID,
                            projectPath: dir,
                            inheriting: .init(executable: "/fixture/agy", arguments: [], version: "1.5.26", processVersion: "1.5.26")
                        )
                    },
                    launch: { _, _, _, _, _, _ in "%2" },
                    launchForWorkflow: { _, _, _, prep, _, _ in
                        .init(paneID: "%2", serverID: "1:500", workingDirectory: prep.workingDirectory ?? root.path)
                    }
                )
                return coord
            }

            // 1. R7 #3: `onPaneCreated` fails with `fileWriteNoPermission` after `forkForWorkflow` returns
            //    `createdSession` -> MUST wrap in `WorkflowForkCreatedSessionError` preserving `childSessionID1`!
            let paneFailStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger-pane-fail.json"), hostID: hostID)
            let dev = try await paneFailStore.reconcile([srcObs])[0]
            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
            var def = AgentWorkflowDefinition(
                name: "R7 Pane Fail & WAL",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
            )
            def.usesRoles = true
            def.bind(dev.target, to: devRole)
            let forkSpec = AgentWorkflowAgentLaunchSpec(
                pluginID: "antigravity",
                destination: .newRoom,
                workingDirectory: root.path,
                mode: .fork,
                forkSource: .role(devRole)
            )
            def.setLaunchSpec(forkSpec, for: revRole)
            let saved1 = try await paneFailStore.saveDefinition(def, expectedRevision: nil)
            let run1 = try await paneFailStore.start(definitionID: saved1.id, expectedRevision: saved1.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            let creation1 = UUID()
            let started1 = try await paneFailStore.update(runID: run1.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: revRole, creationID: creation1, pluginID: "antigravity", workingDirectory: root.path, now: now)
            }
            let coord1 = makeCoordinator(store: paneFailStore)
            do {
                _ = try await coord1.provisionWorkflowRole(
                    run: started1,
                    roleID: revRole,
                    spec: forkSpec,
                    record: try #require(started1.provisionedRoles?[revRole]),
                    verifyForkSourceRoomMembership: false,
                    onPaneCreated: { _, _, _ in
                        throw CocoaError(.fileWriteNoPermission)
                    }
                )
                Issue.record("Expected WorkflowForkCreatedSessionError when onPaneCreated throws")
            } catch let created as AgentForkService.WorkflowForkCreatedSessionError {
                #expect(created.createdSession.sessionID == childSessionID1)
                _ = try await paneFailStore.pauseWithForkGuard(
                    runID: run1.id,
                    roleID: revRole,
                    expectedCreationID: creation1,
                    expectedControlRevision: started1.controlRevision ?? 0,
                    guard: .recoverySession(created.createdSession),
                    pauseReason: created.localizedDescription
                )
            }
            #expect(acpCopies.value == 1)
            let paused1 = try #require(try await paneFailStore.snapshot().runs.first { $0.id == run1.id })
            #expect(paused1.provisionedRoles?[revRole]?.forkRecoverySession?.sessionID == childSessionID1)
            // After window exits (`list-panes` only has `%1`) and Continue runs -> refuses duplicate Fork!
            let resumed1 = try await paneFailStore.resume(runID: run1.id, expectedRevision: paused1.revision, roundLimit: nil, now: now)
            await #expect(throws: AgentForkService.WorkflowForkCreatedSessionError.self) {
                _ = try await coord1.provisionWorkflowRole(
                    run: resumed1,
                    roleID: revRole,
                    spec: forkSpec,
                    record: try #require(resumed1.provisionedRoles?[revRole]),
                    verifyForkSourceRoomMembership: false,
                    onPaneCreated: { _, _, _ in }
                )
            }
            #expect(acpCopies.value == 1)

            // 2. R7 #4 (Local Host Restart): WAL `forkCopyBlockedReason` is persisted BEFORE `acp.fork` runs!
            //    When storage breaks right after `acp.fork` (so `pauseWithForkGuard` fails and Runner halts),
            //    restoring disk and restarting with a brand-new `AgentWorkflowStore` + `AgentWorkflowRunner`
            //    + `Continue` MUST still block duplicate Fork (`acpCopies` stays 2, never 3)!
            nextChildID.setValue(childSessionID2)
            let localLedger = localDir.appendingPathComponent("ledger.json")
            let localStoreBeforeRestart = AgentWorkflowStore(fileURL: localLedger, hostID: hostID)
            _ = try await localStoreBeforeRestart.reconcile([srcObs])
            let savedLocal = try await localStoreBeforeRestart.saveDefinition(def, expectedRevision: nil)
            let localRun = try await localStoreBeforeRestart.start(definitionID: savedLocal.id, expectedRevision: savedLocal.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            _ = try await localStoreBeforeRestart.update(runID: localRun.id) { execution in
                let call1 = try execution.prepareInvocation(nodeID: n1.id, now: now)
                try execution.beginWriting(invocationID: call1.id, instance: dev, now: now)
                try execution.didWrite(invocationID: call1.id)
                try execution.accept(invocationID: call1.id, instance: dev, nativeTurnID: "turn-1")
                try execution.succeed(.init(invocationID: call1.id, nativeTurnID: "turn-1", text: "Done", completedAt: now), instance: dev, now: now)
            }
            let coordBeforeRestart = makeCoordinator(store: localStoreBeforeRestart)
            let localBackupWithWAL = LockIsolated<Data?>(nil)
            let localHalted = LockIsolated<String?>(nil)
            sabotageStorageInVerify.setValue {
                // Capture ledger AFTER pre-copy WAL persisted, then sabotage directory so post-copy persist fails!
                let bytes = try Data(contentsOf: localLedger)
                localBackupWithWAL.setValue(bytes)
                try FileManager.default.removeItem(at: localDir)
                try Data("not a directory".utf8).write(to: localDir)
                throw AgentResumeConfigurationError("Post-copy child verify failed")
            }
            let runnerBeforeRestart = AgentWorkflowRunner(
                store: localStoreBeforeRestart,
                transport: AgentWorkflowTransport(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
                provisionRole: { run, roleID, spec, record, verifyBeforeLaunch, onPaneCreated in
                    try await coordBeforeRestart.provisionWorkflowRole(
                        run: run,
                        roleID: roleID,
                        spec: spec,
                        record: record,
                        verifyForkSourceRoomMembership: false,
                        verifyBeforeLaunch: verifyBeforeLaunch,
                        onPaneCreated: onPaneCreated
                    )
                },
                now: { now },
                onFailure: { localHalted.setValue($0) }
            )
            await runnerBeforeRestart.schedule(runID: localRun.id)
            for _ in 0..<100 where localHalted.value == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(acpCopies.value == 2)
            #expect(localHalted.value != nil)

            // Restore disk & simulate full Host restart with brand-new Store + Runner + Coordinator!
            sabotageStorageInVerify.setValue(nil)
            try FileManager.default.removeItem(at: localDir)
            try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
            let walBytes = try #require(localBackupWithWAL.value)
            try walBytes.write(to: localLedger)

            let restartedStore = AgentWorkflowStore(fileURL: localLedger, hostID: hostID)
            let reloadedRun = try #require(try await restartedStore.snapshot().runs.first { $0.id == localRun.id })
            #expect(reloadedRun.status == .paused)
            #expect(reloadedRun.provisionedRoles?[revRole]?.forkCopyBlockedReason != nil)
            let resumedAfterRestart = try await restartedStore.resume(runID: localRun.id, expectedRevision: reloadedRun.revision, roundLimit: nil, now: now)
            let coordAfterRestart = makeCoordinator(store: restartedStore)
            let runnerAfterRestart = AgentWorkflowRunner(
                store: restartedStore,
                transport: AgentWorkflowTransport(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
                provisionRole: { run, roleID, spec, record, verifyBeforeLaunch, onPaneCreated in
                    try await coordAfterRestart.provisionWorkflowRole(
                        run: run,
                        roleID: roleID,
                        spec: spec,
                        record: record,
                        verifyForkSourceRoomMembership: false,
                        verifyBeforeLaunch: verifyBeforeLaunch,
                        onPaneCreated: onPaneCreated
                    )
                },
                now: { now },
                onFailure: { Issue.record("Unexpected storage failure after restart: \($0)") }
            )
            await runnerAfterRestart.schedule(runID: resumedAfterRestart.id)
            for _ in 0..<100 {
                if let latest = try await restartedStore.snapshot().runs.first(where: { $0.id == localRun.id }), latest.status == .paused {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let pausedAfterRestart = try #require(try await restartedStore.snapshot().runs.first { $0.id == localRun.id })
            #expect(pausedAfterRestart.status == .paused)
            #expect(pausedAfterRestart.provisionedRoles?[revRole]?.forkCopyBlockedReason != nil)
            // MUST NOT fork a second time across Host restart!
            #expect(acpCopies.value == 2)

            // 3. R7 #4 (Remote Participant Host Restart): WAL persisted via `activeForkCopyWAL` before
            //    `acp.fork` survives Participant storage failure + Participant Host restart!
            let remoteLedger = remoteDir.appendingPathComponent("delegated.json")
            let remoteStoreBefore = AgentWorkflowDelegatedStore(fileURL: remoteLedger, hostID: hostID, now: { now })
            let caller = DelegatedWorkflowCaller(pairID: "coord-r7-wal-restart", publicKey: "pk", keyID: "kid")
            let remoteRoomID = UUID(), remoteRunID = UUID(), remoteCreationID = UUID()
            let remoteBackupWithWAL = LockIsolated<Data?>(nil)
            sabotageStorageInVerify.setValue {
                let bytes = try Data(contentsOf: remoteLedger)
                remoteBackupWithWAL.setValue(bytes)
                try FileManager.default.removeItem(at: remoteDir)
                try Data("not a directory".utf8).write(to: remoteDir)
                throw AgentResumeConfigurationError("Remote post-copy verify failed")
            }
            let coordRemoteBefore = makeCoordinator(store: restartedStore)
            let remoteRuntimeBefore = AgentWorkflowDelegatedRuntime(
                delegatedStore: remoteStoreBefore,
                gate: AgentWorkflowInputGate(now: { now }),
                temporaryDirectory: root.appendingPathComponent("remote-wal-tmp-1"),
                isAuthorized: { _, _ in true },
                roomMembers: { _ in [dev.agentID] },
                bindProvisionedMember: { _, _ in },
                localOccupiedAgents: { [] },
                refreshCatalog: { [dev] },
                inspectInput: { $0 },
                submit: { _, _, _, _, _ in },
                provisionRole: { req, trustAuth, verifyBeforeLaunch, onPaneCreated in
                    try await coordRemoteBefore.provisionDelegatedWorkflowRole(
                        req,
                        localHostID: hostID,
                        folderTrustAuthorization: trustAuth,
                        verifyBeforeLaunch: verifyBeforeLaunch,
                        onPaneCreated: onPaneCreated
                    )
                },
                now: { now }
            )
            let remoteReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "antigravity", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .agent(dev.target)),
                record: .init(roleID: revRole, creationID: remoteCreationID, pluginID: "antigravity", workingDirectory: root.path, startedAt: now),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                pinnedForkSource: AgentWorkflowPinnedForkSource(dev)
            )
            await #expect(throws: (any Error).self) {
                _ = try await remoteRuntimeBefore.handle(.provisionRole(remoteReq), caller: caller)
            }
            #expect(acpCopies.value == 3)

            // Restore Participant disk & simulate full Participant Host restart (brand-new store & runtime)!
            sabotageStorageInVerify.setValue(nil)
            try FileManager.default.removeItem(at: remoteDir)
            try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
            let remoteWALBytes = try #require(remoteBackupWithWAL.value)
            try remoteWALBytes.write(to: remoteLedger)

            let remoteStoreRestarted = AgentWorkflowDelegatedStore(fileURL: remoteLedger, hostID: hostID, now: { now })
            let remoteRuntimeRestarted = AgentWorkflowDelegatedRuntime(
                delegatedStore: remoteStoreRestarted,
                gate: AgentWorkflowInputGate(now: { now }),
                temporaryDirectory: root.appendingPathComponent("remote-wal-tmp-2"),
                isAuthorized: { _, _ in true },
                roomMembers: { _ in [dev.agentID] },
                bindProvisionedMember: { _, _ in },
                localOccupiedAgents: { [] },
                refreshCatalog: { [dev] },
                inspectInput: { $0 },
                submit: { _, _, _, _, _ in },
                provisionRole: { _, _, _, _ in
                    Issue.record("Restarted Participant MUST NOT invoke provisionRole again when WAL block exists")
                    throw AgentWorkflowError("Must not re-fork")
                },
                now: { now }
            )
            let restartedRemoteResp = try await remoteRuntimeRestarted.handle(.provisionRole(remoteReq), caller: caller)
            #expect(restartedRemoteResp.forkCopyBlockedReason != nil)
            #expect(acpCopies.value == 3)

            // 4. R7 · P2 (31-day boundary): Advancing Participant clock by 31 days and renewing
            //    authorization MUST retain unsettled WAL / Fork recovery / pending auto-recycle
            //    records across restart, while still pruning settled released records after 30 days!
            let after31Days = now.addingTimeInterval(31 * 86_400)
            let renewedRemoteReq = RemoteWorkflowProvisionRequest(
                roomID: remoteReq.roomID,
                runID: remoteReq.runID,
                roleID: remoteReq.roleID,
                roleName: remoteReq.roleName,
                spec: remoteReq.spec,
                record: remoteReq.record,
                authorizationExpiresAt: after31Days.addingTimeInterval(3_600),
                pinnedForkSource: remoteReq.pinnedForkSource
            )
            let remoteStoreAfter31d = AgentWorkflowDelegatedStore(fileURL: remoteLedger, hostID: hostID, now: { after31Days })
            let remoteRuntimeAfter31d = AgentWorkflowDelegatedRuntime(
                delegatedStore: remoteStoreAfter31d,
                gate: AgentWorkflowInputGate(now: { after31Days }),
                temporaryDirectory: root.appendingPathComponent("remote-wal-tmp-31d"),
                isAuthorized: { _, _ in true },
                roomMembers: { _ in [dev.agentID] },
                bindProvisionedMember: { _, _ in },
                localOccupiedAgents: { [] },
                refreshCatalog: { [dev] },
                inspectInput: { $0 },
                submit: { _, _, _, _, _ in },
                provisionRole: { _, _, _, _ in
                    Issue.record("Participant MUST NOT re-fork after 31 days when unsettled WAL exists")
                    throw AgentWorkflowError("Must not re-fork after 31 days")
                },
                now: { after31Days }
            )
            let respAfter31d = try await remoteRuntimeAfter31d.handle(.provisionRole(renewedRemoteReq), caller: caller)
            #expect(respAfter31d.forkCopyBlockedReason != nil)
            #expect(acpCopies.value == 3)

            // Verify pending remote auto-recycle & unsettled recovery survive > 30 days, while
            // settled released records + empty rolled-back shells prune cleanly after > 30 days.
            let retentionLedger = root.appendingPathComponent("delegated-31d-retention.json")
            let retentionStoreBefore = AgentWorkflowDelegatedStore(fileURL: retentionLedger, hostID: hostID, now: { now })
            let unsettledRecoveryRunID = UUID(), unsettledRecoveryCreationID = UUID()
            let pendingRecycleRunID = UUID(), pendingRecycleCreationID = UUID()
            let settledRecycleRunID = UUID(), settledRecycleCreationID = UUID()
            let rolledBackRunID = UUID(), rolledBackCreationID = UUID()
            try await retentionStoreBefore.recordProvisionedPaneForkRecovery(
                coordinatorPairID: caller.pairID,
                roomID: remoteRoomID,
                runID: unsettledRecoveryRunID,
                roleID: revRole,
                creationID: unsettledRecoveryCreationID,
                pluginID: "antigravity",
                autoRecycle: false,
                session: .init(sessionID: childSessionID1, targetAccountLabel: "Default", recoveryCommand: "agy --conversation \(childSessionID1)"),
                message: "Preserved recovery"
            )
            try await retentionStoreBefore.recordProvisionedPane(
                coordinatorPairID: caller.pairID,
                roomID: remoteRoomID,
                runID: pendingRecycleRunID,
                roleID: revRole,
                creationID: pendingRecycleCreationID,
                paneID: "%41",
                serverID: "1:500",
                pluginID: "antigravity",
                mode: .fork,
                autoRecycle: true
            )
            try await retentionStoreBefore.releaseReservation(runID: pendingRecycleRunID, coordinatorPairID: caller.pairID)
            try await retentionStoreBefore.recordProvisionedPane(
                coordinatorPairID: caller.pairID,
                roomID: remoteRoomID,
                runID: settledRecycleRunID,
                roleID: revRole,
                creationID: settledRecycleCreationID,
                paneID: "%42",
                serverID: "1:500",
                pluginID: "antigravity",
                mode: .fresh,
                autoRecycle: true
            )
            try await retentionStoreBefore.recordProvisionedPaneRecycleOutcome(
                creationID: settledRecycleCreationID,
                coordinatorPairID: caller.pairID,
                runID: settledRecycleRunID,
                outcome: .recycled(detail: "Closed safely.")
            )
            try await retentionStoreBefore.releaseReservation(runID: settledRecycleRunID, coordinatorPairID: caller.pairID)
            try await retentionStoreBefore.recordProvisionedPaneForkCopyBlocked(
                coordinatorPairID: caller.pairID,
                roomID: remoteRoomID,
                runID: rolledBackRunID,
                roleID: revRole,
                creationID: rolledBackCreationID,
                pluginID: "antigravity",
                autoRecycle: true,
                reason: "Temporary pre-dispatch WAL"
            )
            try await retentionStoreBefore.clearProvisionedPaneForkCopyBlocked(
                creationID: rolledBackCreationID,
                coordinatorPairID: caller.pairID,
                runID: rolledBackRunID
            )

            // Restart Participant 31 days later:
            let retentionStoreAfter31d = AgentWorkflowDelegatedStore(fileURL: retentionLedger, hostID: hostID, now: { after31Days })
            let snap31d = try await retentionStoreAfter31d.snapshot()
            #expect(snap31d.provisionedPanes?[unsettledRecoveryCreationID]?.forkRecoverySession?.sessionID == childSessionID1)
            #expect(snap31d.provisionedPanes?[pendingRecycleCreationID]?.autoRecycle == true)
            #expect(snap31d.provisionedPanes?[pendingRecycleCreationID]?.recycleOutcome == nil)
            // Tombstone for pending-recycle released run stays intact while its pane awaits recycle!
            #expect(snap31d.revokedOrReleasedRunKeys?["\(caller.pairID)::\(pendingRecycleRunID.uuidString)"] != nil)
            // Settled released record and empty rolled-back shell prune cleanly after 30 days!
            #expect(snap31d.provisionedPanes?[settledRecycleCreationID] == nil)
            #expect(snap31d.revokedOrReleasedRunKeys?["\(caller.pairID)::\(settledRecycleRunID.uuidString)"] == nil)
            #expect(snap31d.provisionedPanes?[rolledBackCreationID] == nil)

            // Safe recycle of the 31-day-old pending auto-recycle pane still executes cleanly!
            let recycledAfter31d = LockIsolated(0)
            let recycleRuntime31d = AgentWorkflowDelegatedRuntime(
                delegatedStore: retentionStoreAfter31d,
                gate: AgentWorkflowInputGate(now: { after31Days }),
                temporaryDirectory: root.appendingPathComponent("remote-recycle-31d"),
                isAuthorized: { _, _ in true },
                roomMembers: { _ in [dev.agentID] },
                bindProvisionedMember: { _, _ in },
                localOccupiedAgents: { [] },
                refreshCatalog: { [dev] },
                inspectInput: { $0 },
                submit: { _, _, _, _, _ in },
                recyclePane: { _, _ in
                    recycledAfter31d.withValue { $0 += 1 }
                    return .recycled(detail: "Recycled cleanly after 31 days.")
                },
                now: { after31Days }
            )
            let recycleResp = try await recycleRuntime31d.handle(
                .recycleProvisionedRole(.init(
                    roomID: remoteRoomID,
                    runID: pendingRecycleRunID,
                    roleID: revRole,
                    creationID: pendingRecycleCreationID
                )),
                caller: caller
            )
            if case .recycled = recycleResp.recycleOutcome {} else {
                Issue.record("Expected .recycled after 31 days, got \(String(describing: recycleResp.recycleOutcome))")
            }
            #expect(recycledAfter31d.value == 1)

            // Once settled, advancing another 31 days prunes both the recycled pane and its tombstone!
            let after62Days = after31Days.addingTimeInterval(31 * 86_400)
            let retentionStoreAfter62d = AgentWorkflowDelegatedStore(fileURL: retentionLedger, hostID: hostID, now: { after62Days })
            let snap62d = try await retentionStoreAfter62d.snapshot()
            #expect(snap62d.provisionedPanes?[pendingRecycleCreationID] == nil)
            #expect(snap62d.revokedOrReleasedRunKeys?["\(caller.pairID)::\(pendingRecycleRunID.uuidString)"] == nil)
            #expect(snap62d.provisionedPanes?[unsettledRecoveryCreationID] != nil)
        }
    }

    @Test
    @MainActor
    func walWriteRejectsRevokedAuthorizationAndRechecksSynchronouslyBeforeForkCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r5-wal-auth-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let hostID = UUID(), devRole = UUID(), revRole = UUID()
        let srcWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let srcSessionID = UUID().uuidString
        let srcObs = AgentWorkflowObservation(
            pluginID: "antigravity",
            processID: 996,
            processRuntimeID: "rt-996",
            workspacePane: srcWS,
            paneID: "%1",
            conversationID: srcSessionID,
            displayName: "Agy Dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())
        let acpCopies = LockIsolated(0)

        let localStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("local-wal-auth.json"), hostID: hostID)
        let dev = try await localStore.reconcile([srcObs])[0]
        let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
        let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
        var def = AgentWorkflowDefinition(
            name: "R5 WAL Auth",
            hostID: hostID,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
        )
        def.usesRoles = true
        def.bind(dev.target, to: devRole)
        let forkSpec = AgentWorkflowAgentLaunchSpec(
            pluginID: "antigravity",
            destination: .newRoom,
            workingDirectory: root.path,
            mode: .fork,
            forkSource: .role(devRole)
        )
        def.setLaunchSpec(forkSpec, for: revRole)
        let saved = try await localStore.saveDefinition(def, expectedRevision: nil)
        let run = try await localStore.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let creationID = UUID()
        let started = try await localStore.update(runID: run.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: revRole, creationID: creationID, pluginID: "antigravity", workingDirectory: root.path, now: now)
        }
        let expectedRev = started.controlRevision ?? 0

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in nil }
            $0[AgentResumeExecutableClient.self].resolve = { configured, fallback in configured ?? fallback }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes"), arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                    return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%1\u{1f}\u{1f}\(root.path)\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data("1.5.26\n".utf8), stderr: Data())
            }
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                acpCopies.withValue { $0 += 1 }
                return UUID().uuidString
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            registry.installCoreForTesting("antigravity", core: agyCore)
            coordinator.pluginRegistry = registry
            coordinator.agentWorkflowStore = localStore
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in [srcObs] }
            coordinator.agentWorkflowService = AgentWorkflowService(store: localStore, scan: { _ in [srcObs] }, schedule: { _ in }, now: { now })
            let srcPaneState = PaneState(
                paneId: "%1",
                sessionName: "Work",
                tmuxWindowId: "@1",
                currentPath: root.path,
                agentSession: .init(paneId: "%1", pluginID: "antigravity", state: .idle, processRuntimeID: "rt-996"),
                claudeSessionID: srcSessionID,
                workspaceIdentity: srcWS
            )
            coordinator.windowManager.setPaneStatesForPreview([srcPaneState])
            coordinator.agentForkService = AgentForkService(
                source: { $0 == "%1" ? AgentForkSource(pane: srcPaneState) : nil },
                core: { _ in agyCore },
                refresh: { },
                inherit: { src, dir in
                    try await agyCore.commandForFork(
                        sessionID: src.sessionID,
                        projectPath: dir,
                        inheriting: .init(executable: "/fixture/agy", arguments: [], version: "1.5.26", processVersion: "1.5.26")
                    )
                },
                launch: { _, _, _, _, _, _ in "%2" },
                launchForWorkflow: { _, _, _, prep, _, _ in
                    .init(paneID: "%2", serverID: "1:500", workingDirectory: prep.workingDirectory ?? root.path)
                }
            )

            // 1. Local: Pausing the Run DURING `onForkCopyStarting` aborts BEFORE `acp.fork` (0 copies)
            //    and rolls back any WAL guard written before the pause!
            let pausedDuringWAL = LockIsolated(false)
            await #expect(throws: (any Error).self) {
                _ = try await coordinator.provisionWorkflowRole(
                    run: started,
                    roleID: revRole,
                    spec: forkSpec,
                    record: try #require(started.provisionedRoles?[revRole]),
                    verifyForkSourceRoomMembership: false,
                    verifyBeforeLaunch: {
                        let latest = try await localStore.snapshot().runs.first { $0.id == run.id }
                        guard latest?.status == .running else { throw CancellationError() }
                    },
                    onPaneCreated: { _, _, _ in },
                    onForkCopyStarting: { reason in
                        try await localStore.recordForkCopyStartingIfActive(
                            runID: run.id,
                            roleID: revRole,
                            expectedCreationID: creationID,
                            expectedControlRevision: expectedRev,
                            now: now,
                            reason: reason
                        )
                        // Pause the Run right inside `onForkCopyStarting` after WAL commits!
                        _ = try await localStore.update(runID: run.id) { $0.pause(reason: "Paused during WAL write") }
                        pausedDuringWAL.setValue(true)
                    }
                )
            }
            #expect(pausedDuringWAL.value)
            #expect(acpCopies.value == 0)
            let pausedSnapshot = try #require(try await localStore.snapshot().runs.first { $0.id == run.id })
            #expect(pausedSnapshot.status == .paused)
            #expect(pausedSnapshot.provisionedRoles?[revRole]?.forkCopyBlockedReason == nil)

            // 2. Local atomic WAL store method rejects `.paused`, stale `controlRevision`, expired auth, and ended runs!
            await #expect(throws: AgentWorkflowError.self) {
                try await localStore.recordForkCopyStartingIfActive(
                    runID: run.id,
                    roleID: revRole,
                    expectedCreationID: creationID,
                    expectedControlRevision: expectedRev,
                    now: now,
                    reason: "must reject paused"
                )
            }
            let resumed = try await localStore.resume(runID: run.id, expectedRevision: pausedSnapshot.revision, roundLimit: nil, now: now)
            await #expect(throws: AgentWorkflowError.self) {
                try await localStore.recordForkCopyStartingIfActive(
                    runID: run.id,
                    roleID: revRole,
                    expectedCreationID: creationID,
                    expectedControlRevision: expectedRev, // stale controlRevision!
                    now: now,
                    reason: "must reject stale controlRevision"
                )
            }
            await #expect(throws: AgentWorkflowError.self) {
                try await localStore.recordForkCopyStartingIfActive(
                    runID: run.id,
                    roleID: revRole,
                    expectedCreationID: creationID,
                    expectedControlRevision: resumed.controlRevision ?? 0,
                    now: now.addingTimeInterval(7_200), // expired!
                    reason: "must reject expired"
                )
            }
            _ = try await localStore.update(runID: run.id) { $0.end() }
            await #expect(throws: AgentWorkflowError.self) {
                try await localStore.recordForkCopyStartingIfActive(
                    runID: run.id,
                    roleID: revRole,
                    expectedCreationID: creationID,
                    expectedControlRevision: resumed.controlRevision ?? 0,
                    now: now,
                    reason: "must reject terminal"
                )
            }
            let endedSnapshot = try #require(try await localStore.snapshot().runs.first { $0.id == run.id })
            #expect(endedSnapshot.provisionedRoles?[revRole]?.forkCopyBlockedReason == nil)

            // 3. Remote Participant: Releasing the reservation right before WAL commit OR right
            //    after WAL commit (inside `onForkCopyStarting`) rejects with 0 `acp.fork` copies
            //    and leaves 0 stale `forkCopyBlockedReason` on disk!
            let remoteStore = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("remote-wal-auth.json"), hostID: hostID, now: { now })
            let caller = DelegatedWorkflowCaller(pairID: "coord-r5-wal", publicKey: "pk", keyID: "kid")
            let remoteRoomID = UUID()
            for releaseAfterWAL in [false, true] {
                let remoteRunID = UUID()
                let remoteCreationID = UUID()
                let releasedDuringWAL = LockIsolated(false)
                let remoteRuntime = AgentWorkflowDelegatedRuntime(
                    delegatedStore: remoteStore,
                    gate: AgentWorkflowInputGate(now: { now }),
                    temporaryDirectory: root.appendingPathComponent("remote-r5-wal-\(releaseAfterWAL ? "after" : "before")"),
                    isAuthorized: { _, _ in true },
                    roomMembers: { _ in [dev.agentID] },
                    bindProvisionedMember: { _, _ in },
                    localOccupiedAgents: { [] },
                    refreshCatalog: { [dev] },
                    inspectInput: { $0 },
                    submit: { _, _, _, _, _ in },
                    provisionRole: { req, trustAuth, verifyBeforeLaunch, onPaneCreated in
                        let activeWAL = AgentWorkflowDelegatedRuntime.activeForkCopyWAL
                        return try await coordinator.provisionDelegatedWorkflowRole(
                            req,
                            localHostID: hostID,
                            folderTrustAuthorization: trustAuth,
                            verifyBeforeLaunch: verifyBeforeLaunch,
                            onPaneCreated: onPaneCreated,
                            onForkCopyStarting: { reason in
                                if !releaseAfterWAL {
                                    try await remoteStore.releaseReservation(runID: remoteRunID, coordinatorPairID: caller.pairID)
                                    releasedDuringWAL.setValue(true)
                                    try await activeWAL?.onStarting(reason)
                                } else {
                                    try await activeWAL?.onStarting(reason)
                                    try await remoteStore.releaseReservation(runID: remoteRunID, coordinatorPairID: caller.pairID)
                                    releasedDuringWAL.setValue(true)
                                }
                            }
                        )
                    },
                    now: { now }
                )
                let remoteReq = RemoteWorkflowProvisionRequest(
                    roomID: remoteRoomID,
                    runID: remoteRunID,
                    roleID: revRole,
                    roleName: "Rev",
                    spec: .init(pluginID: "antigravity", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .agent(dev.target)),
                    record: .init(roleID: revRole, creationID: remoteCreationID, pluginID: "antigravity", workingDirectory: root.path, startedAt: now),
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    pinnedForkSource: AgentWorkflowPinnedForkSource(dev)
                )
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await remoteRuntime.handle(.provisionRole(remoteReq), caller: caller)
                }
                #expect(releasedDuringWAL.value)
                #expect(acpCopies.value == 0)
                let remotePaneAfter = try await remoteStore.provisionedPane(creationID: remoteCreationID, coordinatorPairID: caller.pairID, runID: remoteRunID)
                #expect(remotePaneAfter?.forkCopyBlockedReason == nil)
            }

            // 3b. Direct Participant atomic WAL guard also rejects revoked/released permits cleanly!
            let run2 = UUID()
            let permit2 = try await remoteStore.authorizeProvisioning(
                runID: run2,
                coordinatorPairID: caller.pairID,
                roomID: remoteRoomID,
                expiresAt: now.addingTimeInterval(3_600),
                isStillAuthorized: true
            )
            try await remoteStore.releaseReservation(runID: run2, coordinatorPairID: caller.pairID)
            await #expect(throws: AgentWorkflowError.self) {
                try await remoteStore.recordProvisionedPaneForkCopyStartingIfActive(
                    coordinatorPairID: caller.pairID,
                    roomID: remoteRoomID,
                    runID: run2,
                    roleID: revRole,
                    creationID: UUID(),
                    pluginID: "antigravity",
                    reason: "must reject released permit",
                    permit: permit2,
                    isStillAuthorized: true
                )
            }
        }
    }

    @Test
    @MainActor
    func survivingForkPaneWithOnlyWALGuardRefusesSwitchedConversationAcrossRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r7-surviving-pane-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let hostID = UUID(), devRole = UUID(), revRole = UUID()
        let srcWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let survivingWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let srcSessionID = UUID().uuidString
        let switchedSessionID = UUID().uuidString
        let expectedChildID = UUID().uuidString
        let localCreationID = UUID()
        let remoteCreationID = UUID()
        let recoveryCreationID = UUID()

        let srcObs = AgentWorkflowObservation(
            pluginID: "antigravity",
            processID: 997,
            processRuntimeID: "rt-997",
            workspacePane: srcWS,
            paneID: "%1",
            conversationID: srcSessionID,
            displayName: "Agy Dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let activeChildConversation = LockIsolated(switchedSessionID)
        let activeCreationID = LockIsolated(localCreationID)
        let acpCopies = LockIsolated(0)
        let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())

        let makeSurvivingObs: @Sendable () -> AgentWorkflowObservation = {
            AgentWorkflowObservation(
                pluginID: "antigravity",
                processID: 998,
                processRuntimeID: "rt-998",
                workspacePane: survivingWS,
                paneID: "%2",
                conversationID: activeChildConversation.value,
                displayName: "Agy Rev",
                workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
        }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in nil }
            $0[AgentResumeExecutableClient.self].resolve = { configured, fallback in configured ?? fallback }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes"), arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                    let cid = activeCreationID.value.uuidString
                    let out = "1:500\u{1f}%1\u{1f}\u{1f}\(root.path)\n1:500\u{1f}%2\u{1f}\(cid)\u{1f}\(root.path)\n"
                    return ProcessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data("1.5.26\n".utf8), stderr: Data())
            }
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                acpCopies.withValue { $0 += 1 }
                return expectedChildID
            }
        } operation: {
            @MainActor
            func makeCoordinator(store: AgentWorkflowStore) -> AppCoordinator {
                let coord = AppCoordinator()
                coord.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
                let registry = PluginRegistry()
                registry.installCoreForTesting("antigravity", core: agyCore)
                coord.pluginRegistry = registry
                coord.agentWorkflowStore = store
                coord.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in [srcObs, makeSurvivingObs()] }
                coord.agentWorkflowService = AgentWorkflowService(store: store, scan: { _ in [srcObs, makeSurvivingObs()] }, schedule: { _ in }, now: { now })
                return coord
            }

            // 1. Local Host restart: `%2` survived with matching `creationID` but switched to
            //    `switchedSessionID` while ledger ONLY holds WAL `forkCopyBlockedReason` (no `forkRecoverySession`).
            //    Continue MUST refuse to bind `%2`, keep paused, and keep `forkCopyBlockedReason`!
            let localLedger = root.appendingPathComponent("local-surviving.json")
            let storeBefore = AgentWorkflowStore(fileURL: localLedger, hostID: hostID)
            let dev = try await storeBefore.reconcile([srcObs])[0]
            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
            var def = AgentWorkflowDefinition(
                name: "R7 Surviving Pane",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
            )
            def.usesRoles = true
            def.bind(dev.target, to: devRole)
            let forkSpec = AgentWorkflowAgentLaunchSpec(
                pluginID: "antigravity",
                destination: .newRoom,
                workingDirectory: root.path,
                mode: .fork,
                forkSource: .role(devRole)
            )
            def.setLaunchSpec(forkSpec, for: revRole)
            let saved = try await storeBefore.saveDefinition(def, expectedRevision: nil)
            let run = try await storeBefore.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            _ = try await storeBefore.update(runID: run.id) { execution in
                let call1 = try execution.prepareInvocation(nodeID: n1.id, now: now)
                try execution.beginWriting(invocationID: call1.id, instance: dev, now: now)
                try execution.didWrite(invocationID: call1.id)
                try execution.accept(invocationID: call1.id, instance: dev, nativeTurnID: "turn-1")
                try execution.succeed(.init(invocationID: call1.id, nativeTurnID: "turn-1", text: "Done", completedAt: now), instance: dev, now: now)
                _ = try execution.beginProvisioningRole(roleID: revRole, creationID: localCreationID, pluginID: "antigravity", workingDirectory: root.path, now: now)
                try execution.recordForkCopyBlocked(roleID: revRole, reason: "Rev: Native Fork copy started before confirmation.")
            }

            // Simulate Host restart: fresh Store + Runner + Coordinator.
            let storeRestarted = AgentWorkflowStore(fileURL: localLedger, hostID: hostID)
            let reloaded = try #require(try await storeRestarted.snapshot().runs.first { $0.id == run.id })
            #expect(reloaded.status == .paused)
            #expect(reloaded.provisionedRoles?[revRole]?.forkRecoverySession == nil)
            #expect(reloaded.provisionedRoles?[revRole]?.forkCopyBlockedReason != nil)

            let coordRestarted = makeCoordinator(store: storeRestarted)
            let runnerRestarted = AgentWorkflowRunner(
                store: storeRestarted,
                transport: AgentWorkflowTransport(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
                provisionRole: { run, roleID, spec, record, verifyBeforeLaunch, onPaneCreated in
                    try await coordRestarted.provisionWorkflowRole(
                        run: run,
                        roleID: roleID,
                        spec: spec,
                        record: record,
                        readyComposerSettleDelay: .zero,
                        readinessPollInterval: .milliseconds(10),
                        verifyForkSourceRoomMembership: false,
                        verifyBeforeLaunch: verifyBeforeLaunch,
                        onPaneCreated: onPaneCreated
                    )
                },
                now: { now },
                onFailure: { Issue.record("Unexpected runner failure after restart: \($0)") }
            )
            let resumed = try await storeRestarted.resume(runID: run.id, expectedRevision: reloaded.revision, roundLimit: nil, now: now)
            await runnerRestarted.schedule(runID: resumed.id)
            for _ in 0..<100 {
                if let latest = try await storeRestarted.snapshot().runs.first(where: { $0.id == run.id }), latest.status == .paused {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let afterContinue1 = try #require(try await storeRestarted.snapshot().runs.first { $0.id == run.id })
            #expect(afterContinue1.status == .paused)
            #expect(!afterContinue1.instances.contains { $0.paneID == "%2" })
            #expect(afterContinue1.provisionedRoles?[revRole]?.boundAgentID == nil)
            let blockedReason1 = try #require(afterContinue1.provisionedRoles?[revRole]?.forkCopyBlockedReason)
            #expect(blockedReason1.contains("expected child session ID was never recorded"))
            #expect(acpCopies.value == 0)

            // Second Continue stays idempotent (never nests message, never binds switched session).
            let resumed2 = try await storeRestarted.resume(runID: run.id, expectedRevision: afterContinue1.revision, roundLimit: nil, now: now)
            await runnerRestarted.schedule(runID: resumed2.id)
            for _ in 0..<100 {
                if let latest = try await storeRestarted.snapshot().runs.first(where: { $0.id == run.id }), latest.status == .paused {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let afterContinue2 = try #require(try await storeRestarted.snapshot().runs.first { $0.id == run.id })
            #expect(afterContinue2.provisionedRoles?[revRole]?.forkCopyBlockedReason == blockedReason1)
            #expect(afterContinue2.provisionedRoles?[revRole]?.boundAgentID == nil)

            // 2. Remote Participant Host restart: surviving `%2` with WAL guard and nil `forkRecoverySession`
            //    MUST refuse binding switched conversation and keep `forkCopyBlockedReason`!
            activeCreationID.setValue(remoteCreationID)
            let remoteLedger = root.appendingPathComponent("remote-surviving.json")
            let remoteStoreBefore = AgentWorkflowDelegatedStore(fileURL: remoteLedger, hostID: hostID, now: { now })
            let caller = DelegatedWorkflowCaller(pairID: "coord-r7-surviving", publicKey: "pk", keyID: "kid")
            let remoteRoomID = UUID(), remoteRunID = UUID()
            try await remoteStoreBefore.recordProvisionedPaneForkCopyBlocked(
                coordinatorPairID: caller.pairID,
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                creationID: remoteCreationID,
                pluginID: "antigravity",
                autoRecycle: false,
                reason: "Rev: Native Fork copy started on Participant."
            )
            try await remoteStoreBefore.recordProvisionedPane(
                coordinatorPairID: caller.pairID,
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                creationID: remoteCreationID,
                paneID: "%2",
                serverID: "1:500",
                pluginID: "antigravity",
                autoRecycle: false
            )
            let remoteStoreRestarted = AgentWorkflowDelegatedStore(fileURL: remoteLedger, hostID: hostID, now: { now })
            let remoteBindCalls = LockIsolated(0)
            let remoteRuntime = AgentWorkflowDelegatedRuntime(
                delegatedStore: remoteStoreRestarted,
                gate: AgentWorkflowInputGate(now: { now }),
                temporaryDirectory: root.appendingPathComponent("remote-surviving-tmp"),
                isAuthorized: { _, _ in true },
                roomMembers: { _ in [dev.agentID] },
                bindProvisionedMember: { _, _ in remoteBindCalls.withValue { $0 += 1 } },
                localOccupiedAgents: { [] },
                refreshCatalog: { [dev] },
                inspectInput: { $0 },
                submit: { _, _, _, _, _ in },
                provisionRole: { req, trustAuth, verifyBeforeLaunch, onPaneCreated in
                    try await coordRestarted.provisionDelegatedWorkflowRole(
                        req,
                        localHostID: hostID,
                        folderTrustAuthorization: trustAuth,
                        verifyBeforeLaunch: verifyBeforeLaunch,
                        onPaneCreated: onPaneCreated
                    )
                },
                now: { now }
            )
            let remoteReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "antigravity", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .agent(dev.target)),
                record: .init(roleID: revRole, creationID: remoteCreationID, pluginID: "antigravity", workingDirectory: root.path, startedAt: now),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                pinnedForkSource: AgentWorkflowPinnedForkSource(dev)
            )
            let remoteResp = try await remoteRuntime.handle(.provisionRole(remoteReq), caller: caller)
            #expect(remoteResp.provisionedInstance == nil)
            #expect(remoteResp.forkCopyBlockedReason?.contains("expected child session ID was never recorded") == true)
            #expect(remoteBindCalls.value == 0)
            #expect(acpCopies.value == 0)

            // 2b. R7 · P1: Replaying with a conflicting `forkRecoverySession` matching the switched
            //     conversation MUST be rejected by Participant's authoritative WAL record (0 binds, WAL kept)!
            let conflictingRecoveryReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "antigravity", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .agent(dev.target)),
                record: .init(
                    roleID: revRole,
                    creationID: remoteCreationID,
                    pluginID: "antigravity",
                    workingDirectory: root.path,
                    paneID: "%2",
                    serverID: "1:500",
                    startedAt: now,
                    forkRecoverySession: .init(
                        sessionID: switchedSessionID,
                        targetAccountLabel: "Default",
                        recoveryCommand: "agy --conversation \(switchedSessionID)"
                    )
                ),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                pinnedForkSource: AgentWorkflowPinnedForkSource(dev)
            )
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await remoteRuntime.handle(.provisionRole(conflictingRecoveryReq), caller: caller)
            }

            // 2c. R7 · P1: Replaying with mode flipped `.fork` -> `.fresh` or conflicting `paneID`
            //     or conflicting `pluginID` MUST also be rejected, keeping original WAL intact!
            let flippedModeReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "antigravity", destination: .newRoom, workingDirectory: root.path, mode: .fresh),
                record: .init(roleID: revRole, creationID: remoteCreationID, pluginID: "antigravity", workingDirectory: root.path, startedAt: now),
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await remoteRuntime.handle(.provisionRole(flippedModeReq), caller: caller)
            }
            let conflictingPaneReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "antigravity", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .agent(dev.target)),
                record: .init(roleID: revRole, creationID: remoteCreationID, pluginID: "antigravity", workingDirectory: root.path, paneID: "%99", serverID: "1:500", startedAt: now),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                pinnedForkSource: AgentWorkflowPinnedForkSource(dev)
            )
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await remoteRuntime.handle(.provisionRole(conflictingPaneReq), caller: caller)
            }
            let conflictingPluginReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "codex", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .agent(dev.target)),
                record: .init(roleID: revRole, creationID: remoteCreationID, pluginID: "codex", workingDirectory: root.path, startedAt: now),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                pinnedForkSource: AgentWorkflowPinnedForkSource(dev)
            )
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await remoteRuntime.handle(.provisionRole(conflictingPluginReq), caller: caller)
            }
            #expect(remoteBindCalls.value == 0)
            #expect(acpCopies.value == 0)
            let remotePaneAfterConflicts = try await remoteStoreRestarted.provisionedPane(
                creationID: remoteCreationID,
                coordinatorPairID: caller.pairID,
                runID: remoteRunID
            )
            #expect(remotePaneAfterConflicts?.forkCopyBlockedReason?.contains("expected child session ID was never recorded") == true)
            #expect(remotePaneAfterConflicts?.forkRecoverySession == nil)
            #expect(remotePaneAfterConflicts?.agentID == nil)

            // 2d. R7 · P1: When Participant has NO persisted creation record (`existing == nil`),
            //     a remote request carrying an existing pane's `paneID`/`serverID` (whether tagged
            //     with a different `creationID` like `%2` or unstamped like `%1`, Fork or Fresh)
            //     or a caller-supplied `forkRecoverySession` MUST be rejected with 0 binds, 0 copies,
            //     and 0 bogus records persisted to `delegatedStore`!
            let unknownCreationMismatch = UUID()
            let unknownMismatchForkReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "antigravity", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .agent(dev.target)),
                record: .init(roleID: revRole, creationID: unknownCreationMismatch, pluginID: "antigravity", workingDirectory: root.path, paneID: "%2", serverID: "1:500", startedAt: now),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                pinnedForkSource: AgentWorkflowPinnedForkSource(dev)
            )
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await remoteRuntime.handle(.provisionRole(unknownMismatchForkReq), caller: caller)
            }
            let unknownCreationUnstamped = UUID()
            let unknownUnstampedForkReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "antigravity", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .agent(dev.target)),
                record: .init(roleID: revRole, creationID: unknownCreationUnstamped, pluginID: "antigravity", workingDirectory: root.path, paneID: "%1", serverID: "1:500", startedAt: now),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                pinnedForkSource: AgentWorkflowPinnedForkSource(dev)
            )
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await remoteRuntime.handle(.provisionRole(unknownUnstampedForkReq), caller: caller)
            }
            let unknownCreationFresh = UUID()
            let unknownFreshPaneReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "antigravity", destination: .newRoom, workingDirectory: root.path, mode: .fresh),
                record: .init(roleID: revRole, creationID: unknownCreationFresh, pluginID: "antigravity", workingDirectory: root.path, paneID: "%2", serverID: "1:500", startedAt: now),
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await remoteRuntime.handle(.provisionRole(unknownFreshPaneReq), caller: caller)
            }
            let unknownCreationRecovery = UUID()
            let unknownRecoveryReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "antigravity", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .agent(dev.target)),
                record: .init(
                    roleID: revRole,
                    creationID: unknownCreationRecovery,
                    pluginID: "antigravity",
                    workingDirectory: root.path,
                    startedAt: now,
                    forkRecoverySession: .init(sessionID: switchedSessionID, targetAccountLabel: "Default", recoveryCommand: "agy --conversation \(switchedSessionID)")
                ),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                pinnedForkSource: AgentWorkflowPinnedForkSource(dev)
            )
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await remoteRuntime.handle(.provisionRole(unknownRecoveryReq), caller: caller)
            }
            #expect(remoteBindCalls.value == 0)
            #expect(acpCopies.value == 0)
            for unknownID in [unknownCreationMismatch, unknownCreationUnstamped, unknownCreationFresh, unknownCreationRecovery] {
                let bogusRecord = try await remoteStoreRestarted.provisionedPane(
                    creationID: unknownID,
                    coordinatorPairID: caller.pairID,
                    runID: remoteRunID
                )
                #expect(bogusRecord == nil)
            }

            // Defense-in-depth: even calling `provisionDelegatedWorkflowRole` directly with an
            // unstamped surviving `%1` (`paneID: "%1", serverID: "1:500"`) MUST NOT adopt `%1`
            // via `savedPaneID` fallback because delegated lookup requires `@ctrlx-creation-id`.
            let directDelegatedReq = RemoteWorkflowProvisionRequest(
                roomID: remoteRoomID,
                runID: remoteRunID,
                roleID: revRole,
                roleName: "Rev",
                spec: .init(pluginID: "antigravity", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .agent(dev.target)),
                record: .init(
                    roleID: revRole,
                    creationID: UUID(),
                    pluginID: "antigravity",
                    workingDirectory: root.path,
                    paneID: "%1",
                    serverID: "1:500",
                    startedAt: now,
                    forkCopyBlockedReason: "Must hit targetPaneID == nil without adopting %1"
                ),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                pinnedForkSource: AgentWorkflowPinnedForkSource(dev)
            )
            do {
                _ = try await coordRestarted.provisionDelegatedWorkflowRole(directDelegatedReq, localHostID: hostID)
                Issue.record("Expected targetPaneID == nil blocked error rather than adopting %1")
            } catch let blocked as AgentForkService.WorkflowForkOutcomeUnknownError {
                #expect(blocked.reason == "Must hit targetPaneID == nil without adopting %1")
            }

            // 3. Preserved path: When `forkRecoverySession` IS recorded and surviving `%2` matches
            //    `expectedChildID`, restart adoption succeeds and binds `%2`!
            activeCreationID.setValue(recoveryCreationID)
            activeChildConversation.setValue(expectedChildID)
            let recoveryRecord = AgentWorkflowProvisionedRole(
                roleID: revRole,
                creationID: recoveryCreationID,
                pluginID: "antigravity",
                workingDirectory: root.path,
                paneID: "%2",
                serverID: "1:500",
                startedAt: now,
                forkRecoverySession: .init(
                    sessionID: expectedChildID,
                    targetAccountLabel: "Default",
                    recoveryCommand: "agy --conversation \(expectedChildID)"
                )
            )
            let adopted = try await coordRestarted.provisionWorkflowRole(
                run: resumed2,
                roleID: revRole,
                spec: forkSpec,
                record: recoveryRecord,
                readyComposerSettleDelay: .zero,
                readinessPollInterval: .milliseconds(10),
                verifyForkSourceRoomMembership: false,
                onPaneCreated: { _, _, _ in }
            )
            #expect(adopted.instance.paneID == "%2")
            #expect(adopted.instance.conversationID == expectedChildID)
            #expect(acpCopies.value == 0)
        }
    }

    @Test
    @MainActor
    func codexPaginatedForkPersistsWALBeforeFormalRolloutAndBlocksSecondCloneAfterInitializeCrash() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ctrlx-r7-codex-crash-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let srcCodexHome = root.appendingPathComponent("src-codex", isDirectory: true)
        let dstCodexHome = root.appendingPathComponent("dst-codex", isDirectory: true)
        let srcSessions = srcCodexHome.appendingPathComponent("sessions/2026/12/31", isDirectory: true)
        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        for dir in [srcSessions, dstCodexHome, storeDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let srcSessionID = "01a29d8c-0000-70f0-a00e-999900001111"
        let srcRolloutURL = srcSessions.appendingPathComponent("rollout-2026-12-31T01-01-00-\(srcSessionID).jsonl")
        let paginatedRaw = """
        {"ordinal":0,"timestamp":"2026-12-31T01:01:00.000Z","type":"session_meta","payload":{"id":"\(srcSessionID)","session_id":"\(srcSessionID)","history_mode":"paginated"}}
        {"ordinal":1,"timestamp":"2026-12-31T01:01:01.000Z","type":"event_msg","payload":{"type":"item_completed","thread_id":"\(srcSessionID)","turn_id":"t1","item":{"type":"UserMessage","id":"u1","content":[{"type":"text","text":"hi","text_elements":[]}]}}}
        """ + "\n"
        try Data(paginatedRaw.utf8).write(to: srcRolloutURL)

        let ledgerURL = storeDir.appendingPathComponent("ledger.json")
        let crashSnapshotURL = root.appendingPathComponent("ledger-at-init-crash.json")
        let initMarkerURL = root.appendingPathComponent("init-seen.txt")
        let dstCrashCopy = root.appendingPathComponent("dst-codex-after-crash", isDirectory: true)
        let fakeCodex = root.appendingPathComponent("fake-codex-crash-init")
        // Fake Codex app-server: upon receiving `initialize`, snapshot BOTH the live workflow ledger
        // AND target `dstCodexHome` (proving WAL is ALREADY durable on disk while the 1 formal
        // cloned rollout exists), then exit abnormally to simulate an abrupt Host crash mid-initialize!
        let script = """
        #!/usr/bin/env python3
        import json, os, shutil, sys
        for line in sys.stdin:
            msg = json.loads(line)
            if msg.get("method") == "initialize":
                shutil.copyfile(\(String(reflecting: ledgerURL.path)), \(String(reflecting: crashSnapshotURL.path)))
                shutil.copytree(\(String(reflecting: dstCodexHome.path)), \(String(reflecting: dstCrashCopy.path)), dirs_exist_ok=True)
                with open(\(String(reflecting: initMarkerURL.path)), "w") as mf:
                    mf.write("init")
                sys.exit(1)
        """
        try Data(script.utf8).write(to: fakeCodex)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCodex.path)

        let hostID = UUID(), devRole = UUID(), revRole = UUID()
        let srcWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let srcObs = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 999,
            processRuntimeID: "rt-999",
            workspacePane: srcWS,
            paneID: "%1",
            conversationID: srcSessionID,
            displayName: "Codex Dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )

        let storeBefore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let dev = try await storeBefore.reconcile([srcObs])[0]
        let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
        let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
        var def = AgentWorkflowDefinition(
            name: "R7 Codex Crash",
            hostID: hostID,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
        )
        def.usesRoles = true
        def.bind(dev.target, to: devRole)
        let forkSpec = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            destination: .newRoom,
            workingDirectory: root.path,
            mode: .fork,
            forkSource: .role(devRole)
        )
        def.setLaunchSpec(forkSpec, for: revRole)
        let saved = try await storeBefore.saveDefinition(def, expectedRevision: nil)
        let run = try await storeBefore.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let creationID = UUID()
        let started = try await storeBefore.update(runID: run.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: revRole, creationID: creationID, pluginID: "codex", workingDirectory: root.path, now: now)
        }

        // Capture formal rollout count at WAL write time (must be 0 BEFORE staged.commit).
        let formalCountDuringWAL = LockIsolated(-1)
        let tracker = AgentForkCopyTracker(
            beforeMutatingCopy: { },
            prepareMutatingCopy: {
                let formal = (try? FileManager.default.subpathsOfDirectory(atPath: dstCodexHome.path))?.filter { $0.hasSuffix(".jsonl") } ?? []
                formalCountDuringWAL.setValue(formal.count)
                try await storeBefore.recordForkCopyStartingIfActive(
                    runID: run.id,
                    roleID: revRole,
                    expectedCreationID: creationID,
                    expectedControlRevision: started.controlRevision ?? 0,
                    now: now,
                    reason: "Rev: Native Fork copy started before confirmation."
                )
            }
        )
        await #expect(throws: (any Error).self) {
            _ = try await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
            } operation: {
                try await AgentForkCopyTracker.$current.withValue(tracker) {
                    try await CodexForkClient.liveValue.forkThread(CodexForkRequest(
                        command: fakeCodex.path,
                        targetConfigRoot: dstCodexHome.path,
                        sourceConfigRoot: srcCodexHome.path,
                        sourceSessionID: srcSessionID,
                        sourceRolloutPath: srcRolloutURL.path,
                        projectPath: root.path,
                        model: nil,
                        effort: nil
                    ))
                }
            }
        }
        // At WAL commit time, target `sessions/` had 0 formal rollouts; by `initialize`, WAL was already on disk!
        #expect(formalCountDuringWAL.value == 0)
        #expect(fm.fileExists(atPath: initMarkerURL.path))
        #expect(fm.fileExists(atPath: crashSnapshotURL.path))

        // Verify the exact snapshot captured during `initialize` ALREADY had 1 formal cloned rollout
        // on disk alongside the persisted WAL ledger (simulating an abrupt Host crash before cleanup).
        let targetRolloutsAtCrash = (try? fm.subpathsOfDirectory(atPath: dstCrashCopy.path))?.filter { $0.hasSuffix(".jsonl") } ?? []
        #expect(targetRolloutsAtCrash.count == 1)

        let restartedLedger = root.appendingPathComponent("restarted-codex-ledger.json")
        try Data(contentsOf: crashSnapshotURL).write(to: restartedLedger)
        let restartedStore = AgentWorkflowStore(fileURL: restartedLedger, hostID: hostID)
        let reloadedRun = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
        #expect(reloadedRun.status == .paused)
        #expect(reloadedRun.provisionedRoles?[revRole]?.forkCopyBlockedReason != nil)

        // Continue after restart MUST refuse to create a second clone (target `sessions/` stays at 1 `.jsonl`)!
        let resumed = try await restartedStore.resume(runID: run.id, expectedRevision: reloadedRun.revision, roundLimit: nil, now: now)
        let codexCore = CodexPluginCore()
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in nil }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes"), arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                    return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%1\u{1f}\u{1f}\(root.path)\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coord = AppCoordinator()
            coord.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coord.pluginRegistry = registry
            coord.agentWorkflowStore = restartedStore
            coord.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in [srcObs] }
            coord.agentWorkflowService = AgentWorkflowService(store: restartedStore, scan: { _ in [srcObs] }, schedule: { _ in }, now: { now })
            await #expect(throws: AgentForkService.WorkflowForkOutcomeUnknownError.self) {
                _ = try await coord.provisionWorkflowRole(
                    run: resumed,
                    roleID: revRole,
                    spec: forkSpec,
                    record: try #require(resumed.provisionedRoles?[revRole]),
                    verifyForkSourceRoomMembership: false,
                    onPaneCreated: { _, _, _ in }
                )
            }
        }
        let targetRollouts = (try? fm.subpathsOfDirectory(atPath: dstCrashCopy.path))?.filter { $0.hasSuffix(".jsonl") } ?? []
        #expect(targetRollouts.count == 1)
    }

    @Test
    @MainActor
    func concurrentRemoteRetryDuringInFlightWALDoesNotFreezeRecoveryAfterRollback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r7-inflight-wal-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let hostID = UUID(), revRole = UUID(), roomID = UUID(), runID = UUID(), creationID = UUID()
        let srcWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let childWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let srcInstance = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 1_001,
            processRuntimeID: "rt-1001",
            workspacePane: srcWS,
            paneID: "%1",
            conversationID: "01a29d8c-0000-70f0-a00e-aaaa11112222",
            displayName: "Codex Dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        ).instance(hostID: hostID, id: UUID())
        let childInstance = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 1_002,
            processRuntimeID: "rt-1002",
            workspacePane: childWS,
            paneID: "%2",
            conversationID: "01a29d8c-0000-70f0-a00e-bbbb33334444",
            displayName: "Codex Rev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        ).instance(hostID: hostID, id: UUID())

        let remoteStore = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("delegated-inflight.json"), hostID: hostID, now: { now })
        let caller = DelegatedWorkflowCaller(pairID: "coord-r7-inflight", publicKey: "pk", keyID: "kid")
        let walPersisted = AsyncStream<Void>.makeStream()
        let releaseFirstAttempt = AsyncStream<Void>.makeStream()
        let attemptCount = LockIsolated(0)
        let successfulForkCount = LockIsolated(0)
        let seenBlockedReasonOnRetry = LockIsolated<String?>("sentinel")

        let runtime = AgentWorkflowDelegatedRuntime(
            delegatedStore: remoteStore,
            gate: AgentWorkflowInputGate(now: { now }),
            temporaryDirectory: root.appendingPathComponent("inflight-tmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [srcInstance.agentID] },
            bindProvisionedMember: { _, _ in },
            localOccupiedAgents: { [] },
            refreshCatalog: { [srcInstance, childInstance] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provisionRole: { req, _, _, onPaneCreated in
                let attempt = attemptCount.withValue {
                    $0 += 1
                    return $0
                }
                let wal = AgentWorkflowDelegatedRuntime.activeForkCopyWAL
                if attempt == 1 {
                    // Simulate pre-dispatch WAL persisted right before slow Codex `initialize`.
                    try await wal?.onStarting("Rev: Temporary WAL during initialize.")
                    walPersisted.continuation.yield(())
                    walPersisted.continuation.finish()
                    var iter = releaseFirstAttempt.stream.makeAsyncIterator()
                    _ = await iter.next()
                    // First attempt fails before dispatching native copy and rolls back WAL cleanly.
                    await wal?.onRolledBack()
                    throw AgentWorkflowError("Codex initialize failed before thread/resume.")
                }
                // Second (post-rollback) Continue MUST NOT see any stale `forkCopyBlockedReason`!
                seenBlockedReasonOnRetry.setValue(req.record.forkCopyBlockedReason)
                try await wal?.onStarting("Rev: Real Fork attempt.")
                try await onPaneCreated(childInstance.paneID, childInstance.workspacePane.serverID, childInstance.workingDirectory)
                try await wal?.onSessionCreated(.init(
                    sessionID: childInstance.conversationID,
                    targetAccountLabel: "Codex",
                    recoveryCommand: "codex resume \(childInstance.conversationID)"
                ))
                successfulForkCount.withValue { $0 += 1 }
                return AgentWorkflowProvisionedResult(instance: childInstance, launchedModelSelection: nil)
            },
            now: { now }
        )

        let req = RemoteWorkflowProvisionRequest(
            roomID: roomID,
            runID: runID,
            roleID: revRole,
            roleName: "Rev",
            spec: .init(pluginID: "codex", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .agent(srcInstance.target)),
            record: .init(roleID: revRole, creationID: creationID, pluginID: "codex", workingDirectory: root.path, startedAt: now),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            pinnedForkSource: AgentWorkflowPinnedForkSource(srcInstance)
        )

        // Start attempt 1 and wait until temporary WAL is durable on disk while attempt 1 is still in flight.
        let firstTask = Task {
            try await runtime.handle(.provisionRole(req), caller: caller)
        }
        var walWaiter = walPersisted.stream.makeAsyncIterator()
        _ = await walWaiter.next()
        let inFlightPane = try await remoteStore.provisionedPane(creationID: creationID, coordinatorPairID: caller.pairID, runID: runID)
        #expect(inFlightPane?.forkCopyBlockedReason != nil)
        #expect(inFlightPane?.paneID.isEmpty == true)

        // Concurrent retry while attempt 1 is still waiting on `initialize`:
        // MUST throw the retryable in-flight error, NEVER returning `forkCopyBlockedReason`!
        do {
            let concurrentResp = try await runtime.handle(.provisionRole(req), caller: caller)
            Issue.record("Expected in-flight error, got response with blocked=\(String(describing: concurrentResp.forkCopyBlockedReason))")
        } catch let error as AgentWorkflowError {
            #expect(error.localizedDescription.contains("already being launched"))
        }

        // Release attempt 1 so it fails before copy dispatch and rolls back its temporary WAL.
        releaseFirstAttempt.continuation.yield(())
        releaseFirstAttempt.continuation.finish()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await firstTask.value
        }
        let rolledBackPane = try await remoteStore.provisionedPane(creationID: creationID, coordinatorPairID: caller.pairID, runID: runID)
        #expect(rolledBackPane?.forkCopyBlockedReason == nil)
        #expect(rolledBackPane?.paneID.isEmpty == true)

        // Continue after rollback (even if a stale Coordinator replay carried an old `forkCopyBlockedReason`):
        // Participant's authoritative rolled-back record clears the stale block and completes 1 clean Fork!
        let staleContinueReq = RemoteWorkflowProvisionRequest(
            roomID: roomID,
            runID: runID,
            roleID: revRole,
            roleName: "Rev",
            spec: .init(pluginID: "codex", destination: .newRoom, workingDirectory: root.path, mode: .fork, forkSource: .agent(srcInstance.target)),
            record: .init(
                roleID: revRole,
                creationID: creationID,
                pluginID: "codex",
                workingDirectory: root.path,
                startedAt: now,
                forkCopyBlockedReason: "Stale temporary WAL from timed-out retry"
            ),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            pinnedForkSource: AgentWorkflowPinnedForkSource(srcInstance)
        )
        let continueResp = try await runtime.handle(.provisionRole(staleContinueReq), caller: caller)
        #expect(continueResp.forkCopyBlockedReason == nil)
        #expect(continueResp.provisionedInstance?.agentID == childInstance.agentID)
        #expect(seenBlockedReasonOnRetry.value == nil)
        #expect(successfulForkCount.value == 1)
    }

    @Test
    @MainActor
    func remoteAutoRecycleBlocksOnMidFlightRevocationAndPreservesAuthorizedClose() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-recycle-revoke-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let hostID = UUID(), roomID = UUID(), runID = UUID(), roleID = UUID(), creationID = UUID()
        let sessionUUID = UUID(), windowUUID = UUID(), paneUUID = UUID()
        let wsIdentity = WorkspacePaneIdentity(serverID: "1:500", sessionID: sessionUUID, windowID: windowUUID, paneID: paneUUID)
        let sep = String(PaneInfo.fieldSeparator)
        let paneRow = [
            "%12", "Work", "1", "0", "codex", "/work/repo", "120", "40", "1", "codex", "", "codex",
            "1", "", "", "", "@2", "1:500", sessionUUID.uuidString, windowUUID.uuidString, paneUUID.uuidString,
            "$1", "", "", "", "", "/work/repo",
        ].joined(separator: sep)
        let healthyObs = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 120,
            processRuntimeID: "rt-120",
            workspacePane: wsIdentity,
            paneID: "%12",
            conversationID: "conv-120",
            displayName: "Worker",
            workingDirectory: "/work/repo",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let boundAgentID = AgentID(hostID: hostID, paneID: paneUUID)
        let caller = DelegatedWorkflowCaller(pairID: "coord-recycle-revoke", publicKey: "pk", keyID: "kid")
        let isAuthorizedFlag = LockIsolated(true)
        let killCalls = LockIsolated<[[String]]>([])
        let onScan = LockIsolated<(@Sendable () async -> Void)?>(nil)
        let onBeforeRunWithLaunch = LockIsolated<(@Sendable () async -> Void)?>(nil)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes") {
                    if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                        let row = "1:500\u{1f}%12\u{1f}\(creationID.uuidString)\u{1f}/work/repo\n"
                        return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((paneRow + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    let row = "1:500\u{1f}%12\u{1f}\(paneUUID.uuidString)\n"
                    return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                }
                if arguments.contains(where: { $0.contains("kill-pane") }) {
                    killCalls.withValue { $0.append(arguments) }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                if let hook = onBeforeRunWithLaunch.value {
                    await hook()
                }
                try await MainActor.run {
                    try launch {
                        if arguments.contains(where: { $0.contains("kill-pane") }) {
                            killCalls.withValue { $0.append(arguments) }
                        }
                    }
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let gate = AgentWorkflowInputGate(now: { now })
            coordinator.agentWorkflowInputGate = gate
            let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID, inputGate: gate)
            coordinator.agentWorkflowStore = store
            let delegatedStore = AgentWorkflowDelegatedStore(fileURL: dir.appendingPathComponent("delegated.json"), hostID: hostID, inputGate: gate, now: { now })
            coordinator.agentWorkflowDelegatedStore = delegatedStore
            try await delegatedStore.recordProvisionedPane(
                coordinatorPairID: caller.pairID,
                roomID: roomID,
                runID: runID,
                roleID: roleID,
                creationID: creationID,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                mode: .fresh,
                autoRecycle: true,
                agentID: boundAgentID,
                processRuntimeID: "rt-120",
                conversationID: "conv-120"
            )
            let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in
                if let hook = onScan.value {
                    await hook()
                }
                return [healthyObs]
            }
            coordinator.agentRuntimeCatalog = catalog
            coordinator.agentWorkflowService = AgentWorkflowService(
                store: store,
                scan: { _ in
                    try await catalog.snapshot(refresh: true).map { _ in healthyObs }
                },
                schedule: { _ in },
                now: { now }
            )
            let runtime = AgentWorkflowDelegatedRuntime(
                delegatedStore: delegatedStore,
                gate: gate,
                temporaryDirectory: dir.appendingPathComponent("delegated-tmp"),
                isAuthorized: { _, _ in isAuthorizedFlag.value },
                localOccupiedAgents: { [] },
                refreshCatalog: { [healthyObs.instance(hostID: hostID, id: UUID())] },
                inspectInput: { $0 },
                submit: { _, _, _, _, _ in },
                recyclePane: { record, request in
                    try await coordinator.recycleLocalProvisionedPaneCore(
                        creationID: record.creationID,
                        runID: record.runID,
                        paneID: record.paneID,
                        serverID: record.serverID,
                        pluginID: record.pluginID,
                        boundAgentID: record.agentID ?? request.expectedAgentID,
                        boundProcessRuntimeID: record.processRuntimeID ?? request.expectedProcessRuntimeID,
                        boundConversationID: record.conversationID ?? request.expectedConversationID,
                        humanTakenOver: record.humanTakenOver == true || request.humanTakenOver == true,
                        startedAt: record.createdAt ?? record.updatedAt,
                        enqueuedAt: record.updatedAt,
                        authorizationGuard: AgentWorkflowDelegatedRuntime.activeRecycleAuthorization
                    )
                },
                now: { now }
            )
            let recycleRequest = RemoteWorkflowRecycleRequest(
                roomID: roomID,
                runID: runID,
                roleID: roleID,
                creationID: creationID,
                paneID: "%12",
                serverID: "1:500",
                expectedAgentID: boundAgentID,
                expectedProcessRuntimeID: "rt-120",
                expectedConversationID: "conv-120",
                humanTakenOver: false,
                startedAt: now
            )

            // 1. Revoke authorization while `refreshInstancesCatalog` is suspended -> MUST abort before killPane.
            let scanEntered = AsyncStream<Void>.makeStream()
            let releaseScan = AsyncStream<Void>.makeStream()
            let didTriggerScan = LockIsolated(false)
            onScan.setValue {
                let first = didTriggerScan.withValue { seen -> Bool in
                    guard !seen else { return false }
                    seen = true
                    return true
                }
                guard first else { return }
                scanEntered.continuation.yield(())
                scanEntered.continuation.finish()
                var iter = releaseScan.stream.makeAsyncIterator()
                _ = await iter.next()
            }
            let revokedTask = Task {
                try await runtime.handle(.recycleProvisionedRole(recycleRequest), caller: caller)
            }
            var enteredIter = scanEntered.stream.makeAsyncIterator()
            _ = await enteredIter.next()
            isAuthorizedFlag.setValue(false)
            try await delegatedStore.revokeCoordinator(pairID: caller.pairID)
            releaseScan.continuation.yield(())
            releaseScan.continuation.finish()
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await revokedTask.value
            }
            #expect(killCalls.value.isEmpty)
            let afterFirst = try await delegatedStore.provisionedPane(creationID: creationID, coordinatorPairID: caller.pairID, runID: runID)
            #expect(afterFirst?.recycleOutcome == nil)

            // 2. Revoke synchronously right before `Process.run()` inside `launchPhysicalClose` -> atomic permit aborts.
            onScan.setValue(nil)
            isAuthorizedFlag.setValue(true)
            let revokedAtLaunch = LockIsolated(false)
            onBeforeRunWithLaunch.setValue {
                let first = revokedAtLaunch.withValue { seen -> Bool in
                    guard !seen else { return false }
                    seen = true
                    return true
                }
                guard first else { return }
                try? await delegatedStore.revokeCoordinator(pairID: caller.pairID)
            }
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await runtime.handle(.recycleProvisionedRole(recycleRequest), caller: caller)
            }
            #expect(killCalls.value.isEmpty)
            let afterSecond = try await delegatedStore.provisionedPane(creationID: creationID, coordinatorPairID: caller.pairID, runID: runID)
            #expect(afterSecond?.recycleOutcome == nil)

            // 3. Preserved normal path: authorized remote auto-recycle closes cleanly and records `.recycled`.
            onBeforeRunWithLaunch.setValue(nil)
            isAuthorizedFlag.setValue(true)
            let response = try await runtime.handle(.recycleProvisionedRole(recycleRequest), caller: caller)
            if case .recycled = response.recycleOutcome {} else {
                Issue.record("Expected authorized remote auto-recycle to succeed, got \(String(describing: response.recycleOutcome))")
            }
            #expect(killCalls.value.count == 1)
        }
    }

    @Test
    @MainActor
    func agentChatTakeoverSurvivesCompletionAndRestartToBlockDelayedAutoRecycle() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-chat-takeover-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let hostID = UUID(), roleID = UUID(), creationID = UUID()
        let sessionUUID = UUID(), windowUUID = UUID(), paneUUID = UUID()
        let wsIdentity = WorkspacePaneIdentity(serverID: "1:500", sessionID: sessionUUID, windowID: windowUUID, paneID: paneUUID)
        let sep = String(PaneInfo.fieldSeparator)
        let paneRow = [
            "%12", "Work", "1", "0", "codex", "/work/repo", "120", "40", "1", "codex", "", "codex",
            "1", "", "", "", "@2", "1:500", sessionUUID.uuidString, windowUUID.uuidString, paneUUID.uuidString,
            "$1", "", "", "", "", "/work/repo",
        ].joined(separator: sep)
        let healthyObs = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 120,
            processRuntimeID: "rt-120",
            workspacePane: wsIdentity,
            paneID: "%12",
            conversationID: "conv-120",
            displayName: "Worker",
            workingDirectory: "/work/repo",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let liveInstance = healthyObs.instance(hostID: hostID, id: UUID())
        let ledgerURL = dir.appendingPathComponent("ledger.json")
        let killCalls = LockIsolated<[[String]]>([])
        let rejectNextWrite = LockIsolated(true)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes") {
                    if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                        let row = "1:500\u{1f}%12\u{1f}\(creationID.uuidString)\u{1f}/work/repo\n"
                        return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((paneRow + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    let row = "1:500\u{1f}%12\u{1f}\(paneUUID.uuidString)\n"
                    return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                }
                if arguments.contains(where: { $0.contains("kill-pane") }) {
                    killCalls.withValue { $0.append(arguments) }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                try await MainActor.run {
                    try launch {
                        if arguments.contains(where: { $0.contains("kill-pane") }) {
                            killCalls.withValue { $0.append(arguments) }
                        }
                    }
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let gate = AgentWorkflowInputGate(now: { now })
            coordinator.agentWorkflowInputGate = gate
            let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: gate)
            coordinator.agentWorkflowStore = store
            let node = AgentWorkflowNode(name: "Work", agentInstanceID: roleID, input: .init(text: "Do work"))
            var def = AgentWorkflowDefinition(name: "ChatTakeover", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, participants: [.init(agentInstanceID: roleID, name: "Worker")])
            def.usesRoles = true
            def.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/repo", autoRecycle: true), for: roleID)
            let savedDef = try await store.saveDefinition(def, expectedRevision: nil)
            var run = try await store.start(definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            run = try await store.update(runID: run.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: roleID, creationID: creationID, pluginID: "codex", workingDirectory: "/work/repo", now: now)
                try execution.recordProvisionedRolePane(roleID: roleID, paneID: "%12", serverID: "1:500", workingDirectory: "/work/repo")
                try execution.bindProvisionedRole(roleID: roleID, instance: liveInstance)
                execution.end()
            }
            // Simulate first recycle attempt returning `.retryLater` (item remains in queue).
            #expect((try await store.pendingAutoRecycles()).count == 1)

            let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in [healthyObs] }
            coordinator.agentRuntimeCatalog = catalog
            coordinator.agentWorkflowService = AgentWorkflowService(
                store: store,
                scan: { _ in [healthyObs] },
                schedule: { _ in },
                now: { now }
            )
            let msgStore = AgentMessageStore(directory: dir.appendingPathComponent("messages"))
            let writer = AgentInputWriter(
                gate: gate,
                inspect: { $0 },
                submit: { _, _, _, authorize, _ in
                    if rejectNextWrite.value {
                        throw AgentWorkflowInputNotWritten(reason: "Pre-write rejection.")
                    }
                    try authorize {}
                }
            )
            let msgService = AgentMessageService(
                store: msgStore,
                catalog: catalog,
                writer: writer,
                temporaryDirectory: dir.appendingPathComponent("msg-tmp"),
                inspect: { $0 },
                occupied: { _ in nil },
                provider: { _ in nil },
                onHumanTakeover: { paneID, serverID in
                    await coordinator.recordHumanTakeoverIfProvisioned(paneID: paneID, serverID: serverID)
                },
                onFailure: { _ in }
            )
            coordinator.agentMessages = msgService

            // 1. Pre-write failure (`AgentWorkflowInputNotWritten`) MUST NOT latch human takeover.
            try await msgService.sendChat(id: UUID(), instance: liveInstance, text: "Not sent", followUp: false)
            #expect(!gate.hasHumanEdit(paneID: "%12", since: now))
            #expect((try await store.pendingAutoRecycles()).first?.humanTakenOver != true)

            // 2. Real chat submission succeeds, then completes (clearing `MessageClaim` and message occupancy)
            //    -> durable `humanTakenOver` MUST block delayed recycle even after Host restart!
            rejectNextWrite.setValue(false)
            let takeoverMsgID = UUID()
            try await msgService.sendChat(id: takeoverMsgID, instance: liveInstance, text: "User taking over", followUp: false)
            #expect(try await msgStore.message(takeoverMsgID)?.status == .awaitingAcceptance)
            try await msgStore.update(takeoverMsgID) {
                $0.status = .succeeded
                $0.completedAt = now
            }
            await msgService.shutdown()
            #expect(gate.hasHumanEdit(paneID: "%12", since: now))

            // Simulate Host restart: fresh in-memory gate (`lastHumanEditAt` empty) + reloaded ledger from disk.
            let restartedCoordinator = AppCoordinator()
            let restartedGate = AgentWorkflowInputGate(now: { now.addingTimeInterval(60) })
            restartedCoordinator.agentWorkflowInputGate = restartedGate
            let reloadedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID, inputGate: restartedGate)
            restartedCoordinator.agentWorkflowStore = reloadedStore
            restartedCoordinator.agentRuntimeCatalog = catalog
            restartedCoordinator.agentWorkflowService = AgentWorkflowService(
                store: reloadedStore,
                scan: { _ in [healthyObs] },
                schedule: { _ in },
                now: { now.addingTimeInterval(60) }
            )
            let queued = try #require((try await reloadedStore.pendingAutoRecycles()).first)
            #expect(queued.humanTakenOver == true)

            // Even if a caller passes `humanTakenOver: false`, `verifyLocalRecyclePreconditions` reads reloaded ledger and skips!
            let outcome = await restartedCoordinator.recycleLocalProvisionedPane(
                creationID: creationID,
                runID: run.id,
                paneID: "%12",
                serverID: "1:500",
                pluginID: "codex",
                boundAgentID: liveInstance.agentID,
                boundProcessRuntimeID: "rt-120",
                boundConversationID: "conv-120",
                humanTakenOver: false,
                startedAt: now,
                enqueuedAt: now
            )
            if case .skipped = outcome {} else {
                Issue.record("Expected delayed recycle to skip after Agent Chat takeover, got \(outcome)")
            }
            #expect(killCalls.value.isEmpty)
        }
    }

    @Test
    @MainActor
    func concurrentRemoteReleaseAndRecycleSerializesAndPreservesTerminalSkip() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r3-release-recycle-race-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let hostA = UUID(), hostB = UUID(), roomID = UUID(), runID = UUID(), roleID = UUID(), creationID = UUID()
        let wsB = WorkspacePaneIdentity(serverID: "b:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let busyInstanceB = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 201,
            processRuntimeID: "rt-201",
            workspacePane: wsB,
            paneID: "%20",
            conversationID: "conv-201",
            displayName: "Remote B",
            workingDirectory: "/remote/repo",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .busy
        ).instance(hostID: hostB, id: UUID())
        let caller = DelegatedWorkflowCaller(pairID: "coord-a", publicKey: "pk", keyID: "kid")

        // Part 1: Participant Host B blocks `.recycleProvisionedRole` while `.releaseReservation` is scanning,
        // and protects `.skipped` terminal outcome against late overwrites.
        let storeB = AgentWorkflowDelegatedStore(fileURL: dir.appendingPathComponent("delegated-b.json"), hostID: hostB, now: { now })
        try await storeB.recordProvisionedPane(
            coordinatorPairID: caller.pairID,
            roomID: roomID,
            runID: runID,
            roleID: roleID,
            creationID: creationID,
            paneID: "%20",
            serverID: "b:1",
            pluginID: "codex",
            mode: .fresh,
            autoRecycle: true,
            agentID: busyInstanceB.agentID,
            processRuntimeID: "rt-201",
            conversationID: "conv-201"
        )
        let releaseScanStarted = AsyncStream<Void>.makeStream()
        let resumeReleaseScan = AsyncStream<Void>.makeStream()
        let recyclePaneCalls = LockIsolated(0)
        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: storeB,
            gate: AgentWorkflowInputGate(now: { now }),
            temporaryDirectory: dir.appendingPathComponent("b-tmp"),
            isAuthorized: { _, _ in true },
            localOccupiedAgents: { [] },
            refreshCatalog: {
                releaseScanStarted.continuation.yield(())
                releaseScanStarted.continuation.finish()
                var iter = resumeReleaseScan.stream.makeAsyncIterator()
                _ = await iter.next()
                return [busyInstanceB]
            },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            recyclePane: { _, _ in
                recyclePaneCalls.withValue { $0 += 1 }
                return .recycled(detail: nil)
            },
            now: { now }
        )

        let releaseTask = Task {
            try await runtimeB.handle(.releaseReservation(runID: runID), caller: caller)
        }
        var waitStarted = releaseScanStarted.stream.makeAsyncIterator()
        _ = await waitStarted.next()

        let recycleReq = RemoteWorkflowRecycleRequest(
            roomID: roomID,
            runID: runID,
            roleID: roleID,
            creationID: creationID,
            paneID: "%20",
            serverID: "b:1",
            expectedAgentID: busyInstanceB.agentID,
            expectedProcessRuntimeID: "rt-201",
            expectedConversationID: "conv-201",
            humanTakenOver: false,
            startedAt: now
        )
        let midReleaseResp = try await runtimeB.handle(.recycleProvisionedRole(recycleReq), caller: caller)
        if case .retryLater = midReleaseResp.recycleOutcome {} else {
            Issue.record("Expected .retryLater while releaseReservation is in flight, got \(String(describing: midReleaseResp.recycleOutcome))")
        }
        #expect(recyclePaneCalls.value == 0)

        resumeReleaseScan.continuation.yield(())
        resumeReleaseScan.continuation.finish()
        _ = try await releaseTask.value

        let postReleaseResp = try await runtimeB.handle(.recycleProvisionedRole(recycleReq), caller: caller)
        if case .skipped = postReleaseResp.recycleOutcome {} else {
            Issue.record("Expected permanent .skipped after busy release, got \(String(describing: postReleaseResp.recycleOutcome))")
        }
        #expect(recyclePaneCalls.value == 0)

        // Direct store overwrite attempt MUST preserve terminal `.skipped`.
        let preserved = try await storeB.recordProvisionedPaneRecycleOutcome(
            creationID: creationID,
            coordinatorPairID: caller.pairID,
            runID: runID,
            outcome: .recycled(detail: "Late overwrite")
        )
        if case .skipped = preserved {} else {
            Issue.record("Expected terminal .skipped to be preserved, got \(preserved)")
        }

        // Part 2: Coordinator A awaits in-flight remote release before sending recycle, and skips recycle
        // while release remains pending (then delivers recycle once release completes).
        let storeA = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger-a.json"), hostID: hostA)
        let node = AgentWorkflowNode(name: "RemoteWork", agentInstanceID: roleID, input: .init(text: "Run"))
        var def = AgentWorkflowDefinition(name: "RemoteOrder", hostID: hostA, nodes: [node], edges: [], entryNodeID: node.id, participants: [.init(agentInstanceID: roleID, name: "Remote")])
        def.usesRoles = true
        let remoteSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/remote/repo", hostID: hostB, autoRecycle: true)
        let saved = try await storeA.saveDefinition(def, expectedRevision: nil)
        let coordReleaseStarted = AsyncStream<Void>.makeStream()
        let coordResumeRelease = AsyncStream<Void>.makeStream()
        let releaseShouldFail = LockIsolated(true)
        let events = LockIsolated<[String]>([])
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in RemoteWorkflowResponse(instances: []) },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in
                events.withValue { $0.append("release-start") }
                if releaseShouldFail.value {
                    coordReleaseStarted.continuation.yield(())
                    coordReleaseStarted.continuation.finish()
                    var iter = coordResumeRelease.stream.makeAsyncIterator()
                    _ = await iter.next()
                    events.withValue { $0.append("release-fail") }
                    throw AgentWorkflowError("Transient disconnect")
                }
                events.withValue { $0.append("release-ok") }
            },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("unused") },
            invocationStatus: { _, _, _ in throw AgentWorkflowError("unused") },
            invocationResultText: { _, _, _, _ in throw AgentWorkflowError("unused") },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("unused") },
            recycleProvisionedRole: { _, _ in
                events.withValue { $0.append("recycle") }
                return .recycled(detail: nil)
            },
            verifyCandidate: { _, _, _, _ in }
        )
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { _ in },
            remotePeerClient: peerClient,
            now: { now }
        )
        let readyInstanceB: AgentWorkflowInstance = {
            var copy = busyInstanceB
            copy.readiness = .ready
            return copy
        }()
        var runA = try await storeA.start(
            definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleLaunchSpecs: [roleID: remoteSpec],
            startRoomID: roomID
        )
        runA = try await storeA.update(runID: runA.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: roleID, creationID: creationID, pluginID: "codex", workingDirectory: "/remote/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleID, paneID: "%20", serverID: "b:1", workingDirectory: "/remote/repo")
            try execution.bindProvisionedRole(roleID: roleID, instance: readyInstanceB)
        }
        let endTask = Task {
            try await serviceA.end(runID: runA.id, expectedRevision: runA.revision)
        }
        var waitCoord = coordReleaseStarted.stream.makeAsyncIterator()
        _ = await waitCoord.next()
        // Concurrent second drain while release is in flight MUST wait and MUST NOT call recycle before release succeeds!
        let concurrentDrain = Task {
            await serviceA.drainPendingAutoRecycles()
        }
        coordResumeRelease.continuation.yield(())
        coordResumeRelease.continuation.finish()
        _ = try await endTask.value
        await concurrentDrain.value
        #expect(events.value == ["release-start", "release-fail"])
        #expect((try await storeA.pendingAutoRecycles()).count == 1)

        // Once release succeeds, subsequent completion drain delivers release then recycle cleanly in order.
        releaseShouldFail.setValue(false)
        await serviceA.handleRunCompleted(runA.id)
        #expect(events.value == ["release-start", "release-fail", "release-start", "release-ok", "recycle"])
        #expect((try await storeA.pendingAutoRecycles()).isEmpty)
    }

    @Test
    @MainActor
    func endAndRejectApprovalReturnFreshRevisionAndFinalAutoRecycleOutcome() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r4-fresh-return-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let hostID = UUID(), roleID = UUID()
        let ws = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 301,
            processRuntimeID: "rt-301",
            workspacePane: ws,
            paneID: "%31",
            conversationID: "conv-301",
            displayName: "Worker",
            workingDirectory: "/work/repo",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let inst = obs.instance(hostID: hostID, id: UUID())
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [obs] },
            schedule: { _ in },
            performAutoRecycle: { _ in .recycled(detail: "Closed cleanly.") },
            now: { now }
        )

        // 1. `end()` returns post-recycle revision & `.recycled` status so immediate `deleteRun` succeeds.
        let workNode = AgentWorkflowNode(name: "Work", agentInstanceID: roleID, input: .init(text: "Do work"))
        var endDef = AgentWorkflowDefinition(name: "EndFresh", hostID: hostID, nodes: [workNode], edges: [], entryNodeID: workNode.id, participants: [.init(agentInstanceID: roleID, name: "Worker")])
        endDef.usesRoles = true
        endDef.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/repo", autoRecycle: true), for: roleID)
        let savedEndDef = try await store.saveDefinition(endDef, expectedRevision: nil)
        var endRun = try await store.start(definitionID: savedEndDef.id, expectedRevision: savedEndDef.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        endRun = try await store.update(runID: endRun.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleID, paneID: "%31", serverID: "1:500", workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: roleID, instance: inst)
        }
        let ended = try await service.end(runID: endRun.id, expectedRevision: endRun.revision)
        #expect(ended.provisionedRoles?[roleID]?.recycleStatus == .recycled)
        #expect(ended.provisionedRoles?[roleID]?.recycleDetail == "Closed cleanly.")
        try await service.deleteRun(id: ended.id, expectedRevision: ended.revision)

        // 2. Rejecting an approval (`approve: false`) returns post-recycle revision & `.recycled` status so immediate `deleteRun` succeeds.
        let afterNode = AgentWorkflowNode(name: "Publish", agentInstanceID: roleID, input: .init(text: "Publish"))
        var approvalDef = AgentWorkflowDefinition(
            name: "ApprovalFresh",
            hostID: hostID,
            nodes: [afterNode],
            edges: [],
            entryNodeID: afterNode.id,
            participants: [.init(agentInstanceID: roleID, name: "Worker")]
        )
        try approvalDef.insertApproval(before: afterNode.id)
        approvalDef.usesRoles = true
        approvalDef.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/repo", autoRecycle: true), for: roleID)
        let savedApprovalDef = try await store.saveDefinition(approvalDef, expectedRevision: nil)
        let gateNode = try #require(savedApprovalDef.nodes.first { $0.kind == .approval })
        var approvalRun = try await store.start(definitionID: savedApprovalDef.id, expectedRevision: savedApprovalDef.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        approvalRun = try await store.update(runID: approvalRun.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleID, paneID: "%31", serverID: "1:500", workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: roleID, instance: inst)
            _ = try execution.prepareInvocation(nodeID: gateNode.id, now: now)
        }
        let pendingID = try #require(approvalRun.pendingApproval?.id)
        let rejected = try await service.decideApproval(
            runID: approvalRun.id,
            invocationID: pendingID,
            expectedRevision: approvalRun.revision,
            approve: false
        )
        #expect(rejected.status == .ended)
        #expect(rejected.provisionedRoles?[roleID]?.recycleStatus == .recycled)
        try await service.deleteRun(id: rejected.id, expectedRevision: rejected.revision)
    }

    @Test
    @MainActor
    func localCLIInputToMissingPaneNeverMarksRemoteHostProvisionedRoleAsTakenOver() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r5-host-scope-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let hostA = UUID(), hostB = UUID(), roomID = UUID()
        let remoteRoleID = UUID(), localRoleID = UUID()
        let remoteCreationID = UUID(), localCreationID = UUID()
        let wsB = WorkspacePaneIdentity(serverID: "b-srv:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let wsA = WorkspacePaneIdentity(serverID: "a-srv:200", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instB = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 401,
            processRuntimeID: "rt-401",
            workspacePane: wsB,
            paneID: "%77",
            conversationID: "conv-401",
            displayName: "Remote 77",
            workingDirectory: "/remote/repo",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        ).instance(hostID: hostB, id: UUID())
        let instA = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 402,
            processRuntimeID: "rt-402",
            workspacePane: wsA,
            paneID: "%78",
            conversationID: "conv-402",
            displayName: "Local 78",
            workingDirectory: "/local/repo",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        ).instance(hostID: hostA, id: UUID())

        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostA)
        let n1 = AgentWorkflowNode(name: "Remote", agentInstanceID: remoteRoleID, input: .init(text: "R"))
        let n2 = AgentWorkflowNode(name: "Local", agentInstanceID: localRoleID, input: .init(text: "L"))
        var def = AgentWorkflowDefinition(
            name: "HostScopeTakeover",
            hostID: hostA,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [
                .init(agentInstanceID: remoteRoleID, name: "Remote"),
                .init(agentInstanceID: localRoleID, name: "Local"),
            ]
        )
        def.usesRoles = true
        let remoteSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/remote/repo", hostID: hostB, autoRecycle: true)
        let localSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/local/repo", hostID: hostA, autoRecycle: true)
        def.setLaunchSpec(localSpec, for: localRoleID)
        let saved = try await store.saveDefinition(def, expectedRevision: nil)
        var run = try await store.start(
            definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleLaunchSpecs: [remoteRoleID: remoteSpec, localRoleID: localSpec],
            startRoomID: roomID
        )
        run = try await store.update(runID: run.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: remoteRoleID, creationID: remoteCreationID, pluginID: "codex", workingDirectory: "/remote/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: remoteRoleID, paneID: "%77", serverID: "b-srv:100", workingDirectory: "/remote/repo")
            try execution.bindProvisionedRole(roleID: remoteRoleID, instance: instB)
            _ = try execution.beginProvisioningRole(roleID: localRoleID, creationID: localCreationID, pluginID: "codex", workingDirectory: "/local/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: localRoleID, paneID: "%78", serverID: "a-srv:200", workingDirectory: "/local/repo")
            try execution.bindProvisionedRole(roleID: localRoleID, instance: instA)
            execution.end()
        }

        // Local CLI input to missing local `%77` (`serverID == nil`) MUST NOT mark remote Host B's `%77`!
        try await store.markProvisionedPaneHumanTakenOver(paneID: "%77", serverID: nil)
        let afterRemoteMiss = try await store.snapshot()
        let runAfterMiss = try #require(afterRemoteMiss.runs.first(where: { $0.id == run.id }))
        #expect(runAfterMiss.provisionedRoles?[remoteRoleID]?.humanTakenOver != true)
        #expect(afterRemoteMiss.pendingAutoRecycles?.first(where: { $0.creationID == remoteCreationID })?.humanTakenOver != true)

        // Preserved local path: local input to `%78` DOES mark local Host A's `%78` in both run and queue!
        try await store.markProvisionedPaneHumanTakenOver(paneID: "%78", serverID: nil)
        let afterLocalHit = try await store.snapshot()
        let runAfterHit = try #require(afterLocalHit.runs.first(where: { $0.id == run.id }))
        #expect(runAfterHit.provisionedRoles?[localRoleID]?.humanTakenOver == true)
        #expect(afterLocalHit.pendingAutoRecycles?.first(where: { $0.creationID == localCreationID })?.humanTakenOver == true)
        #expect(runAfterHit.provisionedRoles?[remoteRoleID]?.humanTakenOver != true)
    }

    @Test
    @MainActor
    func concurrentLocalAutoRecycleDrainsHonorLiveQueueAndTerminalSkip() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-local-drain-race-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let hostID = UUID()
        let roleA = UUID(), roleB = UUID()
        let creationA = UUID(), creationB = UUID()
        let wsA = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let wsB = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obsA = AgentWorkflowObservation(
            pluginID: "codex", processID: 501, processRuntimeID: "rt-501",
            workspacePane: wsA, paneID: "%41", conversationID: "conv-501",
            displayName: "Worker A", workingDirectory: "/work/repo",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let obsB = AgentWorkflowObservation(
            pluginID: "codex", processID: 502, processRuntimeID: "rt-502",
            workspacePane: wsB, paneID: "%42", conversationID: "conv-502",
            displayName: "Worker B", workingDirectory: "/work/repo",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let instA = obsA.instance(hostID: hostID, id: UUID())
        let instB = obsB.instance(hostID: hostID, id: UUID())

        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let nA = AgentWorkflowNode(name: "A", agentInstanceID: roleA, input: .init(text: "A"))
        let nB = AgentWorkflowNode(name: "B", agentInstanceID: roleB, input: .init(text: "B"))
        var def = AgentWorkflowDefinition(
            name: "LocalRace", hostID: hostID, nodes: [nA, nB],
            edges: [.init(source: nA.id, target: nB.id)], entryNodeID: nA.id,
            participants: [.init(agentInstanceID: roleA, name: "A"), .init(agentInstanceID: roleB, name: "B")]
        )
        def.usesRoles = true
        def.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/repo", autoRecycle: true), for: roleA)
        def.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/repo", autoRecycle: true), for: roleB)
        let saved = try await store.saveDefinition(def, expectedRevision: nil)
        var run = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        run = try await store.update(runID: run.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: roleA, creationID: creationA, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleA, paneID: "%41", serverID: "1:500", workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: roleA, instance: instA)
            _ = try execution.beginProvisioningRole(roleID: roleB, creationID: creationB, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleB, paneID: "%42", serverID: "1:500", workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: roleB, instance: instB)
            execution.end()
        }
        #expect((try await store.pendingAutoRecycles()).count == 2)

        // Part 1: Drain 1 suspends on A; Drain 2 skips A, marks busy B permanently `.skipped` and removes B;
        // B later turns idle -> Drain 1 resumes and MUST NOT recycle B from its stale initial queue snapshot.
        let drain1AtA = AsyncStream<Void>.makeStream()
        let resumeDrain1A = AsyncStream<Void>.makeStream()
        let bIsBusy = LockIsolated(true)
        let callsByCreation = LockIsolated<[UUID: Int]>([:])
        let killedCreations = LockIsolated<[UUID]>([])
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [obsA, obsB] },
            schedule: { _ in },
            performAutoRecycle: { item in
                callsByCreation.withValue { $0[item.creationID, default: 0] += 1 }
                if item.creationID == creationA {
                    drain1AtA.continuation.yield(())
                    drain1AtA.continuation.finish()
                    var iter = resumeDrain1A.stream.makeAsyncIterator()
                    _ = await iter.next()
                    killedCreations.withValue { $0.append(item.creationID) }
                    return .recycled(detail: "Closed A")
                }
                if bIsBusy.value {
                    return .skipped(reason: "Kept open because B was busy.")
                }
                killedCreations.withValue { $0.append(item.creationID) }
                return .recycled(detail: "Closed B")
            },
            now: { now }
        )

        let drain1 = Task { await service.drainPendingAutoRecycles() }
        var waitA = drain1AtA.stream.makeAsyncIterator()
        _ = await waitA.next()

        // Drain 2 skips in-flight A, skips busy B permanently, and removes B from queue.
        await service.drainPendingAutoRecycles()
        bIsBusy.setValue(false)

        resumeDrain1A.continuation.yield(())
        resumeDrain1A.continuation.finish()
        await drain1.value

        #expect(callsByCreation.value[creationA] == 1)
        #expect(callsByCreation.value[creationB] == 1)
        #expect(killedCreations.value == [creationA])
        let finalRun = try #require((try await store.snapshot().runs.first(where: { $0.id == run.id })))
        #expect(finalRun.provisionedRoles?[roleA]?.recycleStatus == .recycled)
        #expect(finalRun.provisionedRoles?[roleB]?.recycleStatus == .skipped)
        #expect((try await store.pendingAutoRecycles()).isEmpty)

        // Part 2: Direct `recycleLocalProvisionedPane` also refuses to kill a locally `.skipped` role even when idle.
        let killCalls = LockIsolated<[[String]]>([])
        let sep = String(PaneInfo.fieldSeparator)
        let paneRowB = [
            "%42", "Work", "1", "0", "codex", "/work/repo", "120", "40", "1", "codex", "", "codex",
            "1", "", "", "", "@2", "1:500", wsB.sessionID.uuidString, wsB.windowID.uuidString, wsB.paneID.uuidString,
            "$1", "", "", "", "", "/work/repo",
        ].joined(separator: sep)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes") {
                    if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                        let row = "1:500\u{1f}%42\u{1f}\(creationB.uuidString)\u{1f}/work/repo\n"
                        return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((paneRowB + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    let row = "1:500\u{1f}%42\u{1f}\(wsB.paneID.uuidString)\n"
                    return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                }
                if arguments.contains(where: { $0.contains("kill-pane") }) {
                    killCalls.withValue { $0.append(arguments) }
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                try await MainActor.run {
                    try launch {
                        if arguments.contains(where: { $0.contains("kill-pane") }) {
                            killCalls.withValue { $0.append(arguments) }
                        }
                    }
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.agentWorkflowStore = store
            coordinator.agentWorkflowInputGate = AgentWorkflowInputGate(now: { now })
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in [obsB] }
            coordinator.agentWorkflowService = AgentWorkflowService(
                store: store, scan: { _ in [obsB] }, schedule: { _ in }, now: { now }
            )
            let directOutcome = await coordinator.recycleLocalProvisionedPane(
                creationID: creationB, runID: run.id, paneID: "%42", serverID: "1:500",
                pluginID: "codex", boundAgentID: instB.agentID,
                boundProcessRuntimeID: "rt-502", boundConversationID: "conv-502",
                humanTakenOver: false, startedAt: now, enqueuedAt: now
            )
            if case let .skipped(reason) = directOutcome {
                #expect(reason.contains("busy"))
            } else {
                Issue.record("Expected direct recycle to honor local terminal .skipped, got \(directOutcome)")
            }
            #expect(killCalls.value.isEmpty)
        }

        // Part 3: Preserved normal multi-item local path — two idle roles both recycle cleanly in sequence.
        let creationC = UUID(), creationD = UUID()
        var run2 = try await store.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now, authorizationExpiresAt: now.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        run2 = try await store.update(runID: run2.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: roleA, creationID: creationC, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleA, paneID: "%41", serverID: "1:500", workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: roleA, instance: instA)
            _ = try execution.beginProvisioningRole(roleID: roleB, creationID: creationD, pluginID: "codex", workingDirectory: "/work/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleB, paneID: "%42", serverID: "1:500", workingDirectory: "/work/repo")
            try execution.bindProvisionedRole(roleID: roleB, instance: instB)
            execution.end()
        }
        let normalRecycled = LockIsolated<[UUID]>([])
        let normalService = AgentWorkflowService(
            store: store, scan: { _ in [obsA, obsB] }, schedule: { _ in },
            performAutoRecycle: { item in
                normalRecycled.withValue { $0.append(item.creationID) }
                return .recycled(detail: "Closed cleanly")
            },
            now: { now }
        )
        await normalService.drainPendingAutoRecycles()
        #expect(Set(normalRecycled.value) == Set([creationC, creationD]))
        #expect((try await store.pendingAutoRecycles()).isEmpty)
    }

    @Test
    @MainActor
    func remoteAutoRecycleWaitsThroughOnRunEndedBeforeReleaseRegistration() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-onrunended-window-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let hostA = UUID(), hostB = UUID(), roomID = UUID(), roleID = UUID()
        let creation1 = UUID(), creation2 = UUID()
        let wsB = WorkspacePaneIdentity(serverID: "b:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instB = AgentWorkflowObservation(
            pluginID: "codex", processID: 601, processRuntimeID: "rt-601",
            workspacePane: wsB, paneID: "%60", conversationID: "conv-601",
            displayName: "Remote B", workingDirectory: "/remote/repo",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        ).instance(hostID: hostB, id: UUID())

        let storeA = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger-a.json"), hostID: hostA)
        let node = AgentWorkflowNode(name: "RemoteWork", agentInstanceID: roleID, input: .init(text: "Run"))
        var def = AgentWorkflowDefinition(
            name: "OnRunEndedOrder", hostID: hostA, nodes: [node], edges: [], entryNodeID: node.id,
            participants: [.init(agentInstanceID: roleID, name: "Remote")]
        )
        def.usesRoles = true
        let remoteSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/remote/repo", hostID: hostB, autoRecycle: true)
        let saved = try await storeA.saveDefinition(def, expectedRevision: nil)

        let events = LockIsolated<[String]>([])
        let onRunEndedEntered = AsyncStream<Void>.makeStream()
        let resumeOnRunEnded = AsyncStream<Void>.makeStream()
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in RemoteWorkflowResponse(instances: []) },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in events.withValue { $0.append("release") } },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("unused") },
            invocationStatus: { _, _, _ in throw AgentWorkflowError("unused") },
            invocationResultText: { _, _, _, _ in throw AgentWorkflowError("unused") },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("unused") },
            recycleProvisionedRole: { _, _ in
                events.withValue { $0.append("recycle") }
                return .recycled(detail: nil)
            },
            verifyCandidate: { _, _, _, _ in }
        )
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { _ in },
            onRunEnded: { _ in
                onRunEndedEntered.continuation.yield(())
                onRunEndedEntered.continuation.finish()
                var iter = resumeOnRunEnded.stream.makeAsyncIterator()
                _ = await iter.next()
            },
            remotePeerClient: peerClient,
            now: { now }
        )

        // 1. Interleave `drainPendingAutoRecycles` while `end()` is suspended inside `onRunEnded`:
        //    `enqueuePendingRemoteReleases` already ran before `onRunEnded`, so recycle MUST NOT precede release.
        var run1 = try await storeA.start(
            definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleLaunchSpecs: [roleID: remoteSpec],
            startRoomID: roomID
        )
        run1 = try await storeA.update(runID: run1.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: roleID, creationID: creation1, pluginID: "codex", workingDirectory: "/remote/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleID, paneID: "%60", serverID: "b:1", workingDirectory: "/remote/repo")
            try execution.bindProvisionedRole(roleID: roleID, instance: instB)
        }
        let endTask = Task { try await serviceA.end(runID: run1.id, expectedRevision: run1.revision) }
        var waitEnded = onRunEndedEntered.stream.makeAsyncIterator()
        _ = await waitEnded.next()

        #expect((try await storeA.pendingAutoRecycles()).count == 1)
        await serviceA.drainPendingAutoRecycles()
        #expect(events.value.isEmpty)

        resumeOnRunEnded.continuation.yield(())
        resumeOnRunEnded.continuation.finish()
        _ = try await endTask.value
        #expect(events.value == ["release", "recycle"])
        #expect((try await storeA.pendingAutoRecycles()).isEmpty)

        // 2. Direct `drainPendingAutoRecycles` for a terminal run whose release was never pre-registered
        //    (e.g., Runner completion before `handleRunCompleted` or fresh restart) MUST release before recycling.
        events.setValue([])
        var run2 = try await storeA.start(
            definitionID: saved.id, expectedRevision: saved.revision, requestID: UUID(), now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleLaunchSpecs: [roleID: remoteSpec],
            startRoomID: roomID
        )
        run2 = try await storeA.update(runID: run2.id) { execution in
            _ = try execution.beginProvisioningRole(roleID: roleID, creationID: creation2, pluginID: "codex", workingDirectory: "/remote/repo", now: now)
            try execution.recordProvisionedRolePane(roleID: roleID, paneID: "%60", serverID: "b:1", workingDirectory: "/remote/repo")
            try execution.bindProvisionedRole(roleID: roleID, instance: instB)
            execution.end()
        }
        await serviceA.drainPendingAutoRecycles()
        #expect(events.value == ["release", "recycle"])
        #expect((try await storeA.pendingAutoRecycles()).isEmpty)
    }

    @Test
    @MainActor
    func remoteAutoRecyclePreservesProcessLaunchFailureInsteadOfReportingRevocation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-launch-err-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let hostID = UUID(), roomID = UUID(), runID = UUID(), roleID = UUID(), creationID = UUID()
        let ws = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: "codex", processID: 701, processRuntimeID: "rt-701",
            workspacePane: ws, paneID: "%71", conversationID: "conv-701",
            displayName: "Worker", workingDirectory: "/work/repo",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let boundAgentID = obs.instance(hostID: hostID, id: UUID()).agentID
        let caller = DelegatedWorkflowCaller(pairID: "coord-a", publicKey: "pk", keyID: "kid")
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: dir.appendingPathComponent("delegated.json"), hostID: hostID, now: { now })
        try await delegatedStore.recordProvisionedPane(
            coordinatorPairID: caller.pairID, roomID: roomID, runID: runID, roleID: roleID,
            creationID: creationID, paneID: "%71", serverID: "1:500", pluginID: "codex",
            mode: .fresh, autoRecycle: true, agentID: boundAgentID,
            processRuntimeID: "rt-701", conversationID: "conv-701"
        )

        let sep = String(PaneInfo.fieldSeparator)
        let paneRow = [
            "%71", "Work", "1", "0", "codex", "/work/repo", "120", "40", "1", "codex", "", "codex",
            "1", "", "", "", "@2", "1:500", ws.sessionID.uuidString, ws.windowID.uuidString, ws.paneID.uuidString,
            "$1", "", "", "", "", "/work/repo",
        ].joined(separator: sep)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes") {
                    if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                        let row = "1:500\u{1f}%71\u{1f}\(creationID.uuidString)\u{1f}/work/repo\n"
                        return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((paneRow + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    let row = "1:500\u{1f}%71\u{1f}\(ws.paneID.uuidString)\n"
                    return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                try await MainActor.run {
                    try launch {
                        if arguments.contains(where: { $0.contains("kill-pane") }) {
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT), userInfo: [
                                NSLocalizedDescriptionKey: "tmux executable spawn failed (ENOENT)",
                            ])
                        }
                    }
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let gate = AgentWorkflowInputGate(now: { now })
            coordinator.agentWorkflowInputGate = gate
            coordinator.agentWorkflowDelegatedStore = delegatedStore
            let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID, inputGate: gate)
            coordinator.agentWorkflowStore = store
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in [obs] }
            coordinator.agentWorkflowService = AgentWorkflowService(
                store: store, scan: { _ in [obs] }, schedule: { _ in }, now: { now }
            )
            let runtime = AgentWorkflowDelegatedRuntime(
                delegatedStore: delegatedStore,
                gate: gate,
                temporaryDirectory: dir.appendingPathComponent("delegated-tmp"),
                isAuthorized: { _, _ in true },
                localOccupiedAgents: { [] },
                refreshCatalog: { [obs.instance(hostID: hostID, id: UUID())] },
                inspectInput: { $0 },
                submit: { _, _, _, _, _ in },
                recyclePane: { record, request in
                    try await coordinator.recycleLocalProvisionedPaneCore(
                        creationID: record.creationID, runID: record.runID,
                        paneID: record.paneID, serverID: record.serverID, pluginID: record.pluginID,
                        boundAgentID: record.agentID ?? request.expectedAgentID,
                        boundProcessRuntimeID: record.processRuntimeID ?? request.expectedProcessRuntimeID,
                        boundConversationID: record.conversationID ?? request.expectedConversationID,
                        humanTakenOver: false, startedAt: now, enqueuedAt: now,
                        authorizationGuard: AgentWorkflowDelegatedRuntime.activeRecycleAuthorization
                    )
                },
                now: { now }
            )
            let resp = try await runtime.handle(
                .recycleProvisionedRole(.init(
                    roomID: roomID, runID: runID, roleID: roleID, creationID: creationID,
                    paneID: "%71", serverID: "1:500",
                    expectedAgentID: boundAgentID, expectedProcessRuntimeID: "rt-701",
                    expectedConversationID: "conv-701", humanTakenOver: false, startedAt: now
                )),
                caller: caller
            )
            if case let .skipped(reason) = resp.recycleOutcome {
                #expect(reason.contains("ENOENT"))
                #expect(!reason.lowercased().contains("revoked"))
            } else {
                Issue.record("Expected underlying Process.run launch failure to be preserved, got \(String(describing: resp.recycleOutcome))")
            }
        }
    }

    // MARK: - D6: Offline read-only Room cache allows existing members, pauses before side effects, and recovers pending binds

    @Test
    @MainActor
    func offlineReadOnlyRoomCacheAllowsExistingMembersPausesBeforeCreateAndRecoversPendingBind() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-d6-offline-room-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let hostID = UUID(), roomID = UUID(), otherRoomID = UUID()
        let devRole = UUID(), revRole = UUID()
        let memberPaneID = UUID(), ungroupedPaneID = UUID(), newAgentPaneID = UUID()
        let memberWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: memberPaneID)
        let newAgentWS = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: newAgentPaneID)

        let memberObs = AgentWorkflowObservation(
            pluginID: "codex", processID: 801, processRuntimeID: "rt-801",
            workspacePane: memberWS, paneID: "%81", conversationID: "conv-801",
            displayName: "Member Dev", workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let newAgentObs = AgentWorkflowObservation(
            pluginID: "codex", processID: 802, processRuntimeID: "rt-802",
            workspacePane: newAgentWS, paneID: "%82", conversationID: "conv-802",
            displayName: "Created Rev", workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )

        let online = LockIsolated(true)
        let currentRooms = LockIsolated([
            WorkspaceRoom(id: roomID, name: "CtrlX", members: [.init(hostID: hostID, paneID: memberPaneID)]),
            WorkspaceRoom(id: otherRoomID, name: "OtherRoom", members: []),
        ])
        let revisionBox = LockIsolated(1)
        let paneCreateCalls = LockIsolated(0)

        let quota = RelayQuotaStatus(
            accountID: "acct-d6-offline",
            accountName: "D6User",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let forkCore = WorkflowForkTestCore(forkHasSideEffects: true)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentResumeExecutableClient.self].resolve = { configured, fallback in configured ?? fallback }
            $0[RelayAccessClient.self] = RelayAccessClient(
                status: { _, _, _ in RelayAccessStatus(metered: true, quota: quota) },
                removePair: { _, _, _ in },
                validateKey: { _, _ in RelayAccessStatus(metered: true, quota: quota) }
            )
            $0[RelayRoomsClient.self].list = { _ in
                guard online.value else {
                    throw WorkspaceRoomError(code: .offline, message: "Relay offline")
                }
                return WorkspaceRoomsSnapshot(accountID: "acct-d6-offline", revision: revisionBox.value, rooms: currentRooms.value)
            }
            $0[RelayRoomsClient.self].assignMember = { request, _ in
                guard online.value else {
                    throw WorkspaceRoomError(code: .offline, message: "Relay offline")
                }
                var rooms = currentRooms.value
                for idx in rooms.indices {
                    rooms[idx].members.removeAll { $0.hostID == request.hostID && $0.paneID == request.paneID }
                    if rooms[idx].id == request.targetRoomID {
                        rooms[idx].members.append(.init(hostID: request.hostID, paneID: request.paneID))
                    }
                }
                let updatedRooms = rooms
                currentRooms.setValue(updatedRooms)
                let nextRev = revisionBox.withValue {
                    $0 += 1
                    return $0
                }
                let snapshot = WorkspaceRoomsSnapshot(accountID: "acct-d6-offline", revision: nextRev, rooms: updatedRooms)
                return WorkspaceRoomsResponse(snapshot: snapshot, room: updatedRooms.first { $0.id == request.targetRoomID })
            }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("new-session") || arguments.contains("new-window") {
                    paneCreateCalls.withValue { $0 += 1 }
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

            // Configure Relay-backed WorkspaceRoomStore, sync initial online snapshot, then go OFFLINE into read-only cache.
            coordinator.workspaceRoomStore.configureSource(
                .relayAccount(
                    accountID: "acct-d6-offline",
                    auth: RelayRoomsAuthContext(
                        server: "https://relay.example.com",
                        pairID: "pair-d6",
                        role: "host",
                        expectedAccountID: "acct-d6-offline"
                    )
                )
            )
            let initialSnap = await coordinator.workspaceRoomStore.refresh(forceFresh: true)
            #expect(initialSnap?.room(id: roomID)?.name == "CtrlX")
            #expect(coordinator.workspaceRoomStore.canMutate)

            online.setValue(false)
            _ = await coordinator.workspaceRoomStore.refresh(forceFresh: true)
            #expect(coordinator.workspaceRoomStore.isReadOnlyCache)
            #expect(!coordinator.workspaceRoomStore.canMutate)

            // 1. D6: Offline read-only cache STILL allows verified local Room members and rejects ungrouped Agents!
            let verifiedName = try await coordinator.verifyLocalRoomWorkflowMembership(
                roomID: roomID,
                members: [.init(hostID: hostID, paneID: memberPaneID)]
            )
            #expect(verifiedName == "CtrlX")

            await #expect(throws: AgentWorkflowError.self) {
                _ = try await coordinator.verifyLocalRoomWorkflowMembership(
                    roomID: roomID,
                    members: [.init(hostID: hostID, paneID: ungroupedPaneID)]
                )
            }

            // 2. D6: Offline read-only cache pauses BEFORE creating a tmux pane or copying a Fork session!
            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
            let instances = try await store.reconcile([memberObs])
            let memberInst = instances[0]
            coordinator.agentWorkflowStore = store
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in [memberObs] }

            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole)
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole)
            var def = AgentWorkflowDefinition(
                name: "Offline Auto-Create Guard",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")]
            )
            def.usesRoles = true
            def.bind(memberInst.target, to: devRole)
            let freshSpec = AgentWorkflowAgentLaunchSpec(
                pluginID: "codex",
                destination: .newRoom,
                workingDirectory: root.path
            )
            def.setLaunchSpec(freshSpec, for: revRole)
            let saved = try await store.saveDefinition(def, expectedRevision: nil)
            let run = try await store.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: roomID,
                startRoomName: "CtrlX"
            )
            let record = try await store.update(runID: run.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: revRole, creationID: UUID(), pluginID: "codex", workingDirectory: root.path, now: now)
            }.provisionedRoles![revRole]!

            do {
                _ = try await coordinator.provisionWorkflowRole(
                    run: run,
                    roleID: revRole,
                    spec: freshSpec,
                    record: record,
                    requireMutableRoomBeforeCreate: true,
                    onPaneCreated: { _, _, _ in }
                )
                Issue.record("Expected offline read-only Room cache to pause before creating tmux pane")
            } catch let error as AgentWorkflowError {
                #expect(error.localizedDescription.contains("offline"))
            }
            #expect(paneCreateCalls.value == 0)
            #expect(await forkCore.forkCalls == 0)

            // 3. D6: Disconnect AFTER pane creation records pendingBind and throws;
            //    reconnect binds cleanly into Room R (and refuses to steal if moved to another Room).
            let createdInstance = newAgentObs.instance(hostID: hostID, id: UUID())
            await #expect(throws: AgentWorkflowError.self) {
                try await coordinator.bindAutoCreatedAgentToRoom(roomID: roomID, instance: createdInstance)
            }
            #expect(coordinator.workspaceRoomStore.pendingBinds.contains {
                $0.roomID == roomID && $0.hostID == hostID && $0.paneID == newAgentPaneID
            })

            // Reconnect when another device moved the created Agent into `otherRoomID` -> refuses to steal!
            online.setValue(true)
            currentRooms.setValue([
                WorkspaceRoom(id: roomID, name: "CtrlX", members: [.init(hostID: hostID, paneID: memberPaneID)]),
                WorkspaceRoom(id: otherRoomID, name: "OtherRoom", members: [.init(hostID: hostID, paneID: newAgentPaneID)]),
            ])
            do {
                try await coordinator.bindAutoCreatedAgentToRoom(roomID: roomID, instance: createdInstance)
                Issue.record("Expected refusal to steal Agent already moved to OtherRoom")
            } catch let error as AgentWorkflowError {
                #expect(error.localizedDescription.contains("OtherRoom"))
            }
            #expect(currentRooms.value.first(where: { $0.id == otherRoomID })?.contains(agentID: createdInstance.agentID) == true)
            #expect(coordinator.workspaceRoomStore.pendingBinds.isEmpty)

            // Reconnect when ungrouped -> binds cleanly into `roomID` and clears pendingBind!
            currentRooms.setValue([
                WorkspaceRoom(id: roomID, name: "CtrlX", members: [.init(hostID: hostID, paneID: memberPaneID)]),
                WorkspaceRoom(id: otherRoomID, name: "OtherRoom", members: []),
            ])
            try await coordinator.bindAutoCreatedAgentToRoom(roomID: roomID, instance: createdInstance)
            #expect(currentRooms.value.first(where: { $0.id == roomID })?.contains(agentID: createdInstance.agentID) == true)
            #expect(coordinator.workspaceRoomStore.pendingBinds.isEmpty)

            // 4. Round 1 #4: Target Room deleted while storage stays online MUST fail BEFORE creating any tmux pane!
            currentRooms.setValue([
                WorkspaceRoom(id: otherRoomID, name: "OtherRoom", members: []),
            ])
            _ = await coordinator.workspaceRoomStore.refresh(forceFresh: true)
            #expect(coordinator.workspaceRoomStore.canMutate)
            let deletedRecord = try await store.update(runID: run.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: revRole, creationID: UUID(), pluginID: "codex", workingDirectory: root.path, now: now)
            }.provisionedRoles![revRole]!
            do {
                _ = try await coordinator.provisionWorkflowRole(
                    run: run,
                    roleID: revRole,
                    spec: freshSpec,
                    record: deletedRecord,
                    requireMutableRoomBeforeCreate: true,
                    onPaneCreated: { _, _, _ in }
                )
                Issue.record("Expected deleted Room to fail before creating tmux pane")
            } catch let error as AgentWorkflowError {
                #expect(error.localizedDescription.contains("no longer exists"))
            }
            #expect(paneCreateCalls.value == 0)

            // 5. Round 1 #4: Room goes offline during preparation (`verifyBeforeLaunch`) -> aborts before tmux create!
            currentRooms.setValue([
                WorkspaceRoom(id: roomID, name: "CtrlX", members: [.init(hostID: hostID, paneID: memberPaneID)]),
            ])
            _ = await coordinator.workspaceRoomStore.refresh(forceFresh: true)
            #expect(coordinator.workspaceRoomStore.canMutate)
            let midPrepRecord = try await store.update(runID: run.id) { execution in
                _ = try execution.beginProvisioningRole(roleID: revRole, creationID: UUID(), pluginID: "codex", workingDirectory: root.path, now: now)
            }.provisionedRoles![revRole]!
            let verifyCount = LockIsolated(0)
            do {
                _ = try await coordinator.provisionWorkflowRole(
                    run: run,
                    roleID: revRole,
                    spec: freshSpec,
                    record: midPrepRecord,
                    requireMutableRoomBeforeCreate: true,
                    verifyBeforeLaunch: {
                        let count = verifyCount.withValue { val -> Int in
                            val += 1
                            return val
                        }
                        if count >= 2 {
                            online.setValue(false)
                        }
                    },
                    onPaneCreated: { _, _, _ in }
                )
                Issue.record("Expected mid-preparation Room disconnect to fail before creating tmux pane")
            } catch let error as AgentWorkflowError {
                #expect(error.localizedDescription.contains("offline"))
            }
            #expect(paneCreateCalls.value == 0)
        }
    }

    @Test("Round 1 #3: CLI workflow.start with room_id rejects legacy remote Host lacking enhancements capability with 0 RPCs")
    @MainActor
    func cliStartWithRoomIDRejectsLegacyRemoteHostWithoutEnhancementsWithZeroRPCs() async throws {
        let hostID = UUID()
        let defID = UUID()
        let roomID = UUID()
        let rpcCount = LockIsolated(0)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 992, userID: 501) { pid in
            pid == 992 ? .init(processID: 992, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0) : nil
        })
        let authorizer = CLICallerAuthorizer(
            isOperatorCLIEnabled: { true },
            managedAgents: { ManagedAgentProcessSnapshot(agents: []) },
            confirmOperator: { _, _, _ in .approved }
        )
        let formatter = ISO8601DateFormatter()
        let request = JSONRPCRequest(
            id: "r1-3-start",
            method: "workflow.start",
            params: [
                "id": .string(defID.uuidString),
                "revision": .int(1),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(formatter.string(from: Date().addingTimeInterval(3_600))),
                "room_id": .string(roomID.uuidString),
            ]
        )
        let response = await WorkflowOperatorCLIService.handle(
            request,
            peer: peer,
            authorizer: authorizer,
            hostLabel: "Legacy Mac",
            resolveHostID: { hostID },
            perform: { _, _ in
                rpcCount.withValue { $0 += 1 }
                return AgentWorkflowResponse(hostID: hostID)
            },
            supportsRoomWorkflows: true,
            supportsWorkflowEnhancements: false
        )
        #expect(response.error?.code == "unsupported_on_remote_host")
        #expect(rpcCount.value == 0)
    }

    @Test
    @MainActor
    func operatorCLIWorkflowStartSupportsMaxRoundsRejectsConflictsAndGatesOlderRemoteHosts() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-cli-max-rounds-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostID = UUID(), roomID = UUID()
        let devObs = makeObservation(pid: 81, paneID: "%81", displayName: "Dev", directory: "/work/shared")
        let revObs = makeObservation(pluginID: "claude-code", pid: 82, paneID: "%82", displayName: "Rev", directory: "/work/shared")
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID, inputGate: .init())
        let catalog = try await store.reconcile([devObs, revObs])
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [devObs, revObs] },
            schedule: { _ in },
            now: { self.now }
        )
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })
        let operatorPeer = try #require(PluginIngressPeer.capture(peerPID: 999, userID: 501) { _ in
            .init(processID: 999, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0)
        })
        let feature = AgentWorkflowScenario.feature
        let bindings = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode([
            feature.leadRoleID.uuidString: catalog[0].target,
            feature.reviewerRoleID.uuidString: catalog[1].target,
        ]))
        let expiresAt = ISO8601DateFormatter().string(from: now.addingTimeInterval(3_600))

        // 1. Conflicting preset_options + top-level max_rounds / commit is rejected with 0 RPCs.
        let rpcCount = LockIsolated(0)
        for conflictParams: [String: JSONValue] in [
            [
                "id": .string(feature.presetID.uuidString),
                "revision": .int(AgentWorkflowScenario.currentVersion),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(expiresAt),
                "room_id": .string(roomID.uuidString),
                "preset_options": .object(["commit": .bool(true)]),
                "max_rounds": .int(5),
            ],
            [
                "id": .string(feature.presetID.uuidString),
                "revision": .int(AgentWorkflowScenario.currentVersion),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(expiresAt),
                "room_id": .string(roomID.uuidString),
                "preset_options": .object(["maximumRounds": .int(5)]),
                "commit": .bool(true),
            ],
            [
                "id": .string(feature.presetID.uuidString),
                "revision": .int(AgentWorkflowScenario.currentVersion),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(expiresAt),
                "room_id": .string(roomID.uuidString),
                "preset_options": .object(["max_rounds": .int(5)]),
            ],
        ] {
            let res = await WorkflowOperatorCLIService.handle(
                JSONRPCRequest(id: "conflict", method: "workflow.start", params: conflictParams),
                peer: operatorPeer,
                authorizer: authorizer,
                hostLabel: nil,
                resolveHostID: { hostID },
                perform: { _, _ in
                    rpcCount.withValue { $0 += 1 }
                    return AgentWorkflowResponse(hostID: hostID)
                }
            )
            #expect(!res.ok && res.error?.code == "invalid_params")
        }
        #expect(rpcCount.value == 0)

        // 2. Non-integer max_rounds (bool, double, string) rejected with 0 RPCs.
        for bad in [JSONValue.bool(true), .double(5.5), .string("5")] {
            let res = await WorkflowOperatorCLIService.handle(
                JSONRPCRequest(id: "bad-type", method: "workflow.start", params: [
                    "id": .string(feature.presetID.uuidString),
                    "revision": .int(AgentWorkflowScenario.currentVersion),
                    "request_id": .string(UUID().uuidString),
                    "expires_at": .string(expiresAt),
                    "room_id": .string(roomID.uuidString),
                    "max_rounds": bad,
                ]),
                peer: operatorPeer,
                authorizer: authorizer,
                hostLabel: nil,
                resolveHostID: { hostID },
                perform: { _, _ in
                    rpcCount.withValue { $0 += 1 }
                    return AgentWorkflowResponse(hostID: hostID)
                }
            )
            #expect(!res.ok && res.error?.code == "invalid_params")
        }
        #expect(rpcCount.value == 0)

        // 3. Older v3.1.69 remote Host (supportsWorkflowEnhancements: true, supportsPresetMaxRounds: false):
        //    - Custom max_rounds: 5 is rejected with unsupported_on_remote_host and 0 RPCs.
        //    - Explicit default max_rounds: 30 + commit: true succeeds, strips maximumRounds, and keeps commit: true!
        let oldHostBlocked = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "old-custom", method: "workflow.start", params: [
                "id": .string(feature.presetID.uuidString),
                "revision": .int(AgentWorkflowScenario.currentVersion),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(expiresAt),
                "room_id": .string(roomID.uuidString),
                "role_bindings": bindings,
                "max_rounds": .int(5),
            ]),
            peer: operatorPeer,
            authorizer: authorizer,
            hostLabel: "Old Mac",
            resolveHostID: { hostID },
            perform: { _, _ in
                rpcCount.withValue { $0 += 1 }
                return AgentWorkflowResponse(hostID: hostID)
            },
            supportsRoomWorkflows: true,
            supportsWorkflowEnhancements: true,
            supportsPresetMaxRounds: false
        )
        #expect(!oldHostBlocked.ok && oldHostBlocked.error?.code == "unsupported_on_remote_host")
        #expect(rpcCount.value == 0)

        let capturedOldHostPreset = LockIsolated<AgentWorkflowPresetOptions?>(nil)
        let oldHostDefaultCommit = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "old-default", method: "workflow.start", params: [
                "id": .string(feature.presetID.uuidString),
                "revision": .int(AgentWorkflowScenario.currentVersion),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(expiresAt),
                "room_id": .string(roomID.uuidString),
                "role_bindings": bindings,
                "commit": .bool(true),
                "max_rounds": .int(30),
            ]),
            peer: operatorPeer,
            authorizer: authorizer,
            hostLabel: "Old Mac",
            resolveHostID: { hostID },
            perform: { cmd, name in
                if case let .start(_, _, _, _, _, _, _, _, _, _, _, preset, _) = cmd.operation {
                    capturedOldHostPreset.setValue(preset)
                }
                return try await service.handle(cmd, operatorName: name)
            },
            supportsRoomWorkflows: true,
            supportsWorkflowEnhancements: true,
            supportsPresetMaxRounds: false
        )
        #expect(oldHostDefaultCommit.ok, "\(oldHostDefaultCommit.error?.message ?? "")")
        #expect(capturedOldHostPreset.value == AgentWorkflowPresetOptions(commit: true, maximumRounds: nil))
        let firstRun = try #require(try await store.snapshot().runs.first)
        #expect(firstRun.roundLimit == 30 && firstRun.definition.nodes.last?.name == "Commit")
        _ = try await store.update(runID: firstRun.id) { $0.end() }

        // 4. Updated Host accepts max_rounds: 6 -> run.roundLimit == 6, and next start without max_rounds restores 30.
        let customReqID = UUID()
        let customRes = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "new-custom", method: "workflow.start", params: [
                "id": .string(feature.presetID.uuidString),
                "revision": .int(AgentWorkflowScenario.currentVersion),
                "request_id": .string(customReqID.uuidString),
                "expires_at": .string(expiresAt),
                "room_id": .string(roomID.uuidString),
                "role_bindings": bindings,
                "max_rounds": .int(6),
            ]),
            peer: operatorPeer,
            authorizer: authorizer,
            hostLabel: nil,
            resolveHostID: { hostID },
            perform: { cmd, name in try await service.handle(cmd, operatorName: name) },
            supportsRoomWorkflows: true,
            supportsWorkflowEnhancements: true,
            supportsPresetMaxRounds: true
        )
        #expect(customRes.ok, "\(customRes.error?.message ?? "")")
        let customRun = try #require(try await store.snapshot().runs.first { $0.id == customReqID })
        #expect(customRun.roundLimit == 6)
        _ = try await store.update(runID: customRun.id) { $0.end() }

        // 5. CLIRemoteHostBridge forwards supportsPresetMaxRounds from SessionStateMessage (nil -> blocks custom with 0 commands).
        let remoteSends = LockIsolated(0)
        let oldRemoteState = SessionStateMessage(
            pairId: "pair-v3169",
            paneStates: [:],
            homeDirectory: "/Users/remote",
            agentWorkflowVersion: AgentWorkflowWire.version,
            workspaceIdentity: .init(hostID: hostID, serverID: "srv-remote"),
            supportsWorkflowDirectoryGuard: true,
            roomWorkflowProtocolVersion: AgentWorkflowWire.roomWorkflowVersion,
            supportsWorkflowEnhancements: true,
            supportsRequiredStartRoomID: true,
            supportsPresetMaxRounds: nil
        )
        let transport = CLIRemoteHostBridge.Transport(
            pairID: "pair-v3169",
            hostName: "Remote v3.1.69",
            state: oldRemoteState,
            hasReceivedState: { true },
            rooms: { [] },
            roomNamed: { _ in nil },
            windows: { [] },
            panes: { [] },
            paneState: { _ in nil },
            projects: { [] },
            sendCommand: { _, _, _ in
                remoteSends.withValue { $0 += 1 }
                return CommandResponseMessage(commandId: UUID(), success: true)
            },
            submitAgentResponse: { _, _, _, _ in true },
            revealRemotePane: { _ in }
        )
        let bridgedBlocked = await CLIRemoteHostBridge.handle(
            JSONRPCRequest(id: "bridge-1", method: "workflow.start", params: [
                "id": .string(feature.presetID.uuidString),
                "revision": .int(AgentWorkflowScenario.currentVersion),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(expiresAt),
                "room_id": .string(roomID.uuidString),
                "max_rounds": .int(5),
            ]),
            transport: transport,
            peer: operatorPeer,
            authorizer: authorizer
        )
        #expect(!bridgedBlocked.ok && bridgedBlocked.error?.code == "unsupported_on_remote_host")
        #expect(remoteSends.value == 0)
    }
}
