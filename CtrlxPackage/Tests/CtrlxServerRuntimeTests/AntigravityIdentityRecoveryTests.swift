import AntigravityPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Dependencies
import Foundation
import CtrlxServerWorkflowsTestSupport
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
struct AntigravityIdentityRecoveryTests {
    @Test("Idle Resume verifies and registers the new process without a Hook or replay", arguments: ["matching", "different", "missing", "save-failed"])
    func idleResume(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-registration-\(UUID())").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let presence = root.appendingPathComponent("gemini/antigravity-cli/presence")
        try FileManager.default.createDirectory(at: presence, withIntermediateDirectories: true)
        let expectedID = UUID().uuidString.lowercased()
        let nativeID = scenario == "different" ? UUID().uuidString.lowercased() : expectedID
        let fd = open(presence.appendingPathComponent(nativeID + ".lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        defer { close(fd) }
        if scenario != "missing" {
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        }
        let pid = String(getpid()), runtime = try #require(AgentSessionIdentityClient.processRuntimeID(String(getpid())))
        let storage = AgentSessionIdentityClient.diskBacked(stateRoot: root.appendingPathComponent("state"))
        let canSave = LockIsolated(scenario != "save-failed")
        var client = storage
        client.save = { identity in canSave.value ? await storage.save(identity) : false }
        var runner = ProcessRunner.previewValue
        runner.run = { executable, arguments, _, _ in
            let text: String
            if executable == "/bin/ps" {
                text = "100 1 zsh\n\(pid) 100 agy\n"
            } else if arguments.contains("list-panes") {
                text = "%5\(PaneInfo.fieldSeparator)100\(PaneInfo.fieldSeparator)/repo\n"
            } else {
                throw WorkspaceRecoveryError("Unexpected process request")
            }
            return .init(exitCode: 0, stdout: Data(text.utf8), stderr: Data())
        }
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[ProcessRunner.self] = runner
            $0[AgentSessionIdentityClient.self] = client
            $0[AntigravityProcessSessionClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].invocation = { actualPID, actualRuntime in
                #expect(actualPID == pid && actualRuntime == runtime)
                // Deliberately stale argv: only current native ownership selects the ID.
                return .init(executable: "/fixture/agy", arguments: ["--conversation", expectedID], configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": root.appendingPathComponent("gemini").path])
            }
        } operation: {
            let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
            let manager = MirrorWindowManager(settings: AppSettings(), tmuxService: tmux, paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()), editorSessionManager: EditorSessionManager())
            var snapshot = WorkspaceRecoveryTestFixture.snapshot()
            snapshot.sessions[0].windows[0].panes[0].runtimeID = "%5"
            let saved = snapshot.sessions[0].windows[0].panes[0]
            let workspace = WorkspacePaneIdentity(serverID: "new-server", sessionID: snapshot.sessions[0].id, windowID: snapshot.sessions[0].windows[0].id, paneID: saved.id)
            let pane = PaneState(paneId: "%5", sessionName: "project", tmuxWindowId: "@1", currentPath: "/repo", workspaceIdentity: workspace)
            manager.setPaneStatesForPreview([pane])
            var old = PaneState(paneId: "%157", sessionName: "project", tmuxWindowId: "@1", currentPath: "/repo", workspaceIdentity: workspace)
            old.agentSession = .init(paneId: "%157", pluginID: "antigravity")
            old.claudeSessionID = expectedID
            let oldSource = try #require(AgentForkSource(pane: old))
            #expect(await storage.save(.init(source: oldSource, processID: "99043", runtimeID: "old-incarnation")))
            snapshot.sessions[0].windows[0].panes[0].agent = .init(pluginID: "antigravity", sessionID: expectedID, projectPath: "/repo", configurationRoot: root.appendingPathComponent("gemini").path, usesDefaultConfiguration: false)
            let launch = WorkspaceRecoveryAgentLaunch(serverID: "new-server", runtimePaneID: "%5", kind: .resume)
            snapshot.recovery = .init(bootID: "new-boot", pendingAgentPaneIDs: [saved.id], agentLaunches: [saved.id: launch])
            let recovery = WorkspaceAgentRecovery(
                core: { _ in nil }, mode: { .layoutAndAgents },
                refresh: { await manager.refreshDetectedAgentSessions(processNamesByPlugin: ["antigravity": ["agy"]], refreshSnapshot: true) },
                version: { _ in nil }, directoryExists: { _ in true },
                inspect: { _ in .init(identity: saved.id, isDead: false, isPlaceholder: true, launchID: launch.id, source: await manager.registeredAgentSource(forPane: "%5")) },
                launch: { _, _, _, _ in Issue.record("An already running Resume must not be replayed") }
            )
            let result = WorkspaceTmuxRestoreResult(state: .init(serverID: "new-server", sessions: snapshot.sessions), failures: [], createdPaneIDs: [])
            let (updated, failures) = try await recovery.recover(snapshot, result: result, intent: .reconcile) { $0 }
            #expect(failures.isEmpty == (scenario == "matching"))
            #expect(updated.recovery?.pendingAgentPaneIDs.contains(saved.id) == (scenario != "matching"))
            let identity = await storage.load("%5")
            #expect(identity?.source.sessionID == (["matching", "different"].contains(scenario) ? nativeID : nil))
            if let identity {
                #expect(identity.processID == pid && identity.runtimeID == runtime)
                #expect(identity.source.workspaceIdentity == workspace)
                #expect(await storage.load("%157") == nil)
            }
            #expect(manager.paneStates["%5"]?.agentSession?.state == .idle)
            #expect(manager.paneStates["%5"]?.telemetry == nil)
            #expect(manager.paneStates["%5"]?.agentSession?.needsAttention == false)
            if scenario == "save-failed" {
                canSave.setValue(true)
                let (retried, errors) = try await recovery.recover(updated, result: result, intent: .reconcile) { $0 }
                #expect(errors.isEmpty && retried.recovery?.pendingAgentPaneIDs.isEmpty == true)
                #expect(await manager.registeredAgentSource(forPane: "%5")?.sessionID == expectedID)
            }
        }
    }

    @Test("Subagent SessionStart cannot hijack pane binding, retire parent conversation, or pause Workflow backgroundTurn while root /new still switches")
    func subagentSessionStartBlockedByLivePresence() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-agy-subagent-hijack-\(UUID())")
            .resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let presence = root.appendingPathComponent("gemini/antigravity-cli/presence")
        try FileManager.default.createDirectory(at: presence, withIntermediateDirectories: true)

        let parentID = UUID().uuidString.lowercased()
        let subagentID = UUID().uuidString.lowercased()
        let newRootID = UUID().uuidString.lowercased()
        var openFDs: [Int32] = []
        defer {
            for fd in openFDs {
                close(fd)
            }
        }
        func lock(_ id: String) throws -> Int32 {
            let fd = open(presence.appendingPathComponent(id + ".lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            try #require(fd >= 0)
            openFDs.append(fd)
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            return fd
        }
        let parentFD = try lock(parentID)

        let pid = String(getpid())
        let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
        let peer = try #require(PluginIngressPeerClient.liveValue.captureProcess(getpid()))
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let geminiRoot = root.appendingPathComponent("gemini").path

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { target in target == pid ? runtime : nil }
            $0[WorkspaceAgentProcessClient.self].invocation = { actualPID, actualRuntime in
                #expect(actualPID == pid && actualRuntime == runtime)
                return .init(
                    executable: "/usr/local/bin/agy",
                    arguments: ["--no-server"],
                    configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": geminiRoot],
                    version: "1.6.4"
                )
            }
            $0[AntigravityProcessSessionClient.self] = .liveValue
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n\(pid) 100 agy\n".utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    return .init(exitCode: 0, stdout: Data("%87\(PaneInfo.fieldSeparator)100\(PaneInfo.fieldSeparator)/repo\n".utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            let registry = PluginRegistry()
            registry.installCoreForTesting("antigravity", core: EchoPluginCore())
            coordinator.pluginRegistry = registry

            let pane = PaneState(
                paneId: "%87",
                sessionName: "ctrlx",
                tmuxWindowId: "@26",
                currentPath: "/repo",
                isActive: true,
                windowName: "ux dev",
                agentSession: .init(paneId: "%87", pluginID: "antigravity", state: .working, processRuntimeID: runtime),
                claudeSessionID: parentID,
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            await coordinator.windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: ["antigravity": ["agy"]],
                refreshSnapshot: true
            )

            // 1. Subagent SessionStart arrives while the process exclusively holds presence/<parentID>.lock.
            let subagentStart = PluginEvent(
                pluginID: "antigravity",
                sessionID: subagentID,
                tmuxPane: "%87",
                workflowBridgeVersion: 1,
                conversationStarted: true,
                sourceSequence: 10
            )
            let acceptedSubagent = await coordinator.withCurrentPluginEvent(subagentStart, peer: peer) {}
            #expect(acceptedSubagent == false)
            #expect(coordinator.windowManager.paneStates["%87"]?.claudeSessionID == parentID)

            // 2. Subsequent parent PreInvocation & Stop events are STILL accepted (parent was never retired).
            let parentWorking = PluginEvent(
                pluginID: "antigravity",
                sessionID: parentID,
                state: .working,
                tmuxPane: "%87",
                workflowBridgeVersion: 1,
                sourceSequence: 11
            )
            let acceptedParentWorking = await coordinator.withCurrentPluginEvent(parentWorking, peer: peer) {}
            #expect(acceptedParentWorking == true)

            let parentStop = PluginEvent(
                pluginID: "antigravity",
                sessionID: parentID,
                state: .doneWorking(summary: "Done"),
                tmuxPane: "%87",
                workflowBridgeVersion: 1,
                sourceSequence: 12
            )
            let acceptedParentStop = await coordinator.withCurrentPluginEvent(parentStop, peer: peer) {}
            #expect(acceptedParentStop == true)
            #expect(coordinator.windowManager.paneStates["%87"]?.claudeSessionID == parentID)

            // 3. Reconciling an active Workflow run holding a backgroundTurn for parentID stays running.
            let hostID = UUID()
            let now = Date()
            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflows/ledger.json"), hostID: hostID)
            let liveConversation = try #require(coordinator.windowManager.paneStates["%87"]?.claudeSessionID)
            let observation = AgentWorkflowObservation(
                pluginID: "antigravity",
                processID: getpid(),
                processRuntimeID: runtime,
                workspacePane: workspace,
                paneID: "%87",
                conversationID: liveConversation,
                displayName: "ctrlx · ux dev",
                workingDirectory: "/repo",
                capabilities: .init(maximumInputBytes: 256 * 1_024, mediaTypes: []),
                readiness: .ready
            )
            let instances = try await store.reconcile([observation])
            let instance = try #require(instances.first)
            let nodeID = UUID()
            let definition = AgentWorkflowDefinition(
                name: "ctrlx main feature",
                hostID: hostID,
                nodes: [.init(id: nodeID, name: "Define acceptance", agentInstanceID: instance.id, input: .init(text: "Define"), completion: .explicit)],
                edges: [],
                entryNodeID: nodeID
            )
            let savedDef = try await store.saveDefinition(definition, expectedRevision: nil)
            let started = try await store.start(
                definitionID: savedDef.id,
                expectedRevision: savedDef.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3600),
                initialInput: .init(text: "Optimize UI"),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            let transcriptPath = root.appendingPathComponent("transcript.jsonl").path
            let runningRun = try await store.update(runID: started.id) { execution in
                let prepared = try execution.prepareInvocation(nodeID: nodeID, now: now)
                try execution.beginWriting(invocationID: prepared.id, instance: instance, now: now)
                try execution.didWrite(invocationID: prepared.id)
                try execution.accept(invocationID: prepared.id, instance: instance, nativeTurnID: "step-0", transcriptPath: transcriptPath)
            }
            let runningInv = try #require(runningRun.invocations.first)
            let background = PluginWorkflowEvent(
                kind: .stopCandidate,
                nativeTurnID: "step-0",
                transcriptPath: transcriptPath,
                text: "Working on subagents",
                hasPendingWork: true
            )
            _ = try await store.recordCompletionEvidence(
                .init(runID: started.id, invocation: runningInv, instance: instance, candidate: background, hookStartedAt: now)
            )
            _ = try await store.reconcile([observation])
            let afterReconcile = try await store.snapshot().runs.first { $0.id == started.id }
            #expect(afterReconcile?.status == .running)
            #expect(afterReconcile?.issue == nil)
            #expect(afterReconcile?.invocations.first?.status == .running)

            // Sanity proof: if the pane observation HAD been hijacked to subagentID, reconcile pauses
            // with the exact reported "original background turn lost" issue.
            var hijackedObservation = observation
            hijackedObservation.conversationID = subagentID
            _ = try await store.reconcile([hijackedObservation])
            let afterHijack = try await store.snapshot().runs.first { $0.id == started.id }
            #expect(afterHijack?.status == .paused)
            #expect(afterHijack?.issue?.contains("original background turn lost") == true)

            // 4. Preserved working path: genuine /new switches lock from parentID to newRootID -> accepted!
            close(parentFD)
            openFDs.removeAll { $0 == parentFD }
            _ = try lock(newRootID)
            let rootSwitch = PluginEvent(
                pluginID: "antigravity",
                sessionID: newRootID,
                tmuxPane: "%87",
                workflowBridgeVersion: 1,
                conversationStarted: true,
                sourceSequence: 13
            )
            let acceptedSwitch = await coordinator.withCurrentPluginEvent(rootSwitch, peer: peer) {}
            #expect(acceptedSwitch == true)
            #expect(coordinator.windowManager.paneStates["%87"]?.claudeSessionID == newRootID)

            // 5. First-event-after-restart (nil conversationEvidence & nil claudeSessionID): subagent still blocked!
            let freshCoordinator = AppCoordinator(settings: settings)
            freshCoordinator.pluginRegistry = registry
            var freshPane = pane
            freshPane.claudeSessionID = nil
            freshCoordinator.windowManager.setPaneStatesForPreview([freshPane])
            await freshCoordinator.windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: ["antigravity": ["agy"]],
                refreshSnapshot: true
            )
            let acceptedFreshSubagent = await freshCoordinator.withCurrentPluginEvent(subagentStart, peer: peer) {}
            #expect(acceptedFreshSubagent == false)
            #expect(freshCoordinator.windowManager.paneStates["%87"]?.claudeSessionID == nil)
        }
    }

    @Test(
        "R1 & R3: Host rejects unverified SessionStart and blocks ordinary or precheck cross-conversation events while preserving explicit switches",
        arguments: ["unknown", "absent"]
    )
    func hostBlocksUnverifiedSessionStartAndOrdinarySwitch(presenceScenario: String) async throws {
        let convA = UUID().uuidString.lowercased()
        let convB = UUID().uuidString.lowercased()
        let convSub = UUID().uuidString.lowercased()
        let pid = String(getpid())
        let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
        let parts = runtime.split(separator: ":")
        let peer = try #require(PluginIngressPeer.capture(peerPID: getpid(), userID: getuid()) { target in
            guard target == getpid() else { return nil }
            return .init(
                processID: target,
                parentProcessID: 1,
                userID: getuid(),
                startSeconds: UInt64(parts[2]) ?? 1,
                startMicroseconds: UInt64(parts[3]) ?? 0
            )
        })
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let presenceState = LockIsolated<AntigravityLivePresenceState>(
            presenceScenario == "unknown" ? .unknown : .absent(configurationRoot: "/fixture/.gemini")
        )

        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { target in target == pid ? runtime : nil }
            $0[AntigravityProcessSessionClient.self].livePresence = { _, _ in presenceState.value }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n\(pid) 100 agy\n".utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    return .init(exitCode: 0, stdout: Data("%87\(PaneInfo.fieldSeparator)100\(PaneInfo.fieldSeparator)/repo\n".utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            let registry = PluginRegistry()
            registry.installCoreForTesting("antigravity", core: EchoPluginCore())
            coordinator.pluginRegistry = registry

            let boundPane = PaneState(
                paneId: "%87",
                sessionName: "ctrlx",
                tmuxWindowId: "@26",
                currentPath: "/repo",
                isActive: true,
                windowName: "ux dev",
                agentSession: .init(paneId: "%87", pluginID: "antigravity", state: .working, processRuntimeID: runtime),
                claudeSessionID: convA,
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([boundPane])
            await coordinator.windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: ["antigravity": ["agy"]],
                refreshSnapshot: true
            )

            // R1: Unverified (.unknown / .absent) SessionStart cannot hijack bound pane or retire convA.
            let subStart = PluginEvent(
                pluginID: "antigravity",
                sessionID: convSub,
                tmuxPane: "%87",
                workflowBridgeVersion: 1,
                conversationStarted: true,
                sourceSequence: 10
            )
            #expect(await coordinator.withCurrentPluginEvent(subStart, peer: peer) {} == false)
            #expect(coordinator.windowManager.paneStates["%87"]?.claudeSessionID == convA)

            // R1 & R3: On an unbound pane (Host restart), unverified (.unknown / .absent)
            // SessionStart, ordinary PreToolUse, read-only prechecks, and historical Stop
            // MUST NOT claim the pane.
            let unboundCoordinator = AppCoordinator(settings: settings)
            unboundCoordinator.pluginRegistry = registry
            var unboundPane = boundPane
            unboundPane.claudeSessionID = nil
            unboundCoordinator.windowManager.setPaneStatesForPreview([unboundPane])
            await unboundCoordinator.windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: ["antigravity": ["agy"]],
                refreshSnapshot: true
            )
            let unboundOrdinaryTool = PluginEvent(
                pluginID: "antigravity",
                sessionID: convA,
                state: .awaitingPermission(.init(title: "Run", description: "cmd", isAutoApprovable: true), requestID: "req-unbound"),
                tmuxPane: "%87",
                workflowBridgeVersion: 1,
                sourceSequence: 10
            )
            let unboundHistoricalStop = PluginEvent(
                pluginID: "antigravity",
                sessionID: convA,
                state: .doneWorking(summary: "Historical A"),
                tmuxPane: "%87",
                workflowBridgeVersion: 1,
                sourceSequence: 11
            )
            #expect(await unboundCoordinator.withCurrentPluginEvent(subStart, peer: peer) {} == false)
            #expect(await unboundCoordinator.withCurrentPluginEvent(unboundOrdinaryTool, peer: peer, recordSequence: false) {} == false)
            #expect(await unboundCoordinator.withCurrentPluginEvent(unboundOrdinaryTool, peer: peer, recordSequence: true) {} == false)
            #expect(await unboundCoordinator.withCurrentPluginEvent(unboundHistoricalStop, peer: peer, recordSequence: true) {} == false)
            #expect(unboundCoordinator.windowManager.paneStates["%87"]?.claudeSessionID == nil)

            // R3: Even with a verified live presence lock on convB, a read-only precheck
            // (recordSequence: false) cannot claim an unbound pane; a real non-precheck
            // verified event binds convB, after which same-session precheck succeeds.
            presenceState.setValue(.verified(convB, configurationRoot: "/fixture/.gemini"))
            let ordinaryTool = PluginEvent(
                pluginID: "antigravity",
                sessionID: convB,
                state: .awaitingPermission(.init(title: "Run", description: "cmd", isAutoApprovable: true), requestID: "req-1"),
                tmuxPane: "%87",
                workflowBridgeVersion: 1,
                sourceSequence: 11
            )
            let ordinaryStop = PluginEvent(
                pluginID: "antigravity",
                sessionID: convB,
                state: .doneWorking(summary: "B reply"),
                tmuxPane: "%87",
                workflowBridgeVersion: 1,
                sourceSequence: 12
            )
            #expect(await unboundCoordinator.withCurrentPluginEvent(ordinaryTool, peer: peer, recordSequence: false) {} == false)
            #expect(unboundCoordinator.windowManager.paneStates["%87"]?.claudeSessionID == nil)
            #expect(await unboundCoordinator.withCurrentPluginEvent(ordinaryTool, peer: peer, recordSequence: true) {} == true)
            #expect(unboundCoordinator.windowManager.paneStates["%87"]?.claudeSessionID == convB)
            let nextSameSessionTool = PluginEvent(
                pluginID: "antigravity",
                sessionID: convB,
                state: .awaitingPermission(.init(title: "Run", description: "cmd2", isAutoApprovable: true), requestID: "req-2"),
                tmuxPane: "%87",
                workflowBridgeVersion: 1,
                sourceSequence: 12
            )
            #expect(await unboundCoordinator.withCurrentPluginEvent(nextSameSessionTool, peer: peer, recordSequence: false) {} == true)

            // R3: Process already switched presence lock to convB, while pane is still on convA.
            // Ordinary PreToolUse, ordinary Stop, and read-only precheck (recordSequence: false) MUST NOT switch convA -> convB.
            #expect(await coordinator.withCurrentPluginEvent(ordinaryTool, peer: peer, recordSequence: false) {} == false)
            #expect(coordinator.windowManager.paneStates["%87"]?.claudeSessionID == convA)
            #expect(await coordinator.withCurrentPluginEvent(ordinaryTool, peer: peer, recordSequence: true) {} == false)
            #expect(coordinator.windowManager.paneStates["%87"]?.claudeSessionID == convA)
            #expect(await coordinator.withCurrentPluginEvent(ordinaryStop, peer: peer, recordSequence: true) {} == false)
            #expect(coordinator.windowManager.paneStates["%87"]?.claudeSessionID == convA)

            // Preserved working path: explicit verified SessionStart (or .submitted) cleanly switches convA -> convB.
            let explicitSwitch: PluginEvent = if presenceScenario == "unknown" {
                PluginEvent(
                    pluginID: "antigravity",
                    sessionID: convB,
                    tmuxPane: "%87",
                    workflowBridgeVersion: 1,
                    conversationStarted: true,
                    sourceSequence: 13
                )
            } else {
                PluginEvent(
                    pluginID: "antigravity",
                    sessionID: convB,
                    state: .working,
                    tmuxPane: "%87",
                    workflow: .init(kind: .submitted, nativeTurnID: "step-0", transcriptPath: "/fixture/transcript.jsonl", text: "New task"),
                    workflowBridgeVersion: 1,
                    sourceSequence: 13
                )
            }
            #expect(await coordinator.withCurrentPluginEvent(explicitSwitch, peer: peer, recordSequence: true) {} == true)
            #expect(coordinator.windowManager.paneStates["%87"]?.claudeSessionID == convB)
        }
    }

    @Test("R4: Historical top-level Stop reaches PluginEventDispatcher workflow sink after switching to B without updating B live pane state")
    func historicalTopLevelStopDispatchesToWorkflowSinkWithoutMutatingActivePaneB() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-agy-r4-dispatch-\(UUID())")
            .resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let geminiRoot = root.appendingPathComponent("gemini")
        let cliDir = geminiRoot.appendingPathComponent("antigravity-cli")
        let presenceDir = cliDir.appendingPathComponent("presence")
        let convA = UUID().uuidString.lowercased()
        let convB = UUID().uuidString.lowercased()
        let artifactA = cliDir.appendingPathComponent("brain/\(convA)")
        let artifactB = cliDir.appendingPathComponent("brain/\(convB)")
        try FileManager.default.createDirectory(at: presenceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: artifactA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: artifactB, withIntermediateDirectories: true)

        // Lock live presence to B (simulating process already switched A -> B).
        let lockFD = open(presenceDir.appendingPathComponent(convB + ".lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(lockFD >= 0)
        defer { close(lockFD) }
        try #require(flock(lockFD, LOCK_EX | LOCK_NB) == 0)

        let pid = String(getpid())
        let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
        let parts = runtime.split(separator: ":")
        let peer = try #require(PluginIngressPeer.capture(peerPID: getpid(), userID: getuid()) { target in
            guard target == getpid() else { return nil }
            return .init(
                processID: target,
                parentProcessID: 1,
                userID: getuid(),
                startSeconds: UInt64(parts[2]) ?? 1,
                startMicroseconds: UInt64(parts[3]) ?? 0
            )
        })
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let originB = PluginEventOrigin(
            pluginID: "antigravity",
            paneID: "%87",
            workspacePane: workspace,
            conversationID: convB,
            processID: pid,
            runtimeID: runtime
        )
        let invocation = AgentResumeInvocation(
            executable: "/usr/local/bin/agy",
            arguments: ["--no-server"],
            configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": geminiRoot.path],
            version: "1.6.4"
        )

        actor StaticOriginHost: PluginHost {
            let origin: PluginEventOrigin
            let invocation: AgentResumeInvocation
            init(origin: PluginEventOrigin, invocation: AgentResumeInvocation) {
                self.origin = origin
                self.invocation = invocation
            }
            func eventOrigin(paneID _: String) async -> PluginEventOrigin? { origin }
            func processInvocation(matching _: PluginEventOrigin) async -> AgentResumeInvocation? { invocation }
            func setProjects(_: [AgentProject]) async { }
            func emit(_: PluginEvent) async { }
            func sendText(sessionID _: String, _: String) async { }
            func sendKeys(sessionID _: String, _: [PluginTmuxKey]) async { }
            func sendPermissionKeys(sessionID _: String, _: [PluginTmuxKey]) async -> Bool { false }
            func terminalSnapshot(paneID _: String) async -> [String]? { nil }
            func agentPanes() async -> [String] { [] }
            func log(_: LogLine) async { }
        }

        actor ReplayStopSidecar: PluginCore {
            static let pluginID = "antigravity"
            func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
            func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
                let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
                let id = payload?["conversationId"] as? String ?? "unknown"
                let reason = payload?["terminationReason"] as? String ?? "NO_TOOL_CALL"
                let kind: PluginWorkflowEvent.Kind = reason == "ERROR" ? .failed : .stopCandidate
                return PluginEvent(
                    pluginID: "antigravity",
                    sessionID: id,
                    state: .doneWorking(summary: "A finished (\(reason))"),
                    notification: .init(title: "Antigravity CLI", body: "A finished", kind: .replyEnded),
                    tmuxPane: frame.tmuxPane,
                    workflow: .init(kind: kind, nativeTurnID: "step-0", transcriptPath: "/fixture/\(id)/transcript.jsonl", text: "A finished (\(reason))"),
                    workflowBridgeVersion: 1,
                    sourceSequence: payload?["sourceSequence"] as? UInt64
                )
            }
            func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
            func refreshProjects() async { }
            func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
            func install(configRoot _: String?) async throws -> InstallResult { .alreadyInstalled }
            func uninstall(configRoot _: String?) async throws { }
            func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "test") }
            func applySettings(_: Data) async -> SettingsResult { .applied }
            func shutdown() async { }
        }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { target in target == pid ? runtime : nil }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in invocation }
            $0[AntigravityProcessSessionClient.self] = .liveValue
            $0[AntigravityLSEndpointDiscoveryClient.self] = .liveValue
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n\(pid) 100 agy\n".utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    return .init(exitCode: 0, stdout: Data("%87\(PaneInfo.fieldSeparator)100\(PaneInfo.fieldSeparator)/repo\n".utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            let registry = PluginRegistry()
            let core = AntigravityPluginCore(sidecar: ReplayStopSidecar())
            try await core.initialize(
                .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: Data(), marketplaceSource: root),
                host: StaticOriginHost(origin: originB, invocation: invocation)
            )
            defer { Task { await core.shutdown() } }
            registry.installCoreForTesting("antigravity", core: core)
            coordinator.pluginRegistry = registry

            let paneB = PaneState(
                paneId: "%87",
                sessionName: "ctrlx",
                tmuxWindowId: "@26",
                currentPath: "/repo",
                isActive: true,
                windowName: "ux dev",
                agentSession: .init(paneId: "%87", pluginID: "antigravity", state: .working, processRuntimeID: runtime),
                claudeSessionID: convB,
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([paneB])
            await coordinator.windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: ["antigravity": ["agy"]],
                refreshSnapshot: true
            )

            let workflowEvents = LockIsolated<[PluginEvent]>([])
            let stateUpdates = LockIsolated<[String]>([])
            let dispatcher = PluginEventDispatcher(
                onState: { _, sessionID, _, _, _, _ in
                    stateUpdates.withValue { $0.append(sessionID) }
                },
                onWorkflow: { event, _ in
                    workflowEvents.withValue { $0.append(event) }
                },
                withCurrentEvent: { event, ingressPeer, recordSequence, operation in
                    await coordinator.withCurrentPluginEvent(event, peer: ingressPeer, recordSequence: recordSequence, operation: operation)
                }
            )

            let delayedSuccessA = try IngressFrame(
                pluginID: "antigravity",
                context: ["TMUX_PANE": "%87"],
                payload: JSONSerialization.data(withJSONObject: [
                    "hookEventName": "Stop",
                    "conversationId": convA,
                    "artifactDirectoryPath": artifactA.path,
                    "nativeTurnID": "step-0",
                    "fullyIdle": true,
                    "terminationReason": "NO_TOOL_CALL",
                    "sourceSequence": 20,
                ])
            )
            let delayedFailedA = try IngressFrame(
                pluginID: "antigravity",
                context: ["TMUX_PANE": "%87"],
                payload: JSONSerialization.data(withJSONObject: [
                    "hookEventName": "Stop",
                    "conversationId": convA,
                    "artifactDirectoryPath": artifactA.path,
                    "nativeTurnID": "step-0",
                    "fullyIdle": true,
                    "terminationReason": "ERROR",
                    "sourceSequence": 21,
                ])
            )

            try await PluginIngressPeer.$current.withValue(peer) {
                #expect(await core.deferIngress(delayedSuccessA) { event in
                    await dispatcher.dispatch(event, ingressPeer: peer)
                } == true)
                for _ in 0..<50 where workflowEvents.value.isEmpty {
                    try await Task.sleep(for: .milliseconds(20))
                }
                if let directErr = await core.handleIngress(delayedFailedA) {
                    await dispatcher.dispatch(directErr, ingressPeer: peer)
                }
            }

            let captured = workflowEvents.value
            #expect(captured.count == 2)
            #expect(captured.map(\.sessionID) == [convA, convA])
            #expect(captured.map { $0.workflow?.kind } == [.stopCandidate, .failed])
            #expect(captured.allSatisfy { $0.state == nil })
            #expect(stateUpdates.value.isEmpty)
            #expect(coordinator.windowManager.paneStates["%87"]?.claudeSessionID == convB)
            #expect(coordinator.windowManager.paneStates["%87"]?.agentSession?.state == .working)
        }
    }
}
