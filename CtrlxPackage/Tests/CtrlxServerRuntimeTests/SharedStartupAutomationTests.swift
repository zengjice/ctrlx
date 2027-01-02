import AntigravityPluginCore
import CodexPluginCore
import ConcurrencyExtras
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

@MainActor
struct SharedStartupAutomationTests {
    private func hookReviewScreen() -> AgentWorkflowTerminalCapture {
        let ansi = """
          Hooks need review
          2 hooks are new or changed. Hooks can run outside the sandbox after you trust them.
        › 1. Review hooks
          2. Trust all and continue
          3. Continue without trusting (hooks won't run)
          enter confirm · esc skip
        """
        return .init(
            ansi: ansi + String(repeating: "\n", count: 20),
            width: 120,
            height: 26,
            cursorX: 0,
            cursorY: 10,
            cursorVisible: false,
            bracketedPaste: true,
            inCopyMode: false,
            foregroundCommand: "codex"
        )
    }

    private func codexAsciiTrustScreen(_ directory: String) -> AgentWorkflowTerminalCapture {
        let ansi = """
          Folder access
          \(directory)

          Trust this folder? Codex can read, edit, and run files here, subject to your permission settings. Folder settings can run code automatically, even without a model request. Continue only if you trust these files. Your trust decision will be saved.

        › 1. Trust and continue
          2. Back to Agent Command Center

          enter continue · esc back · ^c quit
        """
        return .init(
            ansi: ansi + String(repeating: "\n", count: 30),
            width: 120,
            height: 36,
            cursorX: 1,
            cursorY: 20,
            cursorVisible: false,
            bracketedPaste: true,
            inCopyMode: false,
            foregroundCommand: "codex"
        )
    }

    // MARK: - AC2 & D4: Workspace Recovery shared startup prompt automation

    @Test("Workspace recovery arms shared prompt launch only for Agent resumes, never for shell recovery or failed respawn")
    func workspaceRecoveryLaunchArmsPromptMonitorSelectively() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-wr-prompt-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = UUID()
        let windowID = UUID()
        let paneUUID = UUID()
        let conversationID = UUID().uuidString
        let workspace = WorkspacePaneIdentity(serverID: "new-server", sessionID: sessionID, windowID: windowID, paneID: paneUUID)
        let descriptor = AgentResumeDescriptor(
            pluginID: "codex",
            sessionID: conversationID,
            projectPath: root.path,
            configurationRoot: root.path,
            usesDefaultConfiguration: false,
            executable: "/bin/codex",
            cliVersion: "codex-cli 0.180.1",
            arguments: ["--no-daemon"]
        )
        let pane = WorkspaceRecoveryPane(id: paneUUID, runtimeID: "%9", directory: root.path, agent: descriptor)
        let launchCommand = AgentForkLaunch(command: LaunchCommand(command: "/bin/codex", args: ["resume", conversationID, "-C", root.path, "--no-daemon"]))
        let context = WorkspaceRecoveryAgentLaunchContext(workspace: workspace, descriptor: descriptor, sessionOrbieHostID: nil)

        for scenario in ["resume-success", "resume-dir-mismatch", "shell-with-stale-agent", "respawn-rejected"] {
            let preparedContexts = LockIsolated<[TmuxService.AgentPromptLaunchContext]>([])
            let startedLaunches = LockIsolated<[(WorkspacePaneIdentity, String, String?, Bool)]>([])
            let gate = AgentWorkflowInputGate()
            let record = WorkspaceRecoveryAgentLaunch(
                serverID: "new-server",
                runtimePaneID: pane.runtimeID,
                kind: scenario == "shell-with-stale-agent" ? .shell : .resume
            )
            let effectiveContext: WorkspaceRecoveryAgentLaunchContext? = switch scenario {
            case "shell-with-stale-agent":
                nil
            case "resume-dir-mismatch":
                WorkspaceRecoveryAgentLaunchContext(
                    workspace: workspace,
                    descriptor: AgentResumeDescriptor(
                        pluginID: "codex",
                        sessionID: conversationID,
                        projectPath: root.path + "/other",
                        configurationRoot: root.path,
                        usesDefaultConfiguration: false,
                        executable: "/bin/codex",
                        cliVersion: "codex-cli 0.180.1",
                        arguments: []
                    ),
                    sessionOrbieHostID: nil
                )
            default:
                context
            }

            let tmux = TmuxService(tmuxPath: "/fixture/tmux")
            tmux.workflowInputGate = gate
            tmux.preparePromptFolderTrust = { ctx, ws, pid in
                preparedContexts.withValue { $0.append(ctx) }
                return await OrbieResumeFolderTrust.prepareLaunch(
                    pluginID: ctx.pluginID,
                    mode: ctx.mode,
                    directory: ctx.directory,
                    workspace: ws,
                    paneID: pid
                )
            }
            tmux.onAgentPromptLaunch = { ws, dir, _, _, pluginID, trust in
                startedLaunches.withValue { $0.append((ws, dir, pluginID, trust != nil)) }
            }

            do {
                try await withDependencies {
                    $0[WorkspaceRecoverySystem.self].directoryExists = { _ in true }
                    $0[RoomDirectoryClient.self].folderTrustIdentity = { _ in .init(device: 1, inode: 42) }
                    $0[ProcessRunner.self].run = { _, _, _, _ in
                        let stdout = scenario == "respawn-rejected" ? "recovery-target-changed" : record.id.uuidString
                        return ProcessResult(exitCode: 0, stdout: Data(stdout.utf8), stderr: Data())
                    }
                    $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                        ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                } operation: {
                    try await tmux.launchWorkspaceAgent(
                        runtimeID: pane.runtimeID,
                        pane: pane,
                        record: record,
                        command: scenario == "shell-with-stale-agent" ? nil : launchCommand,
                        launchContext: effectiveContext
                    )
                }
                #expect(scenario != "respawn-rejected")
            } catch {
                #expect(scenario == "respawn-rejected")
            }

            switch scenario {
            case "resume-success":
                #expect(preparedContexts.value.count == 1)
                #expect(preparedContexts.value.first?.mode == .resume(conversationID: conversationID))
                #expect(startedLaunches.value.count == 1)
                #expect(startedLaunches.value.first?.0 == workspace)
                #expect(startedLaunches.value.first?.1 == root.path)
                #expect(startedLaunches.value.first?.2 == "codex")
                #expect(startedLaunches.value.first?.3 == true)
            case "resume-dir-mismatch":
                // Directory mismatch leaves `.trustFolder` unarmed while keeping non-trust prompts.
                #expect(preparedContexts.value.isEmpty)
                #expect(startedLaunches.value.count == 1)
                #expect(startedLaunches.value.first?.3 == false)
            case "shell-with-stale-agent":
                #expect(preparedContexts.value.isEmpty)
                #expect(startedLaunches.value.isEmpty)
            case "respawn-rejected":
                #expect(startedLaunches.value.isEmpty)
            default:
                Issue.record("Unexpected scenario")
            }
        }
    }

    @Test("WorkspaceAgentRecovery passes final history-recovered descriptor into launchContext (D4) and nil for Use Shell")
    func workspaceAgentRecoveryPassesResolvedDescriptorFromHistory() async throws {
        let sessionID = UUID()
        let windowID = UUID()
        let paneID = UUID()
        let orbieHostID = UUID()
        let recoveredSessionID = UUID().uuidString
        let pane = WorkspaceRecoveryPane(
            id: paneID,
            runtimeID: "%5",
            directory: "/Users/dev/project",
            agent: nil,
            unavailableAgentReason: "The old CLI was removed."
        )
        let window = WorkspaceRecoveryWindow(
            id: windowID, runtimeID: "@1", index: 0, name: "Agent",
            selectedPaneID: paneID, layout: .pane(paneID, width: 120, height: 40),
            panes: [pane]
        )
        let session = WorkspaceRecoverySession(id: sessionID, runtimeID: "$1", name: "Orbie", windows: [window], orbieHostID: orbieHostID)
        var snapshot = WorkspaceRecoverySnapshot(hostID: orbieHostID, bootID: "boot", serverID: "cold-server", sessions: [session])
        snapshot.recovery = WorkspaceRecoveryAttempt(bootID: "boot", pendingAgentPaneIDs: [paneID])
        let result = WorkspaceTmuxRestoreResult(state: .init(serverID: "cold-server", sessions: [session]), failures: [], createdPaneIDs: [])

        let capturedContexts = LockIsolated<[WorkspaceRecoveryAgentLaunchContext?]>([])
        let codex = CodexPluginCore()
        try await withDependencies {
            $0[AgentForkHistoryClient.self].root = { _, roots, _ in try #require(roots.first) }
            $0[AgentResumeExecutableClient.self].resolve = { _, _ in "/fixture/codex" }
        } operation: {
            let recovery = WorkspaceAgentRecovery(
                core: { $0 == "codex" ? codex : nil },
                mode: { .layoutOnly },
                refresh: { },
                version: { _ in "codex-cli 0.180.1" },
                directoryExists: { _ in true },
                inspect: { _ in .init(identity: paneID, isDead: true, isPlaceholder: true, launchID: nil, source: nil) },
                recoverySource: { _, _, _ in
                    AgentForkSource(pane: PaneState(
                        paneId: "%5",
                        sessionName: "Orbie",
                        tmuxWindowId: "@1",
                        currentPath: "/Users/dev/project",
                        agentSession: .init(paneId: "%5", pluginID: "codex"),
                        claudeSessionID: recoveredSessionID
                    ))
                },
                launchWithContext: { _, _, _, _, ctx in
                    capturedContexts.withValue { $0.append(ctx) }
                }
            )
            // Even though original `pane.agent` was nil, explicit Resume recovers from history and passes resolved descriptor.
            _ = try await recovery.recover(snapshot, result: result, intent: .resume(paneID), save: { $0 })
            #expect(capturedContexts.value.count == 1)
            let resolved = try #require(capturedContexts.value.first ?? nil)
            #expect(resolved.descriptor.sessionID == recoveredSessionID)
            #expect(resolved.descriptor.pluginID == "codex")
            #expect(resolved.workspace == WorkspacePaneIdentity(serverID: "cold-server", sessionID: sessionID, windowID: windowID, paneID: paneID))
            #expect(resolved.sessionOrbieHostID == orbieHostID)

            // Use Shell passes nil launchContext even if a descriptor exists on the pane.
            var snapshotWithAgent = snapshot
            snapshotWithAgent.sessions[0].windows[0].panes[0].agent = resolved.descriptor
            _ = try await recovery.recover(snapshotWithAgent, result: result, intent: .useShell(paneID), save: { $0 })
            #expect(capturedContexts.value.count == 2)
            #expect(capturedContexts.value[1] == nil)
        }
    }

    @Test("Cold-start Orbie workspace recovery verifies persisted identity across new serverID and never degrades on missing proof (D4)")
    func coldStartOrbieWorkspaceRecoveryProofAndNoDegradation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-orbie-wr-\(UUID())")
        let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
        try FileManager.default.createDirectory(at: paths.ctrlxRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let store = OrbieStore(paths: paths, hostID: hostID)
        let orbieDir = try await store.prepareDirectory()
        let sessionID = UUID()
        let windowID = UUID()
        let paneID = UUID()
        let conversationID = UUID().uuidString

        let oldPane = WorkspacePaneIdentity(serverID: "old-server", sessionID: sessionID, windowID: windowID, paneID: paneID)
        let newPane = WorkspacePaneIdentity(serverID: "cold-new-server", sessionID: sessionID, windowID: windowID, paneID: paneID)
        // Global isSamePane contract stays strictly bound to matching serverID.
        #expect(!oldPane.isSamePane(as: newPane))

        var record = OrbieRecord(hostID: hostID)
        record.enabled = true
        record.creation = .init(id: UUID(), pluginID: "codex", providerID: nil, directory: orbieDir, pane: oldPane)
        record.binding = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 100, processRuntimeID: "old-runtime",
            workspacePane: oldPane, paneID: "%1", conversationID: conversationID,
            displayName: "Orbie", workingDirectory: orbieDir, capabilities: nil, readiness: .ready
        )
        try await store.save(record)

        let descriptor = AgentResumeDescriptor(
            pluginID: "codex", sessionID: conversationID, projectPath: orbieDir,
            configurationRoot: root.path, usesDefaultConfiguration: false,
            executable: "/bin/codex", cliVersion: "codex-cli 0.180.1", arguments: []
        )
        let launchRecord = WorkspaceRecoveryAgentLaunch(serverID: "cold-new-server", runtimePaneID: "%9", kind: .resume)
        let liveBinding = try #require(AgentProcessBinding(
            paneID: "%9",
            workspacePane: newPane,
            detected: .init(path: orbieDir, pluginID: "codex", processIDs: ["200"]),
            runtimeID: { _ in "new-runtime" }
        ))

        try await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            // Valid cold-start Orbie proof succeeds and authorizes the new process.
            let validTrust = try await OrbieResumeFolderTrust.prepareWorkspaceRecoveryOrbie(
                workspace: newPane,
                runtimeID: "%9",
                directory: orbieDir,
                descriptor: descriptor,
                record: launchRecord,
                sessionOrbieHostID: hostID,
                hostID: hostID,
                store: store,
                currentRecord: { record },
                checkLaunchOption: { true }
            )
            let unwrapped = try #require(validTrust)
            #expect(try await unwrapped.authorize(liveBinding))
            try unwrapped.checkWrite(liveBinding)

            // Missing orbieHostID, disabled role, mismatched paneID, or mismatched launch option all fail closed.
            let missingSessionOwner = try await OrbieResumeFolderTrust.prepareWorkspaceRecoveryOrbie(
                workspace: newPane, runtimeID: "%9", directory: orbieDir, descriptor: descriptor,
                record: launchRecord, sessionOrbieHostID: nil, hostID: hostID, store: store,
                currentRecord: { record }, checkLaunchOption: { true }
            )
            #expect(missingSessionOwner == nil)

            var disabled = record
            disabled.enabled = false
            try await store.save(disabled)
            let disabledTrust = try await OrbieResumeFolderTrust.prepareWorkspaceRecoveryOrbie(
                workspace: newPane, runtimeID: "%9", directory: orbieDir, descriptor: descriptor,
                record: launchRecord, sessionOrbieHostID: hostID, hostID: hostID, store: store,
                currentRecord: { disabled }, checkLaunchOption: { true }
            )
            #expect(disabledTrust == nil)
            // Re-check against existing trust handle also revokes when role is disabled.
            #expect(try await !unwrapped.authorize(liveBinding))

            // Target detection still identifies Orbie path so caller never falls back to ordinary folder trust.
            #expect(OrbieResumeFolderTrust.isOrbieWorkspaceRecoveryTarget(
                workspace: newPane,
                directory: orbieDir,
                paths: paths,
                liveRecord: nil,
                savedRecord: disabled
            ))

            // R9: A sibling Orbiter sharing the Orbie tmux session (`sessionOrbieHostID == hostID`)
            // with its own project directory and pane UUID is NOT misclassified as main Orbie,
            // so it receives ordinary project folder trust during Workspace Recovery.
            let orbiterDir = root.appendingPathComponent("orbiter-project").path
            try FileManager.default.createDirectory(atPath: orbiterDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let orbiterPane = WorkspacePaneIdentity(serverID: "cold-new-server", sessionID: sessionID, windowID: UUID(), paneID: UUID())
            #expect(!OrbieResumeFolderTrust.isOrbieWorkspaceRecoveryTarget(
                workspace: orbiterPane,
                directory: orbiterDir,
                paths: paths,
                liveRecord: record,
                savedRecord: disabled
            ))
            let orbiterTrust = await OrbieResumeFolderTrust.prepareLaunch(
                pluginID: "codex",
                mode: .resume(conversationID: UUID().uuidString),
                directory: orbiterDir,
                workspace: orbiterPane,
                paneID: "%12"
            )
            #expect(orbiterTrust != nil)
        }
    }

    // MARK: - AC3 & D5: Unified `.skipHookReview` & dedup + logoutBeforeResume

    @Test("AgentPromptMonitor handles Codex startup hook review once, respects bypass check, and deduplicates with OSC fast path (AC3, D5)")
    func unifiedHookReviewPollingAndOSCDeduplication() async throws {
        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let gate = AgentWorkflowInputGate()
        let claim = gate.claim(paneID: "%7")
        let screen = hookReviewScreen()
        let binding = try #require(AgentProcessBinding(
            paneID: "%7", workspacePane: workspace,
            detected: .init(path: "/Users/dev/project", pluginID: "codex", processIDs: ["500"]),
            runtimeID: { _ in "501:500:100:0" }
        ))
        let skipped = LockIsolated<[String: String]>([:])
        let sentActions = LockIsolated<[AgentPromptAction]>([])
        let bypassActive = LockIsolated(true)

        let authorizeHook: AgentPromptAction.AuthorizeHookReview = { candidate in
            guard
                candidate.pluginID == "codex",
                bypassActive.value,
                skipped.value[candidate.paneID] != candidate.runtimeID else { return nil }
            return .init(
                checkWrite: { },
                markAttempted: {
                    skipped.withValue { $0[candidate.paneID] = candidate.runtimeID }
                }
            )
        }

        let monitor = AgentPromptMonitor(
            hostID: hostID,
            gate: gate,
            timeout: .milliseconds(400),
            pollInterval: .milliseconds(20),
            provider: { $0 == "codex" ? CodexPluginCore() : nil },
            capture: { _ in
                .init(binding: binding, directory: "/Users/dev/project", terminal: screen)
            },
            validate: { _ in },
            authorizeHookReview: authorizeHook,
            send: { action, snapshot, _, checkWrite in
                let commands = try action.commands(paneID: snapshot.binding.paneID, capture: snapshot.terminal)
                #expect(commands[0].joined().contains("Escape"))
                #expect(commands[0].joined().contains("bracket_paste_flag"))
                try checkWrite()
                sentActions.withValue { $0.append(action) }
            },
            onFailure: { Issue.record($0) }
        )

        monitor.start(workspace: workspace, directory: "/Users/dev/project", claim: claim, pluginID: "codex")
        await monitor.wait(paneID: "%7")
        #expect(sentActions.value == [.skipHookReview])
        #expect(skipped.value["%7"] == "501:500:100:0")

        // A concurrent/subsequent OSC trigger or second poll for the same `(paneID, runtimeID)` sees it already marked and sends zero Escape.
        let secondAuth = try await authorizeHook(binding)
        #expect(secondAuth == nil)

        // When `resumingWithHookBypass` is false, hook review stays manual.
        skipped.withValue { $0.removeAll() }
        bypassActive.setValue(false)
        let refusedAuth = try await authorizeHook(binding)
        #expect(refusedAuth == nil)
    }

    @Test("AgentRestartLaunch propagates logoutBeforeResume flag cleanly without affecting normal Exit and Resume")
    func restartLaunchCarriesLogoutBeforeResumeFlag() {
        let normal = AgentRestartLaunch(resume: .init(command: .init(command: "codex", args: ["resume", UUID().uuidString])))
        let logout = AgentRestartLaunch(resume: .init(command: .init(command: "codex", args: ["logout"])), logoutBeforeResume: true)
        #expect(!normal.logoutBeforeResume)
        #expect(logout.logoutBeforeResume)
    }

    @Test("Codex Folder access with ASCII ^c quit is accepted end-to-end by AgentPromptAction (AC1, D8)")
    func codexAsciiFolderTrustActionRunsEndToEnd() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-ascii-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let conversationID = UUID().uuidString
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let original = AgentWorkflowInstance(
            hostID: UUID(), pluginID: "codex", processID: 77, processRuntimeID: "rt-1",
            workspacePane: workspace, paneID: "%3", conversationID: conversationID,
            displayName: "Codex", workingDirectory: root.path, capabilities: nil, readiness: .unavailable
        )
        let binding = try #require(AgentProcessBinding(
            paneID: "%3", workspacePane: workspace,
            detected: .init(path: root.path, pluginID: "codex", processIDs: ["77"]),
            runtimeID: { _ in "rt-1" }
        ))
        let screen = codexAsciiTrustScreen(root.path)
        let gate = AgentWorkflowInputGate()
        let claim = gate.claim(paneID: "%3")
        let sent = LockIsolated<[AgentPromptAction]>([])

        let action = try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: ["resume", conversationID, "-C", root.path, "--no-daemon"])
            }
        } operation: {
            try await AgentPromptAction.handleIfPresent(
                original: original,
                provider: CodexPluginCore(),
                pending: [.trustFolder],
                resuming: false,
                folderTrustMode: .resume(conversationID: conversationID),
                authorizeFolder: { _ in true },
                verifyFolder: { _ in true },
                gate: gate,
                claim: claim,
                validate: { },
                capture: { .init(binding: binding, directory: root.path, terminal: screen) },
                send: { action, _, _, _ in
                    sent.withValue { $0.append(action) }
                }
            )
        }
        #expect(action == .trustFolder)
        #expect(sent.value == [.trustFolder])
    }

    @Test("Same-pane feedback skip before gate.restart never deadlocks and restart-phase validator safely rejects without re-entering gate (D5)")
    func feedbackSkipBeforeRestartDoesNotDeadlockSamePaneGate() async throws {
        let gate = AgentWorkflowInputGate()
        let claim = gate.claim(paneID: "%8")
        let order = LockIsolated<[String]>([])

        // Preflight enqueues on `gate.workflow(claim)` BEFORE entering `gate.restart`.
        try await gate.workflow(claim) {
            order.withValue { $0.append("preflight-skip-feedback") }
        }
        // Entering `gate.restart` with read-only validation completes without self-wait.
        try await gate.restart(paneID: "%8", inputClaim: claim) { restartClaim in
            try gate.validate(restartClaim)
            order.withValue { $0.append("restart-validate-readonly") }
        }
        #expect(order.value == ["preflight-skip-feedback", "restart-validate-readonly"])
    }

    @Test("R4: checkingWorkflowAgent blocks non-workflow skipFeedback and AgentInputWriter writes while workflow owns the Agent, while preserving workflow's own writes")
    func checkingWorkflowAgentBlocksNonWorkflowWritesAtomically() async throws {
        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "1:2", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let agentID = AgentID(hostID: hostID, paneID: workspace.paneID)
        let instance = AgentWorkflowInstance(
            hostID: hostID, pluginID: "antigravity", processID: 90, processRuntimeID: "rt-90",
            workspacePane: workspace, paneID: "%9", conversationID: UUID().uuidString,
            displayName: "agy", workingDirectory: "/work", capabilities: nil, readiness: .ready
        )
        let binding = try #require(AgentProcessBinding(
            paneID: "%9", workspacePane: workspace,
            detected: .init(path: "/work", pluginID: "antigravity", processIDs: ["90"]),
            runtimeID: { _ in "rt-90" }
        ))
        let screen = AgentWorkflowTerminalCapture(
            ansi: """
            ⚠ There was a network issue connecting to the server, please try again.
            Error ID: 01234567-89ab-4cde-8fab-0123456789ab-1390

             How's the CLI experience so far? Help us improve:
             [1] Good  [2] Fine  [3] Bad  [0] Skip

            ? for shortcuts                         auto · Gemini 4 Neon · high
            """,
            width: 100, height: 10, cursorX: 0, cursorY: 4, cursorVisible: false,
            bracketedPaste: true, inCopyMode: false, foregroundCommand: "zsh"
        )
        let snapshot = AgentPromptAction.Snapshot(binding: binding, directory: "/work", terminal: screen)
        let gate = AgentWorkflowInputGate()
        gate.reserveWorkflowAgents([agentID])
        let claim = gate.claim(paneID: "%9")

        let tmuxWrites = LockIsolated(0)
        let tmux = TmuxService(tmuxPath: "/fixture/tmux")
        try await withDependencies {
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "rt-90" }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await MainActor.run {
                    try launch {
                        tmuxWrites.withValue { $0 += 1 }
                    }
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            // Non-workflow caller passing `checkingWorkflowAgent: agentID` is atomically rejected with zero tmux writes.
            await #expect(throws: AgentWorkflowError.self) {
                try await AgentPromptAction.skipFeedback.send(
                    snapshot, tmuxService: tmux, gate: gate, claim: claim,
                    checkingWorkflowAgent: agentID
                )
            }
            #expect(tmuxWrites.value == 0)

            // Workflow's own skip (`checkingWorkflowAgent: nil`) is preserved and writes cleanly.
            try await AgentPromptAction.skipFeedback.send(
                snapshot, tmuxService: tmux, gate: gate, claim: claim,
                checkingWorkflowAgent: nil
            )
            #expect(tmuxWrites.value == 1)
        }

        // AgentInputWriter atomic write check: rejects non-workflow write when workflow owns the Agent,
        // and succeeds for workflow's own write (`checkingWorkflowAgent: nil`).
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r4-\(UUID()).txt")
        try Data("hello".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let submitCalls = LockIsolated(0)
        let writer = AgentInputWriter(
            gate: gate,
            inspect: { _ in instance },
            submit: { _, _, _, launch, _ in
                try launch {
                    submitCalls.withValue { $0 += 1 }
                }
            }
        )
        await #expect(throws: AgentWorkflowInputNotWritten.self) {
            try await writer.write(
                instance: instance, file: file, images: [], claim: claim,
                checkingWorkflowAgent: agentID,
                authorize: { AgentWorkflowWriteAuthorization(expiresAt: .now.addingTimeInterval(60)) }
            )
        }
        #expect(submitCalls.value == 0)

        try await writer.write(
            instance: instance, file: file, images: [], claim: claim,
            checkingWorkflowAgent: nil,
            authorize: { AgentWorkflowWriteAuthorization(expiresAt: .now.addingTimeInterval(60)) }
        )
        #expect(submitCalls.value == 1)
    }

    @Test("R8: login auto-resume preflight polls past busy/transient inspection error and skips late-appearing Antigravity feedback survey once before gate.restart")
    func autoResumePreflightSkipsLateAppearingFeedbackSurveyOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r8-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "1:2", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let conversationID = UUID().uuidString
        let paneID = "%6"
        let baseInstance = AgentWorkflowInstance(
            hostID: hostID, pluginID: "antigravity", processID: 66, processRuntimeID: "rt-66",
            workspacePane: workspace, paneID: paneID, conversationID: conversationID,
            displayName: "agy", workingDirectory: root.path,
            capabilities: AntigravityPluginCore(sidecar: EchoPluginCore()).workflowCapabilities,
            readiness: .busy
        )
        let busyScreen = "Working on task...\n? for shortcuts"
        let feedbackScreen = """
        ⚠ There was a network issue connecting to the server, please try again.
        Error ID: 01234567-89ab-4cde-8fab-0123456789ab-1390

         How's the CLI experience so far? Help us improve:
         [1] Good  [2] Fine  [3] Bad  [0] Skip

        ? for shortcuts                         auto · Gemini 4 Neon · high
        """
        let readyScreen = "> \n? for shortcuts                         auto · Gemini 4 Neon · high"

        let inspectCalls = LockIsolated(0)
        let sendKeyCalls = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "rt-66" }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await MainActor.run {
                    try launch {
                        sendKeyCalls.withValue { $0 += 1 }
                    }
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("antigravity", core: AntigravityPluginCore(sidecar: EchoPluginCore()))
            coordinator.pluginRegistry = registry
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in
                [AgentWorkflowObservation(baseInstance)]
            }
            coordinator.windowManager.updatePaneStates(from: [
                PaneInfo(
                    paneId: paneID,
                    target: "room:0.0",
                    sessionName: "room",
                    windowIndex: 0,
                    tmuxWindowId: "@1",
                    paneIndex: 0,
                    command: "zsh",
                    currentPath: root.path,
                    width: 100,
                    height: 10,
                    isActive: true,
                    windowName: "agy",
                    workspaceIdentity: workspace
                ),
            ])
            let gate = AgentWorkflowInputGate()
            let claim = gate.claim(paneID: paneID)
            let skipped = try await coordinator.skipFeedbackBeforeAutoResumeIfPresent(
                instance: baseInstance,
                gate: gate,
                claim: claim,
                deadline: ContinuousClock.now.advanced(by: .seconds(3)),
                inspect: { observed in
                    let attempt = inspectCalls.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    if attempt == 1 {
                        throw AgentWorkflowInspectionUnavailable()
                    }
                    var current = observed
                    if sendKeyCalls.value > 0 {
                        current.readiness = .ready
                    } else if attempt == 2 {
                        current.readiness = .busy
                    } else {
                        current.readiness = .unavailable
                    }
                    return current
                },
                captureTerminal: { _ in
                    let text = sendKeyCalls.value > 0 ? readyScreen : (inspectCalls.value <= 2 ? busyScreen : feedbackScreen)
                    return AgentWorkflowTerminalCapture(
                        ansi: text,
                        width: 100,
                        height: text.components(separatedBy: "\n").count,
                        cursorX: 0,
                        cursorY: 4,
                        cursorVisible: sendKeyCalls.value > 0,
                        bracketedPaste: true,
                        inCopyMode: false,
                        foregroundCommand: "zsh"
                    )
                },
                validateOwnership: { }
            )
            #expect(skipped)
            #expect(sendKeyCalls.value == 1)
            #expect(inspectCalls.value >= 3)
        }
    }

    // MARK: - Codex 0.180.1 startup folder-trust regressions

    private func codexStartupScreen(
        statusLine: String,
        bodyLine: String? = nil,
        typedDraft: String? = nil
    ) -> AgentWorkflowTerminalCapture {
        var rows: [String] = [
            " ",
            "  \u{1b}[38;2;28;100;200;49m>_ \u{1b}[1m\u{1b}[39;49mOpenAI Codex\u{1b}[22m\u{1b}[2m (v0.180.1)\u{1b}[0m",
            "     \u{1b}[2m\(statusLine)\u{1b}[0m",
        ]
        if let bodyLine {
            rows.append("  \(bodyLine)")
        }
        while rows.count < 21 {
            rows.append(" ")
        }
        let promptLine = if let typedDraft {
            "\u{1b}[1m›\u{1b}[22m \(typedDraft)"
        } else {
            "\u{1b}[1m›\u{1b}[22m \u{1b}[2mAsk Codex to do anything\u{1b}[22m"
        }
        rows.append(promptLine)
        rows.append(" ")
        rows.append("  ? for shortcuts")
        return .init(
            ansi: rows.joined(separator: "\n") + "\n",
            width: 120,
            height: rows.count,
            cursorX: 2,
            cursorY: 21,
            cursorVisible: true,
            bracketedPaste: true,
            inCopyMode: false,
            foregroundCommand: "codex"
        )
    }

    @Test("Codex 0.180.1 loading, Resuming session, and Forking session screens are not ready, while normal ready and typed drafts remain accurate")
    func codexStartupLoadingAndResumingScreensAreNotReady() {
        let composer = CodexPluginCore().workflowComposer

        // Pre-trust transitional startup frames must be `.unavailable`.
        let freshLoading = codexStartupScreen(statusLine: "loading")
        #expect(AgentWorkflowComposerInspection.readiness(freshLoading, composer: composer) == .unavailable)

        let resumingWithLoading = codexStartupScreen(statusLine: "loading", bodyLine: "Resuming session…")
        #expect(AgentWorkflowComposerInspection.readiness(resumingWithLoading, composer: composer) == .unavailable)

        let resumingWithPath = codexStartupScreen(statusLine: "/Users/dev/project", bodyLine: "Resuming session…")
        #expect(AgentWorkflowComposerInspection.readiness(resumingWithPath, composer: composer) == .unavailable)

        let forkingWithPath = codexStartupScreen(statusLine: "/Users/dev/project", bodyLine: "Forking session…")
        #expect(AgentWorkflowComposerInspection.readiness(forkingWithPath, composer: composer) == .unavailable)

        // Normal post-trust empty screen remains `.ready` and is flagged as a Codex startup splash skeleton.
        let normalReady = codexStartupScreen(statusLine: "/Users/dev/project")
        let normalInspection = AgentWorkflowComposerInspection.inspect(normalReady, composer: composer)
        #expect(normalInspection.readiness == .ready)
        #expect(normalInspection.isStartupSplashSkeleton)

        // Typed draft is never masked as `.unavailable` even on startup screens.
        let typedOnResuming = codexStartupScreen(statusLine: "/Users/dev/project", bodyLine: "Resuming session…", typedDraft: "fix bug")
        let draftInspection = AgentWorkflowComposerInspection.inspect(typedOnResuming, composer: composer)
        #expect(draftInspection.readiness == .draft)
        #expect(!draftInspection.isStartupSplashSkeleton)

        // Real conversation output mentioning "Resuming session…" or scrolled above the banner remains `.ready`
        // and is NOT classified as an initial startup splash skeleton.
        var conversationRows: [String] = [
            "Earlier message above banner",
            "  >_ OpenAI Codex (v0.180.1)",
            "     loading",
        ]
        while conversationRows.count < 21 {
            conversationRows.append(" ")
        }
        conversationRows.append("\u{1b}[1m›\u{1b}[22m \u{1b}[2mAsk Codex to do anything\u{1b}[22m")
        let scrolledScreen = AgentWorkflowTerminalCapture(
            ansi: conversationRows.joined(separator: "\n") + "\n",
            width: 120, height: conversationRows.count, cursorX: 2, cursorY: 21,
            cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        )
        let scrolledInspection = AgentWorkflowComposerInspection.inspect(scrolledScreen, composer: composer)
        #expect(scrolledInspection.readiness == .ready)
        #expect(!scrolledInspection.isStartupSplashSkeleton)

        var mixedBodyRows: [String] = [
            " ",
            "  >_ OpenAI Codex (v0.180.1)",
            "     /Users/dev/project",
            "  Resuming session…",
            "  • Assistant answered earlier",
        ]
        while mixedBodyRows.count < 21 {
            mixedBodyRows.append(" ")
        }
        mixedBodyRows.append("\u{1b}[1m›\u{1b}[22m \u{1b}[2mAsk Codex to do anything\u{1b}[22m")
        let mixedBodyScreen = AgentWorkflowTerminalCapture(
            ansi: mixedBodyRows.joined(separator: "\n") + "\n",
            width: 120, height: mixedBodyRows.count, cursorX: 2, cursorY: 21,
            cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        )
        let mixedInspection = AgentWorkflowComposerInspection.inspect(mixedBodyScreen, composer: composer)
        #expect(mixedInspection.readiness == .ready)
        #expect(!mixedInspection.isStartupSplashSkeleton)

        // Other plugins (e.g. Antigravity) are never classified as Codex startup splash skeletons.
        let agyComposer = AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let rule = String(repeating: "─", count: 100)
        let agyReady = AgentWorkflowTerminalCapture(
            ansi: "\(rule)\n> \n\(rule)\n? for shortcuts" + String(repeating: "\n", count: 10),
            width: 100, height: 12, cursorX: 2, cursorY: 1,
            cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "agy"
        )
        let agyInspection = AgentWorkflowComposerInspection.inspect(agyReady, composer: agyComposer)
        #expect(agyInspection.readiness == .ready)
        #expect(!agyInspection.isStartupSplashSkeleton)
    }

    @Test(
        "Non-splash ready composers (Antigravity and Codex with real conversation or scrollback) immediately stop AgentPromptMonitor and revoke AgentResumePromptGuard without waiting for the splash settle window",
        arguments: ["antigravity", "codex-conversation", "codex-scrolled"]
    )
    func nonSplashReadyComposersImmediatelyStopPromptMonitorAndRevokeResumeGuard(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-nonsplash-immediate-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let isAntigravity = scenario == "antigravity"
        let pluginID = isAntigravity ? "antigravity" : "codex"
        let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())
        let provider: any AgentPromptProviding = isAntigravity ? agyCore : CodexPluginCore()
        let conversationID = UUID().uuidString
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let binding = try #require(AgentProcessBinding(
            paneID: "%7", workspacePane: workspace,
            detected: .init(path: root.path, pluginID: pluginID, processIDs: ["205"]),
            runtimeID: { _ in "rt-205" }
        ))
        let original = AgentWorkflowInstance(
            hostID: UUID(), pluginID: pluginID, processID: 100, processRuntimeID: "rt-old",
            workspacePane: workspace, paneID: "%7", conversationID: conversationID,
            displayName: pluginID, workingDirectory: root.path, capabilities: nil, readiness: .ready
        )

        let readyScreen: AgentWorkflowTerminalCapture
        let trustMenu: AgentWorkflowTerminalCapture
        let invocation: AgentResumeInvocation
        if isAntigravity {
            let rule = String(repeating: "─", count: 100)
            readyScreen = AgentWorkflowTerminalCapture(
                ansi: "\(rule)\n> \n\(rule)\n? for shortcuts" + String(repeating: "\n", count: 10),
                width: 100, height: 12, cursorX: 2, cursorY: 1,
                cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "agy"
            )
            let menuLines = [
                "Accessing workspace:",
                "",
                root.path,
                "",
                "Do you trust the contents of this project?",
                "",
                "Antigravity CLI requires permission to read, edit, and execute files here.",
                "",
                "> Yes, I trust this folder",
                "  No, exit",
                "",
                "  ↑/↓ Navigate · enter Confirm",
            ]
            trustMenu = AgentWorkflowTerminalCapture(
                ansi: menuLines.joined(separator: "\n") + String(repeating: "\n", count: 20),
                width: 100, height: 30, cursorX: 100, cursorY: 12,
                cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: "agy"
            )
            invocation = .init(
                executable: "/bin/agy",
                arguments: ["--no-server", "--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#, "--conversation", conversationID],
                version: "1.6.4", processVersion: "1.6.4"
            )
        } else {
            var rows: [String] = if scenario == "codex-scrolled" {
                [
                    "Earlier message above banner",
                    "  >_ OpenAI Codex (v0.180.1)",
                    "     \(root.path)",
                ]
            } else {
                [
                    " ",
                    "  >_ OpenAI Codex (v0.180.1)",
                    "     \(root.path)",
                    "  • Assistant answered earlier",
                ]
            }
            while rows.count < 21 {
                rows.append(" ")
            }
            rows.append("\u{1b}[1m›\u{1b}[22m \u{1b}[2mAsk Codex to do anything\u{1b}[22m")
            readyScreen = AgentWorkflowTerminalCapture(
                ansi: rows.joined(separator: "\n") + "\n",
                width: 120, height: rows.count, cursorX: 2, cursorY: 21,
                cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
            )
            trustMenu = codexAsciiTrustScreen(root.path)
            invocation = .init(executable: "/opt/homebrew/bin/codex", arguments: ["resume", conversationID, "-C", root.path])
        }

        // 1. AgentPromptMonitor must stop on poll 1 even with a long settle delay.
        let trust = await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            await OrbieResumeFolderTrust.prepareLaunch(
                pluginID: pluginID, mode: .resume(conversationID: conversationID),
                directory: root.path, workspace: workspace, paneID: "%7"
            )
        }
        try #require(trust != nil)
        let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%7")
        let polls = LockIsolated(0), writes = LockIsolated(0)
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in invocation }
        } operation: {
            let monitor = AgentPromptMonitor(
                hostID: UUID(), gate: gate, timeout: .milliseconds(500), pollInterval: .milliseconds(5),
                readyComposerSettleDelay: .seconds(5),
                provider: { _ in provider },
                capture: { _ in
                    let n = polls.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    return .init(binding: binding, directory: root.path, terminal: n == 1 ? readyScreen : trustMenu)
                },
                validate: { _ in },
                send: { _, _, inputClaim, checkWrite in
                    try gate.perform(inputClaim) {
                        try checkWrite()
                        writes.withValue { $0 += 1 }
                    }
                },
                onFailure: { Issue.record($0) }
            )
            monitor.start(workspace: workspace, directory: root.path, claim: claim, pluginID: pluginID, folderTrust: trust)
            await monitor.wait(paneID: "%7")
            await monitor.shutdown()
        }
        #expect(polls.value == 1)
        #expect(writes.value == 0)

        // 2. AgentResumePromptGuard must immediately end and revoke `.trustFolder` on poll 1.
        let guardGate = AgentWorkflowInputGate(), guardClaim = guardGate.claim(paneID: "%7")
        let revoked = LockIsolated(false), sends = LockIsolated(0)
        let promptGuard = AgentResumePromptGuard(readyComposerSettleDelay: .seconds(5), onRevoke: { action in
            if action == .trustFolder {
                revoked.setValue(true)
            }
        })
        try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in invocation }
        } operation: {
            let first = try await promptGuard.handleIfPresent(
                original: original, provider: provider, pending: [.trustFolder],
                folderTrustMode: .resume(conversationID: conversationID),
                authorizeFolder: { _ in true }, verifyFolder: { _ in true },
                gate: guardGate, claim: guardClaim, validate: { },
                capture: { .init(binding: binding, directory: root.path, terminal: readyScreen) },
                send: { _, _, _, _ in sends.withValue { $0 += 1 } }
            )
            #expect(first == nil)
            #expect(revoked.value)
            let second = try await promptGuard.handleIfPresent(
                original: original, provider: provider, pending: [.trustFolder],
                folderTrustMode: .resume(conversationID: conversationID),
                authorizeFolder: { _ in true }, verifyFolder: { _ in true },
                gate: guardGate, claim: guardClaim, validate: { },
                capture: { .init(binding: binding, directory: root.path, terminal: trustMenu) },
                send: { _, _, _, _ in sends.withValue { $0 += 1 } }
            )
            #expect(second == nil)
        }
        #expect(revoked.value)
        #expect(sends.value == 0)
    }

    @Test("Codex 0.180.1 transient pre-trust empty composer frame before Folder access does not cancel AgentPromptMonitor")
    func codexTransientPreTrustSkeletonComposerDoesNotCancelPromptMonitor() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-codex-skeleton-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let conversationID = UUID().uuidString
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let binding = try #require(AgentProcessBinding(
            paneID: "%4",
            workspacePane: workspace,
            detected: .init(path: root.path, pluginID: "codex", processIDs: ["200"]),
            runtimeID: { _ in "rt-tui" }
        ))
        let trust = await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            await OrbieResumeFolderTrust.prepareLaunch(
                pluginID: "codex",
                mode: .resume(conversationID: conversationID),
                directory: root.path,
                workspace: workspace,
                paneID: "%4"
            )
        }
        try #require(trust != nil)

        let skeleton = codexStartupScreen(statusLine: root.path)
        let folderTrust = codexAsciiTrustScreen(root.path)
        let gate = AgentWorkflowInputGate()
        let claim = gate.claim(paneID: "%4")
        let polls = LockIsolated(0)
        let writes = LockIsolated(0)

        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: ["resume", conversationID, "-C", root.path, "--dangerously-bypass-hook-trust"])
            }
        } operation: {
            let monitor = AgentPromptMonitor(
                hostID: UUID(),
                gate: gate,
                timeout: .milliseconds(500),
                pollInterval: .milliseconds(10),
                provider: { $0 == "codex" ? CodexPluginCore() : nil },
                capture: { _ in
                    let n = polls.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    // Poll 1 sees Codex 0.180.1's brief pre-trust empty composer skeleton;
                    // Poll 2+ sees the Folder access modal that replaces it ~80ms later.
                    let terminal = n == 1 ? skeleton : folderTrust
                    return .init(binding: binding, directory: root.path, terminal: terminal)
                },
                validate: { _ in },
                send: { action, _, inputClaim, checkWrite in
                    #expect(action == .trustFolder)
                    try gate.perform(inputClaim) {
                        try checkWrite()
                        writes.withValue { $0 += 1 }
                    }
                },
                onFailure: { Issue.record($0) }
            )
            monitor.start(
                workspace: workspace,
                directory: root.path,
                claim: claim,
                pluginID: "codex",
                folderTrust: trust
            )
            await monitor.wait(paneID: "%4")
            await monitor.shutdown()
        }
        #expect(writes.value == 1)
    }

    @Test("Codex 0.180.1 transient pre-trust empty composer frame does not revoke AgentResumePromptGuard before Folder access")
    func codexTransientPreTrustSkeletonComposerDoesNotRevokeResumePromptGuard() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-codex-guard-skeleton-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let conversationID = UUID().uuidString
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let original = AgentWorkflowInstance(
            hostID: UUID(), pluginID: "codex", processID: 100, processRuntimeID: "rt-old",
            workspacePane: workspace, paneID: "%5", conversationID: conversationID,
            displayName: "Codex", workingDirectory: root.path, capabilities: nil, readiness: .ready
        )
        let resumedBinding = try #require(AgentProcessBinding(
            paneID: "%5",
            workspacePane: workspace,
            detected: .init(path: root.path, pluginID: "codex", processIDs: ["201"]),
            runtimeID: { _ in "rt-new" }
        ))
        let skeleton = codexStartupScreen(statusLine: root.path)
        let folderTrust = codexAsciiTrustScreen(root.path)
        let gate = AgentWorkflowInputGate()
        let claim = gate.claim(paneID: "%5")
        let revoked = LockIsolated(false)
        let sends = LockIsolated(0)
        let promptGuard = AgentResumePromptGuard(onRevoke: { action in
            if action == .trustFolder {
                revoked.setValue(true)
            }
        })

        try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: ["resume", conversationID, "-C", root.path, "--dangerously-bypass-hook-trust"])
            }
        } operation: {
            // First poll observes the transient empty composer skeleton.
            let first = try await promptGuard.handleIfPresent(
                original: original,
                provider: CodexPluginCore(),
                pending: [.trustFolder],
                folderTrustMode: .resume(conversationID: conversationID),
                authorizeFolder: { _ in true },
                verifyFolder: { _ in true },
                gate: gate,
                claim: claim,
                validate: { },
                capture: { .init(binding: resumedBinding, directory: root.path, terminal: skeleton) },
                send: { _, _, _, _ in sends.withValue { $0 += 1 } }
            )
            #expect(first == nil)
            #expect(!revoked.value)

            // Next poll ~80ms later observes the Folder access prompt and confirms it.
            let second = try await promptGuard.handleIfPresent(
                original: original,
                provider: CodexPluginCore(),
                pending: [.trustFolder],
                folderTrustMode: .resume(conversationID: conversationID),
                authorizeFolder: { _ in true },
                verifyFolder: { _ in true },
                gate: gate,
                claim: claim,
                validate: { },
                capture: { .init(binding: resumedBinding, directory: root.path, terminal: folderTrust) },
                send: { action, _, inputClaim, _ in
                    #expect(action == .trustFolder)
                    try gate.perform(inputClaim) { sends.withValue { $0 += 1 } }
                }
            )
            #expect(second == .trustFolder)
        }
        #expect(!revoked.value)
        #expect(sends.value == 1)
    }

    @Test("Sustained ready composer and immediate drafts still stop AgentPromptMonitor and revoke AgentResumePromptGuard")
    func settledReadyComposerAndImmediateDraftsStillRevokeTrust() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-codex-settle-revoke-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let conversationID = UUID().uuidString
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let binding = try #require(AgentProcessBinding(
            paneID: "%6", workspacePane: workspace,
            detected: .init(path: root.path, pluginID: "codex", processIDs: ["202"]),
            runtimeID: { _ in "rt-202" }
        ))
        let original = AgentWorkflowInstance(
            hostID: UUID(), pluginID: "codex", processID: 100, processRuntimeID: "rt-old",
            workspacePane: workspace, paneID: "%6", conversationID: conversationID,
            displayName: "Codex", workingDirectory: root.path, capabilities: nil, readiness: .ready
        )
        let readyScreen = codexStartupScreen(statusLine: root.path)
        let draftScreen = codexStartupScreen(statusLine: root.path, typedDraft: "hello")
        let folderTrust = codexAsciiTrustScreen(root.path)

        // 1. AgentPromptMonitor: typed draft stops immediately; sustained ready stops once settle elapses.
        for kind in ["draft", "settled-ready"] {
            let trust = await withDependencies {
                $0[RoomDirectoryClient.self] = .liveValue
            } operation: {
                await OrbieResumeFolderTrust.prepareLaunch(
                    pluginID: "codex", mode: .resume(conversationID: conversationID),
                    directory: root.path, workspace: workspace, paneID: "%6"
                )
            }
            let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%6")
            let startedAt = ContinuousClock.now
            let polls = LockIsolated(0)
            let writes = LockIsolated(0)
            await withDependencies {
                $0[RoomDirectoryClient.self] = .liveValue
                $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                    .init(executable: "/opt/homebrew/bin/codex", arguments: ["resume", conversationID, "-C", root.path])
                }
            } operation: {
                let monitor = AgentPromptMonitor(
                    hostID: UUID(), gate: gate, timeout: .milliseconds(400), pollInterval: .milliseconds(10),
                    readyComposerSettleDelay: .milliseconds(40),
                    provider: { $0 == "codex" ? CodexPluginCore() : nil },
                    capture: { _ in
                        let n = polls.withValue { $0 += 1
                            return $0
                        }
                        if kind == "draft" {
                            return .init(binding: binding, directory: root.path, terminal: n == 1 ? draftScreen : folderTrust)
                        }
                        // Stay ready past the 40ms settle window, then emit a late Folder access screen.
                        let late = ContinuousClock.now >= startedAt.advanced(by: .milliseconds(120))
                        return .init(binding: binding, directory: root.path, terminal: late ? folderTrust : readyScreen)
                    },
                    validate: { _ in },
                    send: { _, _, inputClaim, checkWrite in
                        try gate.perform(inputClaim) {
                            try checkWrite()
                            writes.withValue { $0 += 1 }
                        }
                    },
                    onFailure: { Issue.record($0) }
                )
                monitor.start(workspace: workspace, directory: root.path, claim: claim, pluginID: "codex", folderTrust: trust)
                await monitor.wait(paneID: "%6")
                await monitor.shutdown()
            }
            #expect(writes.value == 0)
            if kind == "draft" {
                #expect(polls.value == 1)
            }
        }

        // 2. AgentResumePromptGuard: draft revokes immediately; sustained ready revokes after settle.
        for kind in ["draft", "settled-ready"] {
            let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%6")
            let revoked = LockIsolated(false)
            let sends = LockIsolated(0)
            let guardObj = AgentResumePromptGuard(readyComposerSettleDelay: .milliseconds(30), onRevoke: { action in
                if action == .trustFolder {
                    revoked.setValue(true)
                }
            })
            try await withDependencies {
                $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                    .init(executable: "/opt/homebrew/bin/codex", arguments: ["resume", conversationID, "-C", root.path])
                }
            } operation: {
                let firstScreen = kind == "draft" ? draftScreen : readyScreen
                _ = try await guardObj.handleIfPresent(
                    original: original, provider: CodexPluginCore(), pending: [.trustFolder],
                    folderTrustMode: .resume(conversationID: conversationID),
                    authorizeFolder: { _ in true }, verifyFolder: { _ in true },
                    gate: gate, claim: claim, validate: { },
                    capture: { .init(binding: binding, directory: root.path, terminal: firstScreen) },
                    send: { _, _, _, _ in sends.withValue { $0 += 1 } }
                )
                if kind == "draft" {
                    #expect(revoked.value)
                } else {
                    #expect(!revoked.value)
                    try await Task.sleep(for: .milliseconds(45))
                }
                let late = try await guardObj.handleIfPresent(
                    original: original, provider: CodexPluginCore(), pending: [.trustFolder],
                    folderTrustMode: .resume(conversationID: conversationID),
                    authorizeFolder: { _ in true }, verifyFolder: { _ in true },
                    gate: gate, claim: claim, validate: { },
                    capture: { .init(binding: binding, directory: root.path, terminal: folderTrust) },
                    send: { _, _, _, _ in sends.withValue { $0 += 1 } }
                )
                #expect(late == nil)
            }
            #expect(revoked.value)
            #expect(sends.value == 0)
        }
    }

    @Test("captureAgentPrompt skips native_chat.py Codex helper and app-server children until the real Codex TUI execs, allowing AgentPromptMonitor to confirm Folder access")
    func captureAgentPromptSkipsNativeChatHelpersBeforePinningRealCodexTUI() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-native-chat-pin-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = UUID()
        let windowID = UUID()
        let paneUUID = UUID()
        let conversationID = UUID().uuidString
        let workspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: windowID, paneID: paneUUID)
        let sep = String(PaneInfo.fieldSeparator)
        let paneMetaRow = ["%9", "100", "codex", "0", "1:100", root.path].joined(separator: sep)
        let captureWorkspaceRow = [
            "%9", "work", "0", "0", "codex", root.path, "120", "36", "1", "Codex", "", "Codex",
            "1", "", "", "", "@1", "1:100", sessionID.uuidString, windowID.uuidString, paneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let folderScreen = codexAsciiTrustScreen(root.path)
        let terminalOutput = "120\u{1f}36\u{1f}1\u{1f}20\u{1f}0\u{1f}1\u{1f}0\u{1f}codex\n" + folderScreen.ansi

        let phase = LockIsolated(0)
        let writes = LockIsolated(0)
        let transientProbeReads = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self] = .liveValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                switch pid {
                case "300":
                    return "501:300:10:0"
                case "301":
                    return "501:301:11:0"
                case "302":
                    // Calls #1 and #2 happen inside captureAgentBinding; call #3 is the
                    // post-arguments recheck after the transient `--help` probe exited.
                    let count = transientProbeReads.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    return count <= 2 ? "501:302:11:5" : nil
                case "200":
                    return "501:200:12:0"
                default:
                    return nil
                }
            }
            $0[WorkspaceAgentProcessClient.self].arguments = { pid, _ in
                switch pid {
                case "300": ["app-server", "--help"]
                case "301": ["--dangerously-bypass-hook-trust", "app-server", "--listen", "unix:///tmp/cx/control.sock"]
                case "302": nil
                case "200": ["--remote", "unix:///tmp/cx/tui.sock", "resume", conversationID, "-C", root.path, "--dangerously-bypass-hook-trust"]
                default: nil
                }
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { pid, _ in
                #expect(pid == "200")
                return .init(executable: "/opt/homebrew/bin/codex", arguments: ["resume", conversationID, "-C", root.path, "--dangerously-bypass-hook-trust"])
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let step = phase.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    // Phase 1: native_chat.py running `codex app-server --help` (PID 300)
                    // Phase 2: native_chat.py waiting on `codex app-server --listen` (PID 301)
                    // Phase 3: transient probe (PID 302) exits mid-capture
                    // Phase 4+: Python (PID 200) execv'd into real Codex TUI (parent of PID 301)
                    let ps = switch step {
                    case 1:
                        "PID PPID COMM\n100 1 zsh\n200 100 Python\n300 200 /opt/homebrew/bin/codex\n"
                    case 2:
                        "PID PPID COMM\n100 1 zsh\n200 100 Python\n301 200 /opt/homebrew/bin/codex\n"
                    case 3:
                        "PID PPID COMM\n100 1 zsh\n200 100 Python\n302 200 /opt/homebrew/bin/codex\n"
                    default:
                        "PID PPID COMM\n100 1 zsh\n200 100 /opt/homebrew/bin/codex\n301 200 /opt/homebrew/bin/codex\n"
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                }
                if arguments.first == "list-panes", arguments.contains("-a") {
                    return ProcessResult(exitCode: 0, stdout: Data((paneMetaRow + "\n").utf8), stderr: Data())
                }
                if arguments.first == "display-message" {
                    return ProcessResult(exitCode: 0, stdout: Data((captureWorkspaceRow + "\n").utf8), stderr: Data())
                }
                if arguments.first == "if-shell" {
                    return ProcessResult(exitCode: 0, stdout: Data(terminalOutput.utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: CodexPluginCore())
            coordinator.pluginRegistry = registry

            let trust = await OrbieResumeFolderTrust.prepareLaunch(
                pluginID: "codex",
                mode: .resume(conversationID: conversationID),
                directory: root.path,
                workspace: workspace,
                paneID: "%9"
            )
            try #require(trust != nil)

            let gate = AgentWorkflowInputGate()
            let claim = gate.claim(paneID: "%9")
            let monitor = AgentPromptMonitor(
                hostID: UUID(),
                gate: gate,
                timeout: .milliseconds(600),
                pollInterval: .milliseconds(10),
                provider: { $0 == "codex" ? CodexPluginCore() : nil },
                capture: { paneID in
                    try await coordinator.captureAgentPrompt(paneID: paneID)
                },
                validate: { _ in },
                send: { action, snapshot, inputClaim, checkWrite in
                    #expect(action == .trustFolder)
                    #expect(snapshot.binding.processID == "200")
                    try gate.perform(inputClaim) {
                        try checkWrite()
                        writes.withValue { $0 += 1 }
                    }
                },
                onFailure: { Issue.record($0) }
            )
            monitor.start(workspace: workspace, directory: root.path, claim: claim, pluginID: "codex", folderTrust: trust)
            await monitor.wait(paneID: "%9")
            await monitor.shutdown()
        }
        #expect(phase.value >= 4)
        #expect(writes.value == 1)
    }

    @Test("Archived Agent tab Resume and Fork build matching AgentPromptLaunchContext for folder trust and startup prompts")
    func archivedAgentPromptLaunchContextMatchesResumeAndForkModes() throws {
        let sessionID = UUID().uuidString
        let crossRootSessionID = UUID().uuidString
        let roomID = UUID()
        let record = ArchivedAgentRecord(
            summary: ArchivedAgentTabSummary(
                id: UUID(), roomID: roomID, roomName: "work", pluginID: "codex",
                sessionID: sessionID, title: "Fix", projectPath: "/Users/dev/project",
                archivedAt: Date(), lastActiveAt: Date()
            ),
            descriptor: AgentResumeDescriptor(
                pluginID: "codex", sessionID: sessionID, projectPath: "/Users/dev/project",
                configurationRoot: "/Users/dev/.codex", usesDefaultConfiguration: true,
                executable: "/opt/homebrew/bin/codex", cliVersion: "codex-cli 0.180.1", arguments: []
            )
        )

        let resumeLaunch = AgentForkLaunch(
            command: LaunchCommand(command: "/opt/homebrew/bin/codex", args: ["resume", sessionID, "-C", "/Users/dev/project"]),
            expectedConversationID: sessionID
        )
        let resumePrep = RoomLaunchPreparation(workingDirectory: "/Users/dev/project", fork: resumeLaunch)
        let resumeContext = try #require(AppCoordinator.archivedPromptLaunch(
            record: record, preparation: resumePrep, launch: resumeLaunch, agentLaunchPresent: true, isFork: false
        ))
        #expect(resumeContext.pluginID == "codex")
        #expect(resumeContext.mode == .resume(conversationID: sessionID))
        #expect(resumeContext.directory == "/Users/dev/project")

        let nativeForkLaunch = AgentForkLaunch(
            command: LaunchCommand(command: "/opt/homebrew/bin/codex", args: ["fork", sessionID, "-C", "/Users/dev/project"]),
            expectedConversationID: sessionID
        )
        let nativeForkPrep = RoomLaunchPreparation(workingDirectory: "/Users/dev/project", fork: nativeForkLaunch)
        let nativeForkContext = try #require(AppCoordinator.archivedPromptLaunch(
            record: record, preparation: nativeForkPrep, launch: nativeForkLaunch, agentLaunchPresent: true, isFork: true
        ))
        #expect(nativeForkContext.mode == .fork(conversationID: sessionID))

        let crossRootLaunch = AgentForkLaunch(
            command: LaunchCommand(command: "/opt/homebrew/bin/codex", args: ["resume", crossRootSessionID, "-C", "/Users/dev/project"]),
            createdSession: .init(
                pluginID: "codex", targetAccountLabel: "acct-2",
                targetConfigRoot: "/Users/dev/.codex-2", targetUsesDefaultRoot: false,
                sessionID: crossRootSessionID, projectPath: "/Users/dev/project", recoveryCommand: "codex resume \(crossRootSessionID)"
            ),
            expectedConversationID: crossRootSessionID
        )
        let crossRootPrep = RoomLaunchPreparation(workingDirectory: "/Users/dev/project", fork: crossRootLaunch)
        let crossRootContext = try #require(AppCoordinator.archivedPromptLaunch(
            record: record, preparation: crossRootPrep, launch: crossRootLaunch, agentLaunchPresent: true, isFork: true
        ))
        #expect(crossRootContext.mode == .resume(conversationID: crossRootSessionID))

        // Missing launch or expectedConversationID never arms folder trust.
        #expect(AppCoordinator.archivedPromptLaunch(
            record: record, preparation: resumePrep, launch: resumeLaunch, agentLaunchPresent: false, isFork: false
        ) == nil)
        let noExpected = AgentForkLaunch(command: LaunchCommand(command: "/opt/homebrew/bin/codex", args: []))
        let noExpectedPrep = RoomLaunchPreparation(workingDirectory: "/Users/dev/project", fork: noExpected)
        #expect(AppCoordinator.archivedPromptLaunch(
            record: record, preparation: noExpectedPrep, launch: noExpected, agentLaunchPresent: true, isFork: false
        ) == nil)
    }

    @Test("captureAgentPrompt fails closed when a live Codex helper process has unreadable arguments, then pins the real Codex TUI")
    func captureAgentPromptRetriesWhenLiveHelperArgumentsAreUnreadableBeforePinningRealTUI() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-unreadable-args-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = UUID(), windowID = UUID(), paneUUID = UUID()
        let conversationID = UUID().uuidString
        let workspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: windowID, paneID: paneUUID)
        let sep = String(PaneInfo.fieldSeparator)
        let paneMetaRow = ["%10", "100", "codex", "0", "1:100", root.path].joined(separator: sep)
        let captureWorkspaceRow = [
            "%10", "work", "0", "0", "codex", root.path, "120", "36", "1", "Codex", "", "Codex",
            "1", "", "", "", "@1", "1:100", sessionID.uuidString, windowID.uuidString, paneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let folderScreen = codexAsciiTrustScreen(root.path)
        let terminalOutput = "120\u{1f}36\u{1f}1\u{1f}20\u{1f}0\u{1f}1\u{1f}0\u{1f}codex\n" + folderScreen.ansi

        let psCall = LockIsolated(0)
        let writes = LockIsolated(0)
        let helperStillAlive = LockIsolated(true)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self] = .liveValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                switch pid {
                case "301":
                    // Live app-server helper remains alive across the failed argument read.
                    return helperStillAlive.value ? "501:301:11:0" : nil
                case "200":
                    return "501:200:12:0"
                default:
                    return nil
                }
            }
            $0[WorkspaceAgentProcessClient.self].arguments = { pid, _ in
                switch pid {
                case "301": nil
                case "200": ["--remote", "unix:///tmp/cx/tui.sock", "resume", conversationID, "-C", root.path, "--dangerously-bypass-hook-trust"]
                default: nil
                }
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { pid, _ in
                #expect(pid == "200")
                return .init(executable: "/opt/homebrew/bin/codex", arguments: ["resume", conversationID, "-C", root.path, "--dangerously-bypass-hook-trust"])
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let step = psCall.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    // Step 1 (direct captureAgentPrompt check) and Step 2 (monitor poll 1):
                    // live app-server child PID 301 is outermost while its arguments cannot be read.
                    // Step 3+: real Codex TUI PID 200 has execv'd and is outermost.
                    let ps = step <= 2
                        ? "PID PPID COMM\n100 1 zsh\n200 100 Python\n301 200 /opt/homebrew/bin/codex\n"
                        : "PID PPID COMM\n100 1 zsh\n200 100 /opt/homebrew/bin/codex\n301 200 /opt/homebrew/bin/codex\n"
                    return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                }
                if arguments.first == "list-panes", arguments.contains("-a") {
                    return ProcessResult(exitCode: 0, stdout: Data((paneMetaRow + "\n").utf8), stderr: Data())
                }
                if arguments.first == "display-message" {
                    return ProcessResult(exitCode: 0, stdout: Data((captureWorkspaceRow + "\n").utf8), stderr: Data())
                }
                if arguments.first == "if-shell" {
                    return ProcessResult(exitCode: 0, stdout: Data(terminalOutput.utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: CodexPluginCore())
            coordinator.pluginRegistry = registry

            // 1. Direct call must fail closed with AgentWorkflowInspectionUnavailable (never pin PID 301).
            await #expect(throws: AgentWorkflowInspectionUnavailable.self) {
                _ = try await coordinator.captureAgentPrompt(paneID: "%10")
            }

            // 2. Under AgentPromptMonitor, unreadable live helper retries and then pins real TUI PID 200.
            let trust = await OrbieResumeFolderTrust.prepareLaunch(
                pluginID: "codex", mode: .resume(conversationID: conversationID),
                directory: root.path, workspace: workspace, paneID: "%10"
            )
            try #require(trust != nil)
            let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%10")
            let monitor = AgentPromptMonitor(
                hostID: UUID(), gate: gate, timeout: .milliseconds(600), pollInterval: .milliseconds(10),
                provider: { $0 == "codex" ? CodexPluginCore() : nil },
                capture: { paneID in try await coordinator.captureAgentPrompt(paneID: paneID) },
                validate: { _ in },
                send: { action, snapshot, inputClaim, checkWrite in
                    #expect(action == .trustFolder)
                    #expect(snapshot.binding.processID == "200")
                    try gate.perform(inputClaim) {
                        try checkWrite()
                        writes.withValue { $0 += 1 }
                    }
                },
                onFailure: { Issue.record($0) }
            )
            monitor.start(workspace: workspace, directory: root.path, claim: claim, pluginID: "codex", folderTrust: trust)
            await monitor.wait(paneID: "%10")
            await monitor.shutdown()
        }
        #expect(psCall.value >= 3)
        #expect(writes.value == 1)
    }

    @Test(
        "Workflow role provisioning keeps its folder-trust lease valid through Codex's transient splash skeleton (including concurrent catalog refresh interleaving) until Folder access is confirmed and post-trust readiness settles, and completes normally without a trust menu",
        arguments: ["with-folder-access", "concurrent-refresh-interleaving", "no-folder-access"]
    )
    func workflowProvisioningKeepsFolderTrustLeaseAliveThroughCodexSplashUntilFolderAccessSettles(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-wf-provision-splash-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID(), roleID = UUID(), creationID = UUID()
        let sessionID = UUID(), windowID = UUID(), paneUUID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "1:500", sessionID: sessionID, windowID: windowID, paneID: paneUUID)
        let sep = String(PaneInfo.fieldSeparator)
        let createSessionRow = [
            "%12", "work", "0", "0", "codex", project.path, "120", "36", "1", "Coder", "", "Coder",
            "1", "", "", "", "@1", "1:500", sessionID.uuidString, windowID.uuidString, paneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)

        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflows.json"), hostID: hostID, inputGate: gate)
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID, input: .init(text: "Work"))
        var definition = AgentWorkflowDefinition(
            name: "Splash Provision", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id,
            initialInput: .init(text: "Fix"),
            participants: [.init(agentInstanceID: roleID, name: "Coder")]
        )
        definition.usesRoles = true
        let spec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: project.path)
        definition.setLaunchSpec(spec, for: roleID)
        let now = Date()
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let startedRun = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let run = try await store.update(runID: startedRun.id) {
            _ = try $0.beginProvisioningRole(roleID: roleID, creationID: creationID, pluginID: "codex", workingDirectory: project.path, now: now)
        }
        let roleRecord = try #require(run.provisionedRoles?[roleID])

        let codexCore = CodexPluginCore()
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let trustScreen = codexAsciiTrustScreen(project.path)
        let capturedLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        let leaseValidDuringSplash = LockIsolated(false)
        let leaseValidDuringTrust = LockIsolated(false)
        let trustConfirmed = LockIsolated(false)
        let scanCount = LockIsolated(0)

        let pruneNextCatalogScan = LockIsolated(false)
        let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in
            let shouldPrune = pruneNextCatalogScan.withValue { flag -> Bool in
                let current = flag
                flag = false
                return current
            }
            if shouldPrune {
                // Concurrent external catalog refresh temporarily prunes process 700.
                return []
            }
            let poll = scanCount.withValue { value -> Int in
                value += 1
                return value
            }
            let screen: AgentWorkflowTerminalCapture
            if scenario == "with-folder-access" || scenario == "concurrent-refresh-interleaving" {
                switch poll {
                case 1:
                    screen = splashScreen
                    leaseValidDuringSplash.setValue(capturedLease.value?.isValid == true)
                case 2:
                    screen = trustScreen
                    if let lease = capturedLease.value, lease.isValid {
                        leaseValidDuringTrust.setValue(true)
                        // Simulate AgentPromptMonitor validating and consuming the one-shot trust lease.
                        try await lease.validate()
                        if let auth = lease.writeAuthorization {
                            try auth.perform {
                                trustConfirmed.setValue(true)
                            }
                        }
                    }
                default:
                    screen = splashScreen
                }
            } else {
                screen = splashScreen
                if poll == 1 {
                    leaseValidDuringSplash.setValue(capturedLease.value?.isValid == true)
                }
            }
            let inspection = await MainActor.run {
                AgentWorkflowComposerInspection.inspect(screen, composer: codexCore.workflowComposer)
            }
            return [
                AgentWorkflowObservation(
                    pluginID: "codex", processID: 700, processRuntimeID: "rt-700",
                    workspacePane: workspace, paneID: "%12", conversationID: "",
                    displayName: "work · Coder", workingDirectory: project.path,
                    capabilities: codexCore.workflowCapabilities,
                    readiness: inspection.readiness,
                    inputIssue: inspection.issue,
                    isStartupSplashSkeleton: inspection.isStartupSplashSkeleton
                ),
            ]
        }
        let workflowService = AgentWorkflowService(
            store: store,
            scan: { confirmed in
                await catalog.seedConfirmedConversations(confirmed)
                let entries = try await catalog.snapshotEntries(refresh: true)
                if scenario == "concurrent-refresh-interleaving", scanCount.value == 1 {
                    // Interleave a concurrent catalog refresh that prunes process 700
                    // right after Poll 1 captured the Codex splash skeleton.
                    pruneNextCatalogScan.setValue(true)
                    _ = try await catalog.snapshot(refresh: true)
                }
                return entries.map { entry in
                    var observation = AgentWorkflowObservation(entry.instance)
                    observation.isStartupSplashSkeleton = entry.isStartupSplashSkeleton
                    return observation
                }
            },
            schedule: { _ in }
        )

        let provisioned = try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self] = .init(
                resolve: { $0 },
                folderTrustIdentity: { _ in nil },
                list: { _ in throw CancellationError() },
                create: { _ in throw CancellationError() }
            )
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [:] }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("new-session") {
                    return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%12\n".utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((createSessionRow + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    if arguments.contains("#{pane_id}") {
                        return ProcessResult(exitCode: 0, stdout: Data("%12\n".utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((createSessionRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.agentWorkflowStore = store
            coordinator.agentRuntimeCatalog = catalog
            coordinator.agentWorkflowService = workflowService
            coordinator.tmuxService.workflowInputGate = gate
            coordinator.tmuxService.preparePromptFolderTrust = { context, _, _ in
                capturedLease.setValue(context.trustLease)
                return nil
            }
            coordinator.tmuxService.onAgentPromptLaunch = { _, _, _, _, _, _ in }
            return try await coordinator.provisionWorkflowRole(
                run: run,
                roleID: roleID,
                spec: spec,
                record: roleRecord,
                readyComposerSettleDelay: .milliseconds(80),
                readinessPollInterval: .milliseconds(15),
                verifyBeforeLaunch: { },
                onPaneCreated: { _, _, _ in }
            )
        }

        #expect(provisioned.instance.paneID == "%12")
        #expect(provisioned.instance.readiness == .ready)
        #expect(leaseValidDuringSplash.value)
        if scenario == "with-folder-access" || scenario == "concurrent-refresh-interleaving" {
            #expect(leaseValidDuringTrust.value)
            #expect(trustConfirmed.value)
            #expect(scanCount.value >= 3)
        } else {
            #expect(scanCount.value >= 2)
        }
        #expect(capturedLease.value?.isValid == false)
    }

    @Test(
        "Handoff delivery keeps its folder-trust lease valid through Codex's transient splash skeleton (including after helper-to-TUI startup transition) until Folder access is confirmed and post-trust readiness settles, and completes normally without a trust menu",
        arguments: ["with-folder-access", "after-helper-exec", "no-folder-access"]
    )
    func handoffDeliveryKeepsFolderTrustLeaseAliveThroughCodexSplashUntilFolderAccessSettles(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-handoff-splash-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AgentHandoffStore(directory: root.appendingPathComponent("handoff"))
        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sourceConversation = UUID().uuidString
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@0", currentPath: project.path,
            agentSession: .init(paneId: "%1", pluginID: "claude-code"), claudeSessionID: sourceConversation, workspaceIdentity: workspace
        )))
        let identity = AgentSessionIdentity(source: source, processID: "101", runtimeID: "src-rt")

        let codexCore = CodexPluginCore()
        let loadingScreen = codexStartupScreen(statusLine: "loading")
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let trustScreen = codexAsciiTrustScreen(project.path)
        let capturedLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        let leaseValidDuringSplash = LockIsolated(false)
        let leaseValidDuringTrust = LockIsolated(false)
        let delivered = LockIsolated(0)
        let polls = LockIsolated(0)

        let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in
            let poll = polls.withValue { value -> Int in
                value += 1
                return value
            }
            let screen: AgentWorkflowTerminalCapture
            var pid: Int32 = 800
            var runtimeID = "rt-800"
            var capabilityIssue: String?
            if scenario == "after-helper-exec" {
                switch poll {
                case 1:
                    // Unverified transient helper whose CLI invocation could not be read yet.
                    pid = 799
                    runtimeID = "rt-helper"
                    capabilityIssue = "Cannot inspect this Agent's CLI: transient"
                    screen = loadingScreen
                case 2:
                    screen = splashScreen
                    leaseValidDuringSplash.setValue(capturedLease.value?.isValid == true)
                case 3:
                    screen = trustScreen
                    leaseValidDuringTrust.setValue(capturedLease.value?.isValid == true)
                default:
                    screen = splashScreen
                }
            } else if scenario == "with-folder-access" {
                switch poll {
                case 1:
                    screen = splashScreen
                    leaseValidDuringSplash.setValue(capturedLease.value?.isValid == true)
                case 2:
                    screen = trustScreen
                    leaseValidDuringTrust.setValue(capturedLease.value?.isValid == true)
                default:
                    screen = splashScreen
                }
            } else {
                screen = splashScreen
                if poll == 1 {
                    leaseValidDuringSplash.setValue(capturedLease.value?.isValid == true)
                }
            }
            let inspection = await MainActor.run {
                AgentWorkflowComposerInspection.inspect(screen, composer: codexCore.workflowComposer)
            }
            return [
                AgentWorkflowObservation(
                    pluginID: "codex", processID: pid, processRuntimeID: runtimeID,
                    workspacePane: targetWorkspace, paneID: "%2", conversationID: "",
                    displayName: "Work · Codex", workingDirectory: project.path,
                    capabilities: capabilityIssue == nil ? codexCore.workflowCapabilities : nil,
                    readiness: capabilityIssue == nil ? inspection.readiness : .unavailable,
                    capabilityIssue: capabilityIssue,
                    inputIssue: inspection.issue,
                    isStartupSplashSkeleton: capabilityIssue == nil && inspection.isStartupSplashSkeleton
                ),
            ]
        }

        let service = AgentHandoffService(
            store: store,
            inspectSource: { _, _, _ in
                .init(
                    identity: identity,
                    exporter: StartupAutomationHandoffExporter(pluginID: "claude-code", conversationID: sourceConversation),
                    invocation: nil, displayName: "Claude Code", unavailableReason: nil
                )
            },
            targetPlugins: {
                [.init(pluginID: "codex", displayName: "Codex", core: codexCore, providers: [], defaultProviderID: nil)]
            },
            launchTarget: { _, _, _, _, _ in
                .init(paneID: "%2", workspacePane: targetWorkspace)
            },
            launchTargetWithLease: { _, _, _, _, _, lease in
                capturedLease.setValue(lease)
                #expect(lease?.isValid == true)
                return .init(paneID: "%2", workspacePane: targetWorkspace)
            },
            paneExists: { _, _ in true },
            discoverTarget: { paneID, expectedWorkspacePane, targetPluginID in
                let entries = try await catalog.snapshotEntries(refresh: true)
                guard
                    let entry = entries.first(where: { candidate in
                        candidate.instance.paneID == paneID
                            && candidate.instance.pluginID == targetPluginID
                            && (expectedWorkspacePane == nil || expectedWorkspacePane?.isSamePane(as: candidate.instance.workspacePane) == true)
                    }) else {
                    return .init(instance: nil, issue: "Waiting")
                }
                return .init(
                    instance: entry.instance,
                    issue: entry.instance.capabilityIssue ?? entry.instance.inputIssue,
                    isStartupSplashSkeleton: entry.isStartupSplashSkeleton
                )
            },
            sendMessage: { message, validate in
                try await validate()
                delivered.withValue { $0 += 1 }
                var accepted = message
                accepted.status = .running
                return accepted
            },
            lookupMessage: { _ in nil },
            authorizeReader: { _, _ in true },
            readinessTimeout: .seconds(2),
            readinessPollInterval: .milliseconds(15),
            readyComposerSettleDelay: .milliseconds(80)
        )
        try await service.start()
        let request = ForkAgentSession(requestID: UUID(), source: source, targetPluginID: "codex")
        let paneID = try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
        } operation: {
            try await service.execute(request, expectedWorkspacePane: workspace)
        }
        #expect(paneID == "%2")
        let record = try #require(try await store.record(forRequestID: request.requestID))
        await service.waitForDelivery(record.id)
        let final = try #require(try await store.record(id: record.id))
        #expect(final.stage == .accepted)
        #expect(leaseValidDuringSplash.value)
        if scenario == "with-folder-access" || scenario == "after-helper-exec" {
            #expect(leaseValidDuringTrust.value)
            #expect(polls.value >= (scenario == "after-helper-exec" ? 4 : 3))
        } else {
            #expect(polls.value >= 2)
        }
        #expect(final.targetProcessID == 800)
        #expect(final.targetProcessRuntimeID == "rt-800")
        #expect(capturedLease.value?.isValid == false)
        #expect(delivered.value == 1)
        await service.shutdown()
    }

    @Test(
        "Handoff delivery stops with zero writes and revokes folder trust when a replacement process takes over the pane during splash settling",
        arguments: ["replacement-splash", "replacement-conversation", "replacement-after-folder-access"]
    )
    func handoffDeliveryAbortsWithZeroWritesWhenTargetProcessIsReplacedDuringSplashSettle(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-handoff-replaced-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AgentHandoffStore(directory: root.appendingPathComponent("handoff"))
        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sourceConversation = UUID().uuidString
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@0", currentPath: project.path,
            agentSession: .init(paneId: "%1", pluginID: "claude-code"), claudeSessionID: sourceConversation, workspaceIdentity: workspace
        )))
        let identity = AgentSessionIdentity(source: source, processID: "101", runtimeID: "src-rt")

        let codexCore = CodexPluginCore()
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let trustScreen = codexAsciiTrustScreen(project.path)
        var conversationRows: [String] = [
            " ",
            "  >_ OpenAI Codex (v0.180.1)",
            "     \(project.path)",
            "  • Unrelated session output",
        ]
        while conversationRows.count < 21 {
            conversationRows.append(" ")
        }
        conversationRows.append("\u{1b}[1m›\u{1b}[22m \u{1b}[2mAsk Codex to do anything\u{1b}[22m")
        let conversationScreen = AgentWorkflowTerminalCapture(
            ansi: conversationRows.joined(separator: "\n") + "\n",
            width: 120, height: conversationRows.count, cursorX: 2, cursorY: 21,
            cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        )

        let capturedLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        let delivered = LockIsolated(0)
        let polls = LockIsolated(0)

        let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in
            let poll = polls.withValue { value -> Int in
                value += 1
                return value
            }
            let pid: Int32
            let runtimeID: String
            let conversationID: String
            let screen: AgentWorkflowTerminalCapture
            if poll == 1 {
                pid = 800
                runtimeID = "rt-A"
                conversationID = ""
                screen = splashScreen
            } else if scenario == "replacement-after-folder-access", poll == 2 {
                pid = 800
                runtimeID = "rt-A"
                conversationID = ""
                screen = trustScreen
            } else {
                // Replacement Codex process B takes over the same pane before A finishes settling.
                pid = 801
                runtimeID = "rt-B"
                conversationID = scenario == "replacement-conversation" ? UUID().uuidString : ""
                screen = scenario == "replacement-conversation" ? conversationScreen : splashScreen
            }
            let inspection = await MainActor.run {
                AgentWorkflowComposerInspection.inspect(screen, composer: codexCore.workflowComposer)
            }
            return [
                AgentWorkflowObservation(
                    pluginID: "codex", processID: pid, processRuntimeID: runtimeID,
                    workspacePane: targetWorkspace, paneID: "%2", conversationID: conversationID,
                    displayName: "Work · Codex", workingDirectory: project.path,
                    capabilities: codexCore.workflowCapabilities,
                    readiness: inspection.readiness,
                    inputIssue: inspection.issue,
                    isStartupSplashSkeleton: inspection.isStartupSplashSkeleton
                ),
            ]
        }

        let service = AgentHandoffService(
            store: store,
            inspectSource: { _, _, _ in
                .init(
                    identity: identity,
                    exporter: StartupAutomationHandoffExporter(pluginID: "claude-code", conversationID: sourceConversation),
                    invocation: nil, displayName: "Claude Code", unavailableReason: nil
                )
            },
            targetPlugins: {
                [.init(pluginID: "codex", displayName: "Codex", core: codexCore, providers: [], defaultProviderID: nil)]
            },
            launchTarget: { _, _, _, _, _ in
                .init(paneID: "%2", workspacePane: targetWorkspace)
            },
            launchTargetWithLease: { _, _, _, _, _, lease in
                capturedLease.setValue(lease)
                return .init(paneID: "%2", workspacePane: targetWorkspace)
            },
            paneExists: { _, _ in true },
            discoverTarget: { paneID, expectedWorkspacePane, targetPluginID in
                let entries = try await catalog.snapshotEntries(refresh: true)
                guard
                    let entry = entries.first(where: { candidate in
                        candidate.instance.paneID == paneID
                            && candidate.instance.pluginID == targetPluginID
                            && (expectedWorkspacePane == nil || expectedWorkspacePane?.isSamePane(as: candidate.instance.workspacePane) == true)
                    }) else {
                    return .init(instance: nil, issue: "Waiting")
                }
                return .init(
                    instance: entry.instance,
                    issue: entry.instance.capabilityIssue ?? entry.instance.inputIssue,
                    isStartupSplashSkeleton: entry.isStartupSplashSkeleton
                )
            },
            sendMessage: { _, _ in
                delivered.withValue { $0 += 1 }
                Issue.record("Must not deliver handoff context to replacement process")
                return nil
            },
            lookupMessage: { _ in nil },
            authorizeReader: { _, _ in true },
            readinessTimeout: .seconds(2),
            readinessPollInterval: .milliseconds(15),
            readyComposerSettleDelay: .milliseconds(80)
        )
        try await service.start()
        let request = ForkAgentSession(requestID: UUID(), source: source, targetPluginID: "codex")
        let paneID = try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
        } operation: {
            try await service.execute(request, expectedWorkspacePane: workspace)
        }
        #expect(paneID == "%2")
        let record = try #require(try await store.record(forRequestID: request.requestID))
        await service.waitForDelivery(record.id)
        let final = try #require(try await store.record(id: record.id))
        #expect(final.stage == .awaitingDelivery)
        #expect(final.targetProcessID == nil)
        #expect(final.targetProcessRuntimeID == nil)
        #expect(final.errorMessage?.contains("process changed") == true)
        #expect(capturedLease.value?.isValid == false)
        #expect(delivered.value == 0)
        await service.shutdown()
    }

    @Test(
        "Workflow role provisioning aborts and revokes folder trust when a replacement process takes over the pane during splash settling",
        arguments: ["replacement-splash", "replacement-conversation"]
    )
    func workflowProvisioningAbortsAndRevokesTrustLeaseWhenProcessIsReplacedDuringSplashSettle(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-wf-replaced-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID(), roleID = UUID(), creationID = UUID()
        let sessionID = UUID(), windowID = UUID(), paneUUID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "1:500", sessionID: sessionID, windowID: windowID, paneID: paneUUID)
        let sep = String(PaneInfo.fieldSeparator)
        let createSessionRow = [
            "%12", "work", "0", "0", "codex", project.path, "120", "36", "1", "Coder", "", "Coder",
            "1", "", "", "", "@1", "1:500", sessionID.uuidString, windowID.uuidString, paneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)

        let gate = AgentWorkflowInputGate()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflows.json"), hostID: hostID, inputGate: gate)
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID, input: .init(text: "Work"))
        var definition = AgentWorkflowDefinition(
            name: "Replaced Provision", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id,
            initialInput: .init(text: "Fix"),
            participants: [.init(agentInstanceID: roleID, name: "Coder")]
        )
        definition.usesRoles = true
        let spec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: project.path)
        definition.setLaunchSpec(spec, for: roleID)
        let now = Date()
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let startedRun = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let run = try await store.update(runID: startedRun.id) {
            _ = try $0.beginProvisioningRole(roleID: roleID, creationID: creationID, pluginID: "codex", workingDirectory: project.path, now: now)
        }
        let roleRecord = try #require(run.provisionedRoles?[roleID])

        let codexCore = CodexPluginCore()
        let splashScreen = codexStartupScreen(statusLine: project.path)
        var conversationRows: [String] = [
            " ",
            "  >_ OpenAI Codex (v0.180.1)",
            "     \(project.path)",
            "  • Replacement session output",
        ]
        while conversationRows.count < 21 {
            conversationRows.append(" ")
        }
        conversationRows.append("\u{1b}[1m›\u{1b}[22m \u{1b}[2mAsk Codex to do anything\u{1b}[22m")
        let conversationScreen = AgentWorkflowTerminalCapture(
            ansi: conversationRows.joined(separator: "\n") + "\n",
            width: 120, height: conversationRows.count, cursorX: 2, cursorY: 21,
            cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        )

        let capturedLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        let scanCount = LockIsolated(0)
        let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in
            let poll = scanCount.withValue { value -> Int in
                value += 1
                return value
            }
            let pid: Int32 = poll == 1 ? 700 : 701
            let runtimeID = poll == 1 ? "rt-700" : "rt-701"
            let screen = (poll > 1 && scenario == "replacement-conversation") ? conversationScreen : splashScreen
            let inspection = await MainActor.run {
                AgentWorkflowComposerInspection.inspect(screen, composer: codexCore.workflowComposer)
            }
            return [
                AgentWorkflowObservation(
                    pluginID: "codex", processID: pid, processRuntimeID: runtimeID,
                    workspacePane: workspace, paneID: "%12", conversationID: "",
                    displayName: "work · Coder", workingDirectory: project.path,
                    capabilities: codexCore.workflowCapabilities,
                    readiness: inspection.readiness,
                    inputIssue: inspection.issue,
                    isStartupSplashSkeleton: inspection.isStartupSplashSkeleton
                ),
            ]
        }
        let workflowService = AgentWorkflowService(
            store: store,
            scan: { confirmed in
                await catalog.seedConfirmedConversations(confirmed)
                return try await catalog.snapshotEntries(refresh: true).map { entry in
                    var observation = AgentWorkflowObservation(entry.instance)
                    observation.isStartupSplashSkeleton = entry.isStartupSplashSkeleton
                    return observation
                }
            },
            schedule: { _ in }
        )

        do {
            _ = try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[RoomDirectoryClient.self] = .init(
                    resolve: { $0 },
                    folderTrustIdentity: { _ in nil },
                    list: { _ in throw CancellationError() },
                    create: { _ in throw CancellationError() }
                )
                $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [:] }
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    if arguments.contains("new-session") {
                        return ProcessResult(exitCode: 0, stdout: Data("1:500\u{1f}%12\n".utf8), stderr: Data())
                    }
                    if arguments.contains("list-panes") {
                        if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data((createSessionRow + "\n").utf8), stderr: Data())
                    }
                    if arguments.contains("display-message") {
                        if arguments.contains("#{pane_id}") {
                            return ProcessResult(exitCode: 0, stdout: Data("%12\n".utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data((createSessionRow + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let coordinator = AppCoordinator()
                let registry = PluginRegistry()
                registry.installCoreForTesting("codex", core: codexCore)
                coordinator.pluginRegistry = registry
                coordinator.agentWorkflowStore = store
                coordinator.agentRuntimeCatalog = catalog
                coordinator.agentWorkflowService = workflowService
                coordinator.tmuxService.workflowInputGate = gate
                coordinator.tmuxService.preparePromptFolderTrust = { context, _, _ in
                    capturedLease.setValue(context.trustLease)
                    return nil
                }
                coordinator.tmuxService.onAgentPromptLaunch = { _, _, _, _, _, _ in }
                return try await coordinator.provisionWorkflowRole(
                    run: run,
                    roleID: roleID,
                    spec: spec,
                    record: roleRecord,
                    readyComposerSettleDelay: .milliseconds(80),
                    readinessPollInterval: .milliseconds(15),
                    verifyBeforeLaunch: { },
                    onPaneCreated: { _, _, _ in }
                )
            }
            Issue.record("Expected workflow provisioning to reject replacement process")
        } catch let error as AgentWorkflowError {
            #expect(error.localizedDescription.contains("process changed"))
        }
        #expect(capturedLease.value?.isValid == false)
    }

    @Test("AgentMessageAutoResume.waitForReady waits through Codex's bare startup splash skeleton so Folder access is confirmed before returning")
    func autoResumeWaitForReadyWaitsThroughCodexSplashSkeletonSoFolderAccessIsConfirmed() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-waitforready-splash-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let conversationID = UUID().uuidString
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let original = AgentWorkflowInstance(
            hostID: UUID(), pluginID: "codex", processID: 100, processRuntimeID: "rt-old",
            workspacePane: workspace, paneID: "%15", conversationID: conversationID,
            displayName: "Codex", workingDirectory: root.path, capabilities: nil, readiness: .ready
        )
        let resumed = AgentWorkflowInstance(
            id: original.id, hostID: original.hostID, pluginID: "codex", processID: 210, processRuntimeID: "rt-new",
            workspacePane: workspace, paneID: "%15", conversationID: conversationID,
            displayName: "Codex", workingDirectory: root.path, capabilities: CodexPluginCore().workflowCapabilities, readiness: .unavailable
        )
        let resumedBinding = try #require(AgentProcessBinding(
            paneID: "%15", workspacePane: workspace,
            detected: .init(path: root.path, pluginID: "codex", processIDs: ["210"]),
            runtimeID: { _ in "rt-new" }
        ))

        let codexCore = CodexPluginCore()
        let splashScreen = codexStartupScreen(statusLine: root.path)
        let trustScreen = codexAsciiTrustScreen(root.path)
        let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%15")
        let promptGuard = AgentResumePromptGuard(readyComposerSettleDelay: .milliseconds(300))
        let tick = LockIsolated(0)
        let trustWrites = LockIsolated(0)

        let live = try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: ["resume", conversationID, "-C", root.path])
            }
        } operation: {
            try await AgentMessageAutoResume.waitForReady(
                original,
                timeout: .seconds(3),
                readyComposerSettleDelay: .milliseconds(120),
                validate: { try gate.validate(claim) },
                startupPrompts: [.trustFolder],
                handleStartup: { pending in
                    let step = tick.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    let screen = step == 2 ? trustScreen : splashScreen
                    return try await promptGuard.handleIfPresent(
                        original: original, provider: codexCore, pending: pending,
                        folderTrustMode: .resume(conversationID: conversationID),
                        authorizeFolder: { _ in true }, verifyFolder: { _ in true },
                        gate: gate, claim: claim, validate: { },
                        capture: { .init(binding: resumedBinding, directory: root.path, terminal: screen) },
                        send: { action, _, inputClaim, _ in
                            #expect(action == .trustFolder)
                            try gate.perform(inputClaim) { trustWrites.withValue { $0 += 1 } }
                        }
                    )
                },
                snapshot: { [resumed] },
                inspectStartup: { candidate in
                    let screen = (tick.value == 2 && trustWrites.value == 0) ? trustScreen : splashScreen
                    let inspection = await MainActor.run {
                        AgentWorkflowComposerInspection.inspect(screen, composer: codexCore.workflowComposer)
                    }
                    var updated = candidate
                    updated.readiness = inspection.readiness
                    updated.inputIssue = inspection.issue
                    return .init(instance: updated, isStartupSplashSkeleton: inspection.isStartupSplashSkeleton)
                }
            )
        }
        #expect(live.processRuntimeID == "rt-new")
        #expect(live.readiness == .ready)
        #expect(trustWrites.value == 1)
    }

    @Test(
        "AgentMessageAutoResume.waitForReady aborts when the resumed process is replaced during splash settling",
        arguments: ["replacement-splash", "replacement-conversation"]
    )
    func autoResumeWaitForReadyAbortsWhenResumedProcessIsReplacedDuringSplashSettle(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-waitforready-replaced-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let conversationID = UUID().uuidString
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let original = AgentWorkflowInstance(
            hostID: UUID(), pluginID: "codex", processID: 100, processRuntimeID: "rt-old",
            workspacePane: workspace, paneID: "%15", conversationID: conversationID,
            displayName: "Codex", workingDirectory: root.path, capabilities: nil, readiness: .ready
        )
        let resumedA = AgentWorkflowInstance(
            id: original.id, hostID: original.hostID, pluginID: "codex", processID: 210, processRuntimeID: "rt-A",
            workspacePane: workspace, paneID: "%15", conversationID: conversationID,
            displayName: "Codex", workingDirectory: root.path, capabilities: CodexPluginCore().workflowCapabilities, readiness: .unavailable
        )
        let resumedB = AgentWorkflowInstance(
            id: original.id, hostID: original.hostID, pluginID: "codex", processID: 211, processRuntimeID: "rt-B",
            workspacePane: workspace, paneID: "%15", conversationID: conversationID,
            displayName: "Codex", workingDirectory: root.path, capabilities: CodexPluginCore().workflowCapabilities, readiness: .unavailable
        )

        let codexCore = CodexPluginCore()
        let splashScreen = codexStartupScreen(statusLine: root.path)
        var conversationRows: [String] = [
            " ",
            "  >_ OpenAI Codex (v0.180.1)",
            "     \(root.path)",
            "  • Replacement session output",
        ]
        while conversationRows.count < 21 {
            conversationRows.append(" ")
        }
        conversationRows.append("\u{1b}[1m›\u{1b}[22m \u{1b}[2mAsk Codex to do anything\u{1b}[22m")
        let conversationScreen = AgentWorkflowTerminalCapture(
            ansi: conversationRows.joined(separator: "\n") + "\n",
            width: 120, height: conversationRows.count, cursorX: 2, cursorY: 21,
            cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        )
        let poll = LockIsolated(0)

        do {
            _ = try await AgentMessageAutoResume.waitForReady(
                original,
                timeout: .seconds(2),
                readyComposerSettleDelay: .milliseconds(300),
                validate: { },
                startupPrompts: [],
                snapshot: {
                    let n = poll.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    return [n == 1 ? resumedA : resumedB]
                },
                inspectStartup: { candidate in
                    let screen = (candidate.processRuntimeID == "rt-B" && scenario == "replacement-conversation")
                        ? conversationScreen
                        : splashScreen
                    let inspection = await MainActor.run {
                        AgentWorkflowComposerInspection.inspect(screen, composer: codexCore.workflowComposer)
                    }
                    var updated = candidate
                    updated.readiness = inspection.readiness
                    updated.inputIssue = inspection.issue
                    return .init(instance: updated, isStartupSplashSkeleton: inspection.isStartupSplashSkeleton)
                }
            )
            Issue.record("Expected waitForReady to abort when replacement process appeared")
        } catch let error as AgentRestartError {
            #expect(error.localizedDescription.contains("resumed Agent changed"))
        }
    }

    @Test("scanWorkflowInstances skips live Codex app-server helper across Python execv so Handoff pins the real Codex TUI and succeeds")
    func scanWorkflowInstancesFiltersCodexHelperAcrossExecvSoHandoffSucceeds() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-scan-execv-handoff-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let sessionID = UUID(), windowID = UUID(), paneUUID = UUID()
        let sourceWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: windowID, paneID: paneUUID)
        let sourceConversation = UUID().uuidString
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@0", currentPath: project.path,
            agentSession: .init(paneId: "%1", pluginID: "claude-code"), claudeSessionID: sourceConversation, workspaceIdentity: sourceWorkspace
        )))
        let identity = AgentSessionIdentity(source: source, processID: "101", runtimeID: "src-rt")

        let sep = String(PaneInfo.fieldSeparator)
        let paneMetaRow = ["%20", "100", "codex", "0", "1:100", project.path].joined(separator: sep)
        let targetRow = [
            "%20", "Work", "0", "0", "codex", project.path, "120", "24", "1", "Codex", "", "Codex",
            "1", "", "", "", "@2", "1:100", sessionID.uuidString, windowID.uuidString, paneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let targetPane = PaneState(
            paneId: "%20", sessionName: "Work", tmuxWindowId: "@2",
            currentPath: project.path, windowName: "Codex", workspaceIdentity: targetWorkspace
        )

        let codexCore = CodexPluginCore()
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let trustScreen = codexAsciiTrustScreen(project.path)
        let splashOutput = "120\u{1f}\(splashScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + splashScreen.ansi
        let trustOutput = "120\u{1f}\(trustScreen.height)\u{1f}1\u{1f}20\u{1f}0\u{1f}1\u{1f}0\u{1f}codex\n" + trustScreen.ansi

        let psPhase = LockIsolated(0)
        let captureCalls = LockIsolated(0)
        let capturedLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        let leaseValidDuringTrust = LockIsolated(false)
        let delivered = LockIsolated(0)
        let helperObservationSkipped = LockIsolated(false)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                switch pid {
                case "301": return "501:301:11:0" // app-server stays alive across execv
                case "200": return "501:200:12:0" // real Codex TUI
                default: return nil
                }
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { pid, _ in
                if pid == "301" {
                    return .init(
                        executable: "/opt/homebrew/bin/codex",
                        arguments: ["--dangerously-bypass-hook-trust", "app-server", "--listen", "unix:///tmp/cx/control.sock"],
                        version: "codex-cli 0.180.1"
                    )
                }
                return .init(
                    executable: "/opt/homebrew/bin/codex",
                    arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"],
                    version: "codex-cli 0.180.1"
                )
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let phase = psPhase.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    // Phase 1: native_chat.py running live app-server child (PID 301) before execv.
                    // Phase 2+: Python (PID 200) execv'd into real Codex TUI while PID 301 stays alive.
                    let ps = phase == 1
                        ? "PID PPID COMM\n100 1 zsh\n200 100 Python\n301 200 /opt/homebrew/bin/codex\n"
                        : "PID PPID COMM\n100 1 zsh\n200 100 /opt/homebrew/bin/codex\n301 200 /opt/homebrew/bin/codex\n"
                    return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    let n = captureCalls.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    if n == 2 {
                        leaseValidDuringTrust.setValue(capturedLease.value?.isValid == true)
                        return ProcessResult(exitCode: 0, stdout: Data(trustOutput.utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    let output = arguments.contains(where: { $0.contains("pane_pid") }) ? paneMetaRow : targetRow
                    return ProcessResult(exitCode: 0, stdout: Data((output + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([targetPane])

            let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                let observations = try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                if psPhase.value == 1 {
                    #expect(observations.isEmpty)
                    helperObservationSkipped.setValue(true)
                }
                return observations
            }
            coordinator.agentRuntimeCatalog = catalog

            let store = AgentHandoffStore(directory: root.appendingPathComponent("handoff"))
            let service = AgentHandoffService(
                store: store,
                inspectSource: { _, _, _ in
                    .init(
                        identity: identity,
                        exporter: StartupAutomationHandoffExporter(pluginID: "claude-code", conversationID: sourceConversation),
                        invocation: nil, displayName: "Claude Code", unavailableReason: nil
                    )
                },
                targetPlugins: {
                    [.init(pluginID: "codex", displayName: "Codex", core: codexCore, providers: [], defaultProviderID: nil)]
                },
                launchTarget: { _, _, _, _, _ in
                    .init(paneID: "%20", workspacePane: targetWorkspace)
                },
                launchTargetWithLease: { _, _, _, _, _, lease in
                    capturedLease.setValue(lease)
                    return .init(paneID: "%20", workspacePane: targetWorkspace)
                },
                paneExists: { _, _ in true },
                discoverTarget: { paneID, expectedWorkspacePane, targetPluginID in
                    let entries = try await catalog.snapshotEntries(refresh: true)
                    guard
                        let entry = entries.first(where: { candidate in
                            candidate.instance.paneID == paneID
                                && candidate.instance.pluginID == targetPluginID
                                && (expectedWorkspacePane == nil || expectedWorkspacePane?.isSamePane(as: candidate.instance.workspacePane) == true)
                        }) else {
                        return .init(instance: nil, issue: "Waiting")
                    }
                    return .init(
                        instance: entry.instance,
                        issue: entry.instance.capabilityIssue ?? entry.instance.inputIssue,
                        isStartupSplashSkeleton: entry.isStartupSplashSkeleton
                    )
                },
                sendMessage: { message, validate in
                    try await validate()
                    delivered.withValue { $0 += 1 }
                    var accepted = message
                    accepted.status = .running
                    return accepted
                },
                lookupMessage: { _ in nil },
                authorizeReader: { _, _ in true },
                readinessTimeout: .seconds(3),
                readinessPollInterval: .milliseconds(15),
                readyComposerSettleDelay: .milliseconds(80)
            )
            try await service.start()
            let request = ForkAgentSession(requestID: UUID(), source: source, targetPluginID: "codex")
            _ = try await service.execute(request, expectedWorkspacePane: sourceWorkspace)
            let record = try #require(try await store.record(forRequestID: request.requestID))
            await service.waitForDelivery(record.id)
            let final = try #require(try await store.record(id: record.id))
            #expect(helperObservationSkipped.value)
            #expect(leaseValidDuringTrust.value)
            #expect(final.stage == .accepted)
            #expect(final.targetProcessID == 200)
            #expect(final.targetProcessRuntimeID == "501:200:12:0")
            #expect(delivered.value == 1)
            #expect(capturedLease.value?.isValid == false)
            await service.shutdown()
        }
    }

    @Test("scanWorkflowInstances and inspectWorkflowInputDetailed reject a ready capture when outermost pane process ownership switches during settledCapture while the prior PID remains alive")
    func scanWorkflowInstancesAndInspectInputRejectOutermostProcessSwitchDuringSettledCapture() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-ownership-reverify-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let sessionID = UUID(), windowID = UUID(), paneUUID = UUID()
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: windowID, paneID: paneUUID)
        let sep = String(PaneInfo.fieldSeparator)
        let paneMetaRow = ["%21", "100", "codex", "0", "1:100", project.path].joined(separator: sep)
        let targetRow = [
            "%21", "Work", "0", "0", "codex", project.path, "120", "24", "1", "Codex", "", "Codex",
            "1", "", "", "", "@3", "1:100", sessionID.uuidString, windowID.uuidString, paneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let targetPane = PaneState(
            paneId: "%21", sessionName: "Work", tmuxWindowId: "@3",
            currentPath: project.path, windowName: "Codex", workspaceIdentity: targetWorkspace
        )

        let codexCore = CodexPluginCore()
        let loadingScreen = codexStartupScreen(statusLine: "loading")
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let loadingOutput = "120\u{1f}\(loadingScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + loadingScreen.ansi
        let splashOutput = "120\u{1f}\(splashScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + splashScreen.ansi

        let switchedToReplacement = LockIsolated(false)
        let simulateHelperPID = LockIsolated(false)

        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                switch pid {
                case "700": return "501:700:10:0" // Stays alive even after PID 701 becomes outermost.
                case "701": return "501:701:11:0"
                case "301": return "501:301:12:0"
                default: return nil
                }
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { pid, _ in
                if pid == "301" {
                    return .init(
                        executable: "/opt/homebrew/bin/codex",
                        arguments: ["app-server", "--listen", "unix:///tmp/cx/control.sock"],
                        version: "codex-cli 0.180.1"
                    )
                }
                return .init(
                    executable: "/opt/homebrew/bin/codex",
                    arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"],
                    version: "codex-cli 0.180.1"
                )
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let ps: String
                    if simulateHelperPID.value {
                        ps = "PID PPID COMM\n100 1 zsh\n200 100 Python\n301 200 /opt/homebrew/bin/codex\n"
                    } else if switchedToReplacement.value {
                        // PID 701 is now outermost while PID 700 remains alive as a child.
                        ps = "PID PPID COMM\n100 1 zsh\n701 100 /opt/homebrew/bin/codex\n700 701 /opt/homebrew/bin/codex\n"
                    } else {
                        ps = "PID PPID COMM\n100 1 zsh\n700 100 /opt/homebrew/bin/codex\n"
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    if !switchedToReplacement.value {
                        // First settledCapture poll sees `.unavailable`, then outermost switches before retry.
                        switchedToReplacement.setValue(true)
                        return ProcessResult(exitCode: 0, stdout: Data(loadingOutput.utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    let output = arguments.contains(where: { $0.contains("pane_pid") }) ? paneMetaRow : targetRow
                    return ProcessResult(exitCode: 0, stdout: Data((output + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([targetPane])
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in [] }

            // 1. scanWorkflowInstances must throw AgentWorkflowCatalogChanged instead of pairing PID 700 with PID 701's ready splash.
            await #expect(throws: AgentWorkflowCatalogChanged.self) {
                _ = try await coordinator.scanWorkflowInstances(previous: [], hostID: hostID)
            }

            // 2. Sibling inspectWorkflowInputDetailed must also reject an outermost switch during settledCapture.
            switchedToReplacement.setValue(false)
            let instance700 = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 700, processRuntimeID: "501:700:10:0",
                workspacePane: targetWorkspace, paneID: "%21", conversationID: "",
                displayName: "Work · Codex", workingDirectory: project.path,
                capabilities: codexCore.workflowCapabilities, readiness: .unavailable
            )
            await #expect(throws: AgentWorkflowInspectionUnavailable.self) {
                _ = try await coordinator.inspectWorkflowInputDetailed(instance700)
            }

            // 3. Sibling inspectWorkflowInstance must reject Codex app-server helper as unavailable.
            simulateHelperPID.setValue(true)
            let helperInstance = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 301, processRuntimeID: "501:301:12:0",
                workspacePane: targetWorkspace, paneID: "%21", conversationID: "",
                displayName: "Work · Codex", workingDirectory: project.path,
                capabilities: codexCore.workflowCapabilities, readiness: .unavailable
            )
            await #expect(throws: AgentWorkflowInspectionUnavailable.self) {
                _ = try await coordinator.inspectWorkflowInstance(helperInstance)
            }
        }
    }

    @Test(
        "Replacing real interactive Codex process A with B during the very first settledCapture still aborts Handoff with zero writes and rejects binding B in Workflow provisioning on continued polling",
        arguments: ["a-stays-alive", "a-exits", "a-stays-alive-recheck-fails"]
    )
    func firstScanProcessReplacementDuringSettledCaptureAbortsHandoffAndWorkflowProvisioning(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-first-scan-replace-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let sessionID = UUID(), windowID = UUID(), paneUUID = UUID()
        let sourceWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: windowID, paneID: paneUUID)
        let sourceConversation = UUID().uuidString
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@0", currentPath: project.path,
            agentSession: .init(paneId: "%1", pluginID: "claude-code"), claudeSessionID: sourceConversation, workspaceIdentity: sourceWorkspace
        )))
        let identity = AgentSessionIdentity(source: source, processID: "101", runtimeID: "src-rt")

        let sep = String(PaneInfo.fieldSeparator)
        let paneMetaRow = ["%22", "100", "codex", "0", "1:100", project.path].joined(separator: sep)
        let targetRow = [
            "%22", "Work", "0", "0", "codex", project.path, "120", "24", "1", "Codex", "", "Codex",
            "1", "", "", "", "@4", "1:100", sessionID.uuidString, windowID.uuidString, paneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let targetPane = PaneState(
            paneId: "%22", sessionName: "Work", tmuxWindowId: "@4",
            currentPath: project.path, windowName: "Codex", workspaceIdentity: targetWorkspace
        )

        let codexCore = CodexPluginCore()
        let loadingScreen = codexStartupScreen(statusLine: "loading")
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let loadingOutput = "120\u{1f}\(loadingScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + loadingScreen.ansi
        let splashOutput = "120\u{1f}\(splashScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + splashScreen.ansi

        // 1. Handoff: A -> B mid-first-scan settledCapture, then continued polling sees B.
        let handoffSwitched = LockIsolated(false)
        let handoffRecheckFailedOnce = LockIsolated(false)
        let handoffCatalogChangedObservedA = LockIsolated(false)
        let handoffDelivered = LockIsolated(0)
        let handoffLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                switch pid {
                case "700":
                    return (scenario == "a-exits" && handoffSwitched.value) ? nil : "501:700:10:0"
                case "701":
                    return "501:701:11:0"
                default:
                    return nil
                }
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"], version: "codex-cli 0.180.1")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    if scenario == "a-stays-alive-recheck-fails", handoffSwitched.value, !handoffRecheckFailedOnce.value {
                        handoffRecheckFailedOnce.setValue(true)
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("transient ps failure\n".utf8))
                    }
                    let ps: String
                    if handoffSwitched.value {
                        ps = scenario == "a-exits"
                            ? "PID PPID COMM\n100 1 zsh\n701 100 /opt/homebrew/bin/codex\n"
                            : "PID PPID COMM\n100 1 zsh\n701 100 /opt/homebrew/bin/codex\n700 701 /opt/homebrew/bin/codex\n"
                    } else {
                        ps = "PID PPID COMM\n100 1 zsh\n700 100 /opt/homebrew/bin/codex\n"
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    if !handoffSwitched.value {
                        handoffSwitched.setValue(true)
                        return ProcessResult(exitCode: 0, stdout: Data(loadingOutput.utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    let output = arguments.contains(where: { $0.contains("pane_pid") }) ? paneMetaRow : targetRow
                    return ProcessResult(exitCode: 0, stdout: Data((output + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([targetPane])
            let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                do {
                    return try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                } catch let changed as AgentWorkflowCatalogChanged {
                    if changed.observedByPane["%22"]?.processID == 700 {
                        handoffCatalogChangedObservedA.setValue(true)
                    }
                    throw changed
                }
            }
            coordinator.agentRuntimeCatalog = catalog

            let store = AgentHandoffStore(directory: root.appendingPathComponent("handoff-\(scenario)"))
            let service = AgentHandoffService(
                store: store,
                inspectSource: { _, _, _ in
                    .init(
                        identity: identity,
                        exporter: StartupAutomationHandoffExporter(pluginID: "claude-code", conversationID: sourceConversation),
                        invocation: nil, displayName: "Claude Code", unavailableReason: nil
                    )
                },
                targetPlugins: {
                    [.init(pluginID: "codex", displayName: "Codex", core: codexCore, providers: [], defaultProviderID: nil)]
                },
                launchTarget: { _, _, _, _, _ in .init(paneID: "%22", workspacePane: targetWorkspace) },
                launchTargetWithLease: { _, _, _, _, _, lease in
                    handoffLease.setValue(lease)
                    return .init(paneID: "%22", workspacePane: targetWorkspace)
                },
                paneExists: { _, _ in true },
                discoverTarget: { paneID, expectedWorkspacePane, targetPluginID in
                    let entries = try await catalog.snapshotEntries(refresh: true)
                    guard
                        let entry = entries.first(where: { candidate in
                            candidate.instance.paneID == paneID
                                && candidate.instance.pluginID == targetPluginID
                                && (expectedWorkspacePane == nil || expectedWorkspacePane?.isSamePane(as: candidate.instance.workspacePane) == true)
                        }) else {
                        return .init(instance: nil, issue: "Waiting")
                    }
                    return .init(
                        instance: entry.instance,
                        issue: entry.instance.capabilityIssue ?? entry.instance.inputIssue,
                        isStartupSplashSkeleton: entry.isStartupSplashSkeleton
                    )
                },
                sendMessage: { _, _ in
                    handoffDelivered.withValue { $0 += 1 }
                    Issue.record("Must not deliver handoff context to replacement process B")
                    return nil
                },
                lookupMessage: { _ in nil },
                authorizeReader: { _, _ in true },
                readinessTimeout: .seconds(3),
                readinessPollInterval: .milliseconds(15),
                readyComposerSettleDelay: .milliseconds(80)
            )
            try await service.start()
            let request = ForkAgentSession(requestID: UUID(), source: source, targetPluginID: "codex")
            _ = try await service.execute(request, expectedWorkspacePane: sourceWorkspace)
            let record = try #require(try await store.record(forRequestID: request.requestID))
            await service.waitForDelivery(record.id)
            let final = try #require(try await store.record(id: record.id))
            #expect(handoffCatalogChangedObservedA.value)
            #expect(scenario != "a-stays-alive-recheck-fails" || handoffRecheckFailedOnce.value)
            #expect(final.stage == .awaitingDelivery)
            #expect(final.targetProcessID == nil)
            #expect(final.targetProcessRuntimeID == nil)
            #expect(final.errorMessage?.contains("process changed") == true)
            #expect(handoffDelivered.value == 0)
            #expect(handoffLease.value?.isValid == false)
            await service.shutdown()
        }

        // 2. Workflow provisioning: A -> B mid-first-scan settledCapture, then rescan sees B and rejects it.
        let wfSwitched = LockIsolated(false)
        let wfRecheckFailedOnce = LockIsolated(false)
        let wfCatalogChangedObservedA = LockIsolated(false)
        let wfLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        let gate = AgentWorkflowInputGate()
        let wfStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("wf-\(scenario).json"), hostID: hostID, inputGate: gate)
        let roleID = UUID(), creationID = UUID()
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID, input: .init(text: "Work"))
        var definition = AgentWorkflowDefinition(
            name: "First Scan Replace", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id,
            initialInput: .init(text: "Fix"),
            participants: [.init(agentInstanceID: roleID, name: "Coder")]
        )
        definition.usesRoles = true
        let spec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: project.path)
        definition.setLaunchSpec(spec, for: roleID)
        let now = Date()
        let savedDef = try await wfStore.saveDefinition(definition, expectedRevision: nil)
        let startedRun = try await wfStore.start(
            definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
            now: now, authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let wfRun = try await wfStore.update(runID: startedRun.id) {
            _ = try $0.beginProvisioningRole(roleID: roleID, creationID: creationID, pluginID: "codex", workingDirectory: project.path, now: now)
        }
        let roleRecord = try #require(wfRun.provisionedRoles?[roleID])

        do {
            _ = try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[RoomDirectoryClient.self] = .init(
                    resolve: { $0 },
                    folderTrustIdentity: { _ in nil },
                    list: { _ in throw CancellationError() },
                    create: { _ in throw CancellationError() }
                )
                $0[AgentSessionIdentityClient.self] = .previewValue
                $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                    switch pid {
                    case "700":
                        return (scenario == "a-exits" && wfSwitched.value) ? nil : "501:700:10:0"
                    case "701":
                        return "501:701:11:0"
                    default:
                        return nil
                    }
                }
                $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                    .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"], version: "codex-cli 0.180.1")
                }
                $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [:] }
                $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                    if executable == "/bin/ps" {
                        if scenario == "a-stays-alive-recheck-fails", wfSwitched.value, !wfRecheckFailedOnce.value {
                            wfRecheckFailedOnce.setValue(true)
                            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("transient ps failure\n".utf8))
                        }
                        let ps: String
                        if wfSwitched.value {
                            ps = scenario == "a-exits"
                                ? "PID PPID COMM\n100 1 zsh\n701 100 /opt/homebrew/bin/codex\n"
                                : "PID PPID COMM\n100 1 zsh\n701 100 /opt/homebrew/bin/codex\n700 701 /opt/homebrew/bin/codex\n"
                        } else {
                            ps = "PID PPID COMM\n100 1 zsh\n700 100 /opt/homebrew/bin/codex\n"
                        }
                        return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                    }
                    if arguments.contains("new-session") {
                        return ProcessResult(exitCode: 0, stdout: Data("1:100\u{1f}%22\n".utf8), stderr: Data())
                    }
                    if arguments.joined(separator: " ").contains("capture-pane") {
                        if !wfSwitched.value {
                            wfSwitched.setValue(true)
                            return ProcessResult(exitCode: 0, stdout: Data(loadingOutput.utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                    }
                    if arguments.contains("list-panes") {
                        if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                        }
                        let output = arguments.contains(where: { $0.contains("pane_pid") }) ? paneMetaRow : targetRow
                        return ProcessResult(exitCode: 0, stdout: Data((output + "\n").utf8), stderr: Data())
                    }
                    if arguments.contains("display-message") {
                        if arguments.contains("#{pane_id}") {
                            return ProcessResult(exitCode: 0, stdout: Data("%22\n".utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let coordinator = AppCoordinator()
                let registry = PluginRegistry()
                registry.installCoreForTesting("codex", core: codexCore)
                coordinator.pluginRegistry = registry
                coordinator.windowManager.setPaneStatesForPreview([targetPane])
                coordinator.agentWorkflowStore = wfStore
                let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                    do {
                        return try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                    } catch let changed as AgentWorkflowCatalogChanged {
                        if changed.observedByPane["%22"]?.processID == 700 {
                            wfCatalogChangedObservedA.setValue(true)
                        }
                        throw changed
                    }
                }
                coordinator.agentRuntimeCatalog = catalog
                coordinator.agentWorkflowService = AgentWorkflowService(
                    store: wfStore,
                    scan: { confirmed in
                        await catalog.seedConfirmedConversations(confirmed)
                        return try await catalog.snapshotEntries(refresh: true).map { entry in
                            var observation = AgentWorkflowObservation(entry.instance)
                            observation.isStartupSplashSkeleton = entry.isStartupSplashSkeleton
                            return observation
                        }
                    },
                    schedule: { _ in }
                )
                coordinator.tmuxService.workflowInputGate = gate
                coordinator.tmuxService.preparePromptFolderTrust = { context, _, _ in
                    wfLease.setValue(context.trustLease)
                    return nil
                }
                coordinator.tmuxService.onAgentPromptLaunch = { _, _, _, _, _, _ in }
                return try await coordinator.provisionWorkflowRole(
                    run: wfRun, roleID: roleID, spec: spec, record: roleRecord,
                    readyComposerSettleDelay: .milliseconds(80),
                    readinessPollInterval: .milliseconds(15),
                    verifyBeforeLaunch: { },
                    onPaneCreated: { _, _, _ in }
                )
            }
            Issue.record("Expected workflow provisioning to reject replacement process B after first-scan A -> B")
        } catch let error as AgentWorkflowError {
            #expect(error.localizedDescription.contains("process changed"))
        }
        #expect(wfCatalogChangedObservedA.value)
        #expect(scenario != "a-stays-alive-recheck-fails" || wfRecheckFailedOnce.value)
        #expect(wfLease.value?.isValid == false)
    }

    @Test("A transient final ownership recheck failure without replacement still preserves process A and succeeds on retry")
    func transientFinalRecheckFailureWithoutReplacementSucceedsOnRetry() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-recheck-transient-ok-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let sessionID = UUID(), windowID = UUID(), paneUUID = UUID()
        let sourceWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: windowID, paneID: paneUUID)
        let sourceConversation = UUID().uuidString
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@0", currentPath: project.path,
            agentSession: .init(paneId: "%1", pluginID: "claude-code"), claudeSessionID: sourceConversation, workspaceIdentity: sourceWorkspace
        )))
        let identity = AgentSessionIdentity(source: source, processID: "101", runtimeID: "src-rt")

        let sep = String(PaneInfo.fieldSeparator)
        let paneMetaRow = ["%23", "100", "codex", "0", "1:100", project.path].joined(separator: sep)
        let targetRow = [
            "%23", "Work", "0", "0", "codex", project.path, "120", "24", "1", "Codex", "", "Codex",
            "1", "", "", "", "@4", "1:100", sessionID.uuidString, windowID.uuidString, paneUUID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let targetPane = PaneState(
            paneId: "%23", sessionName: "Work", tmuxWindowId: "@4",
            currentPath: project.path, windowName: "Codex", workspaceIdentity: targetWorkspace
        )

        let codexCore = CodexPluginCore()
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let splashOutput = "120\u{1f}\(splashScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + splashScreen.ansi
        let psCalls = LockIsolated(0)
        let observedOnRecheckFailure = LockIsolated(false)
        let delivered = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                pid == "700" ? "501:700:10:0" : nil
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"], version: "codex-cli 0.180.1")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let count = psCalls.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    // Call 2 is the first scan's final ownership recheck; fail it once transiently.
                    if count == 2 {
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("transient ps failure\n".utf8))
                    }
                    return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n100 1 zsh\n700 100 /opt/homebrew/bin/codex\n".utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    let output = arguments.contains(where: { $0.contains("pane_pid") }) ? paneMetaRow : targetRow
                    return ProcessResult(exitCode: 0, stdout: Data((output + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([targetPane])
            let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                do {
                    return try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                } catch let changed as AgentWorkflowCatalogChanged {
                    if changed.observedByPane["%23"]?.processID == 700 {
                        observedOnRecheckFailure.setValue(true)
                    }
                    throw changed
                }
            }
            coordinator.agentRuntimeCatalog = catalog

            let store = AgentHandoffStore(directory: root.appendingPathComponent("handoff"))
            let service = AgentHandoffService(
                store: store,
                inspectSource: { _, _, _ in
                    .init(
                        identity: identity,
                        exporter: StartupAutomationHandoffExporter(pluginID: "claude-code", conversationID: sourceConversation),
                        invocation: nil, displayName: "Claude Code", unavailableReason: nil
                    )
                },
                targetPlugins: {
                    [.init(pluginID: "codex", displayName: "Codex", core: codexCore, providers: [], defaultProviderID: nil)]
                },
                launchTarget: { _, _, _, _, _ in .init(paneID: "%23", workspacePane: targetWorkspace) },
                launchTargetWithLease: { _, _, _, _, _, _ in .init(paneID: "%23", workspacePane: targetWorkspace) },
                paneExists: { _, _ in true },
                discoverTarget: { paneID, expectedWorkspacePane, targetPluginID in
                    let entries = try await catalog.snapshotEntries(refresh: true)
                    guard
                        let entry = entries.first(where: { candidate in
                            candidate.instance.paneID == paneID
                                && candidate.instance.pluginID == targetPluginID
                                && (expectedWorkspacePane == nil || expectedWorkspacePane?.isSamePane(as: candidate.instance.workspacePane) == true)
                        }) else {
                        return .init(instance: nil, issue: "Waiting")
                    }
                    return .init(
                        instance: entry.instance,
                        issue: entry.instance.capabilityIssue ?? entry.instance.inputIssue,
                        isStartupSplashSkeleton: entry.isStartupSplashSkeleton
                    )
                },
                sendMessage: { message, _ in
                    delivered.withValue { $0 += 1 }
                    var done = message
                    done.status = .succeeded
                    return done
                },
                lookupMessage: { _ in nil },
                authorizeReader: { _, _ in true },
                readinessTimeout: .seconds(3),
                readinessPollInterval: .milliseconds(15),
                readyComposerSettleDelay: .milliseconds(80)
            )
            try await service.start()
            let request = ForkAgentSession(requestID: UUID(), source: source, targetPluginID: "codex")
            _ = try await service.execute(request, expectedWorkspacePane: sourceWorkspace)
            let record = try #require(try await store.record(forRequestID: request.requestID))
            await service.waitForDelivery(record.id)
            let final = try #require(try await store.record(id: record.id))
            #expect(observedOnRecheckFailure.value)
            #expect(final.stage == .accepted)
            #expect(final.targetProcessID == 700)
            #expect(delivered.value == 1)
            await service.shutdown()
        }
    }

    @Test(
        "An unrelated ready pane closing before capture-pane, during settledCapture retry, or during final display-message ownership recheck does not abort auto-resume while preserving target process pinning",
        arguments: [
            "before-recheck",
            "display-message-command-failed",
            "display-message-invalid-pane",
            "capture-pane-command-failed",
            "capture-pane-settled-retry-rejected",
        ]
    )
    func unrelatedReadyPaneClosingMidScanDoesNotAbortAutoResume(scenario: String) async throws {
        #expect(!TmuxError.tmuxNotFound.indicatesMissingOrChangedPane)
        #expect(!TmuxError.commandFailed(message: "protocol version mismatch").indicatesMissingOrChangedPane)
        #expect(TmuxError.invalidPane(target: "%31").indicatesMissingOrChangedPane)
        #expect(TmuxError.commandFailed(message: "can't find pane: %31\n").indicatesMissingOrChangedPane)
        #expect(TmuxError.commandFailed(message: WorkspaceTerminalInputGuard.rejectionMessage).indicatesMissingOrChangedPane)

        let root = URL(fileURLWithPath: "/tmp/cx-dual-pane-resume-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let conversationID = UUID().uuidString
        let otherConversationID = UUID().uuidString
        let sessionID = UUID()
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let otherWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let sep = String(PaneInfo.fieldSeparator)
        let targetMetaRow = ["%30", "100", "codex", "0", "1:100", project.path].joined(separator: sep)
        let otherMetaRow = ["%31", "101", "codex", "0", "1:100", project.path].joined(separator: sep)
        let targetRow = [
            "%30", "Work", "0", "0", "codex", project.path, "120", "24", "1", "Target", "", "Target",
            "1", "", "", "", "@5", "1:100", sessionID.uuidString, targetWorkspace.windowID.uuidString, targetWorkspace.paneID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let otherRow = [
            "%31", "Work", "1", "0", "codex", project.path, "120", "24", "1", "Other", "", "Other",
            "1", "", "", "", "@6", "1:100", sessionID.uuidString, otherWorkspace.windowID.uuidString, otherWorkspace.paneID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let targetPane = PaneState(
            paneId: "%30", sessionName: "Work", tmuxWindowId: "@5",
            currentPath: project.path, windowName: "Target",
            agentSession: .init(paneId: "%30", pluginID: "codex"),
            claudeSessionID: conversationID, workspaceIdentity: targetWorkspace
        )
        let otherPane = PaneState(
            paneId: "%31", sessionName: "Work", tmuxWindowId: "@6",
            currentPath: project.path, windowName: "Other",
            agentSession: .init(paneId: "%31", pluginID: "codex"),
            claudeSessionID: otherConversationID, workspaceIdentity: otherWorkspace
        )

        let original = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 200, processRuntimeID: "501:200:10:0",
            workspacePane: targetWorkspace, paneID: "%30", conversationID: conversationID,
            displayName: "Work · Target", workingDirectory: project.path,
            capabilities: CodexPluginCore().workflowCapabilities, readiness: .ready
        )
        let codexCore = CodexPluginCore()
        let loadingScreen = codexStartupScreen(statusLine: "loading")
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let loadingOutput = "120\u{1f}\(loadingScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + loadingScreen.ansi
        let splashOutput = "120\u{1f}\(splashScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + splashScreen.ansi

        let otherPaneClosed = LockIsolated(false)
        let otherDisplayMessageCalls = LockIsolated(0)
        let otherCaptureCalls = LockIsolated(0)
        let catalogChangedObserved = LockIsolated(false)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                switch pid {
                case "210": return "501:210:12:0"
                case "999": return otherPaneClosed.value ? nil : "501:999:9:0"
                default: return nil
                }
            }
            $0[AgentSessionIdentityClient.self].load = { paneID in
                if paneID == "%30", let source = AgentForkSource(pane: targetPane) {
                    return AgentSessionIdentity(source: source, processID: "210", runtimeID: "501:210:12:0")
                }
                if paneID == "%31", !otherPaneClosed.value, let source = AgentForkSource(pane: otherPane) {
                    return AgentSessionIdentity(source: source, processID: "999", runtimeID: "501:999:9:0")
                }
                return nil
            }
            $0[AgentSessionIdentityClient.self].codexSessionID = { pid, _ in
                switch pid {
                case "210": return conversationID
                case "999": return otherPaneClosed.value ? nil : otherConversationID
                default: return nil
                }
            }
            $0[AgentSessionIdentityClient.self].codexOwnsSession = { pid, _, sid in
                (pid == "210" && sid == conversationID)
                    || (pid == "999" && !otherPaneClosed.value && sid == otherConversationID)
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: ["resume", conversationID, "-C", project.path], version: "codex-cli 0.180.1")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let ps = otherPaneClosed.value
                        ? "PID PPID COMM\n100 1 zsh\n210 100 /opt/homebrew/bin/codex\n"
                        : "PID PPID COMM\n100 1 zsh\n101 1 zsh\n210 100 /opt/homebrew/bin/codex\n999 101 /opt/homebrew/bin/codex\n"
                    return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    if arguments.contains(";") {
                        // Batched multi-pane capture: fail batch on capture-pane-command-failed so per-pane
                        // fallback runs cleanly (matching real tmux when %31 is missing), and synthesize
                        // valid nonce-framed output for the remaining scenarios.
                        if scenario == "capture-pane-command-failed", !otherPaneClosed.value, arguments.contains("%31") {
                            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("can't find pane: %31\n".utf8))
                        }
                        let joined = arguments.joined(separator: " ")
                        let marker = "__ctrlx_cap_"
                        if let start = joined.range(of: marker)?.lowerBound,
                           let end = joined[start...].firstIndex(of: "\u{1f}") {
                            let nonce = String(joined[start..<end])
                            var otherPayload = splashOutput
                            if arguments.contains("%31") {
                                let calls = otherCaptureCalls.withValue { value -> Int in
                                    value += 1
                                    return value
                                }
                                if scenario == "capture-pane-settled-retry-rejected", !otherPaneClosed.value, calls == 1 {
                                    otherPayload = loadingOutput
                                } else if scenario == "before-recheck", !otherPaneClosed.value {
                                    // Unrelated ready pane %31 closes right after its terminal capture completes,
                                    // before scanWorkflowInstances runs its final ownership recheck.
                                    otherPaneClosed.setValue(true)
                                }
                            }
                            let out = "\(nonce)\u{1f}%30\u{1f}\(splashOutput)\(nonce)\u{1f}%31\u{1f}\(otherPayload)"
                            return ProcessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                        }
                    }
                    if arguments.contains("%31") {
                        let calls = otherCaptureCalls.withValue { value -> Int in
                            value += 1
                            return value
                        }
                        if scenario == "capture-pane-command-failed", !otherPaneClosed.value {
                            otherPaneClosed.setValue(true)
                            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("can't find pane: %31\n".utf8))
                        }
                        if scenario == "capture-pane-settled-retry-rejected", !otherPaneClosed.value {
                            if calls == 1 {
                                return ProcessResult(exitCode: 0, stdout: Data(loadingOutput.utf8), stderr: Data())
                            }
                            otherPaneClosed.setValue(true)
                            return ProcessResult(exitCode: 0, stdout: Data("\(WorkspaceTerminalInputGuard.rejection)\n".utf8), stderr: Data())
                        }
                        if scenario == "before-recheck", !otherPaneClosed.value {
                            // Unrelated ready pane %31 closes right after its terminal capture completes,
                            // before scanWorkflowInstances runs its final ownership recheck.
                            otherPaneClosed.setValue(true)
                        }
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    if arguments.contains(where: { $0.contains("pane_pid") }) {
                        let rows = otherPaneClosed.value ? [targetMetaRow] : [targetMetaRow, otherMetaRow]
                        return ProcessResult(exitCode: 0, stdout: Data((rows.joined(separator: "\n") + "\n").utf8), stderr: Data())
                    }
                    let calls = otherDisplayMessageCalls.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    if scenario == "display-message-command-failed", calls == 2 {
                        otherPaneClosed.setValue(true)
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("can't find pane: %31\n".utf8))
                    }
                    if scenario == "display-message-invalid-pane", calls == 2 {
                        otherPaneClosed.setValue(true)
                        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                    let rows = otherPaneClosed.value ? [targetRow] : [targetRow, otherRow]
                    return ProcessResult(exitCode: 0, stdout: Data((rows.joined(separator: "\n") + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    if arguments.contains("%31") {
                        return ProcessResult(exitCode: 0, stdout: Data((otherRow + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([targetPane, otherPane])

            let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                do {
                    return try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                } catch let changed as AgentWorkflowCatalogChanged {
                    #expect(changed.observedByPane["%30"]?.processID == 210)
                    if !scenario.hasPrefix("capture-pane-") {
                        #expect(changed.observedByPane["%31"]?.processID == 999)
                    }
                    catalogChangedObserved.setValue(true)
                    throw changed
                }
            }
            coordinator.agentRuntimeCatalog = catalog

            let live = try await AgentMessageAutoResume.waitForReady(
                original,
                timeout: .seconds(3),
                readyComposerSettleDelay: .milliseconds(80),
                validate: { },
                startupPrompts: [],
                snapshot: { try await catalog.snapshot(refresh: true) },
                inspectStartup: { candidate in
                    let detailed = try await coordinator.inspectWorkflowInputDetailed(candidate)
                    return .init(instance: detailed.instance, isStartupSplashSkeleton: detailed.isStartupSplashSkeleton)
                }
            )
            #expect(catalogChangedObserved.value)
            #expect(live.processID == 210)
            #expect(live.processRuntimeID == "501:210:12:0")
            #expect(live.readiness == .ready)

            // Sibling pre-restart path: validateBeforeRestart also retries when an
            // unrelated ready pane closes during capture-pane or display-message recheck.
            otherPaneClosed.setValue(false)
            otherDisplayMessageCalls.setValue(0)
            otherCaptureCalls.setValue(0)
            catalogChangedObserved.setValue(false)
            try await AgentMessageAutoResume.validateBeforeRestart(
                live,
                timeout: .seconds(3),
                validate: { },
                inspect: {
                    guard let current = try await catalog.snapshot(refresh: true).first(where: { $0.matchesBinding(live) }) else {
                        throw AgentRestartError("Target missing")
                    }
                    return try await coordinator.inspectWorkflowInput(current)
                }
            )
            #expect(catalogChangedObserved.value)
        }
    }

    @Test(
        "A concurrent capture error on another pane preserves target process A so Handoff rejects replacement B with zero writes while allowing unchanged A to succeed",
        arguments: ["replaced-by-b", "a-stays-a"]
    )
    func concurrentCaptureErrorPreservesObservedProcessAForHandoffReplacementGuard(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-concurrent-capture-err-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let sessionID = UUID()
        let sourceWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let otherWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let sourceConversation = UUID().uuidString
        let otherConversation = UUID().uuidString
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@0", currentPath: project.path,
            agentSession: .init(paneId: "%1", pluginID: "claude-code"), claudeSessionID: sourceConversation, workspaceIdentity: sourceWorkspace
        )))
        let identity = AgentSessionIdentity(source: source, processID: "101", runtimeID: "src-rt")

        let sep = String(PaneInfo.fieldSeparator)
        let targetMetaRow = ["%22", "100", "codex", "0", "1:100", project.path].joined(separator: sep)
        let otherMetaRow = ["%32", "101", "codex", "0", "1:100", project.path].joined(separator: sep)
        let targetRow = [
            "%22", "Work", "0", "0", "codex", project.path, "120", "24", "1", "Target", "", "Target",
            "1", "", "", "", "@4", "1:100", sessionID.uuidString, targetWorkspace.windowID.uuidString, targetWorkspace.paneID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let otherRow = [
            "%32", "Work", "1", "0", "codex", project.path, "120", "24", "1", "Other", "", "Other",
            "1", "", "", "", "@7", "1:100", sessionID.uuidString, otherWorkspace.windowID.uuidString, otherWorkspace.paneID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let targetPane = PaneState(
            paneId: "%22", sessionName: "Work", tmuxWindowId: "@4",
            currentPath: project.path, windowName: "Target", workspaceIdentity: targetWorkspace
        )
        let otherPane = PaneState(
            paneId: "%32", sessionName: "Work", tmuxWindowId: "@7",
            currentPath: project.path, windowName: "Other",
            agentSession: .init(paneId: "%32", pluginID: "codex"),
            claudeSessionID: otherConversation, workspaceIdentity: otherWorkspace
        )

        let codexCore = CodexPluginCore()
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let splashOutput = "120\u{1f}\(splashScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + splashScreen.ansi

        let otherFailedOnce = LockIsolated(false)
        let carrierObservedA = LockIsolated(false)
        let delivered = LockIsolated(0)
        let lease = LockIsolated<AgentPromptFolderTrustLease?>(nil)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                switch pid {
                case "700": return "501:700:10:0"
                case "701": return "501:701:11:0"
                case "901": return "501:901:9:0"
                default: return nil
                }
            }
            $0[AgentSessionIdentityClient.self].load = { paneID in
                if paneID == "%32", let source = AgentForkSource(pane: otherPane) {
                    return AgentSessionIdentity(source: source, processID: "901", runtimeID: "501:901:9:0")
                }
                return nil
            }
            $0[AgentSessionIdentityClient.self].codexSessionID = { pid, _ in
                pid == "901" ? otherConversation : nil
            }
            $0[AgentSessionIdentityClient.self].codexOwnsSession = { pid, _, sid in
                pid == "901" && sid == otherConversation
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"], version: "codex-cli 0.180.1")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let targetPID = (scenario == "replaced-by-b" && otherFailedOnce.value) ? "701" : "700"
                    let ps = "PID PPID COMM\n100 1 zsh\n101 1 zsh\n\(targetPID) 100 /opt/homebrew/bin/codex\n901 101 /opt/homebrew/bin/codex\n"
                    return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    if arguments.contains(";") {
                        if arguments.contains("%32"), !otherFailedOnce.value {
                            // Fail the batch without consuming the scan's fault so the same-scan
                            // per-pane fallback for %32 also surfaces the unexpected tmux error.
                            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("unexpected tmux capture error\n".utf8))
                        }
                        let joined = arguments.joined(separator: " ")
                        let marker = "__ctrlx_cap_"
                        if let start = joined.range(of: marker)?.lowerBound,
                           let end = joined[start...].firstIndex(of: "\u{1f}") {
                            let nonce = String(joined[start..<end])
                            let out = "\(nonce)\u{1f}%22\u{1f}\(splashOutput)\(nonce)\u{1f}%32\u{1f}\(splashOutput)"
                            return ProcessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                        }
                    }
                    if arguments.contains("%32"), !otherFailedOnce.value {
                        otherFailedOnce.setValue(true)
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("unexpected tmux capture error\n".utf8))
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    if arguments.contains(where: { $0.contains("pane_pid") }) {
                        return ProcessResult(exitCode: 0, stdout: Data(([targetMetaRow, otherMetaRow].joined(separator: "\n") + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(([targetRow, otherRow].joined(separator: "\n") + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    let row = arguments.contains("%32") ? otherRow : targetRow
                    return ProcessResult(exitCode: 0, stdout: Data((row + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([targetPane, otherPane])

            let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                do {
                    return try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                } catch let error as AgentWorkflowCatalogInspectionError {
                    if error.observedByPane["%22"]?.processID == 700 {
                        carrierObservedA.setValue(true)
                    }
                    throw error
                }
            }
            coordinator.agentRuntimeCatalog = catalog

            let store = AgentHandoffStore(directory: root.appendingPathComponent("handoff-\(scenario)"))
            let service = AgentHandoffService(
                store: store,
                inspectSource: { _, _, _ in
                    .init(
                        identity: identity,
                        exporter: StartupAutomationHandoffExporter(pluginID: "claude-code", conversationID: sourceConversation),
                        invocation: nil, displayName: "Claude Code", unavailableReason: nil
                    )
                },
                targetPlugins: {
                    [.init(pluginID: "codex", displayName: "Codex", core: codexCore, providers: [], defaultProviderID: nil)]
                },
                launchTarget: { _, _, _, _, _ in .init(paneID: "%22", workspacePane: targetWorkspace) },
                launchTargetWithLease: { _, _, _, _, _, trustLease in
                    lease.setValue(trustLease)
                    return .init(paneID: "%22", workspacePane: targetWorkspace)
                },
                paneExists: { _, _ in true },
                discoverTarget: { paneID, expectedWorkspacePane, targetPluginID in
                    let entries = try await catalog.snapshotEntries(refresh: true)
                    guard
                        let entry = entries.first(where: { candidate in
                            candidate.instance.paneID == paneID
                                && candidate.instance.pluginID == targetPluginID
                                && (expectedWorkspacePane == nil || expectedWorkspacePane?.isSamePane(as: candidate.instance.workspacePane) == true)
                        }) else {
                        return .init(instance: nil, issue: "Waiting")
                    }
                    return .init(
                        instance: entry.instance,
                        issue: entry.instance.capabilityIssue ?? entry.instance.inputIssue,
                        isStartupSplashSkeleton: entry.isStartupSplashSkeleton
                    )
                },
                sendMessage: { message, _ in
                    delivered.withValue { $0 += 1 }
                    if scenario == "replaced-by-b" {
                        Issue.record("Must not deliver to replacement process B after concurrent capture failure")
                    }
                    var done = message
                    done.status = .succeeded
                    return done
                },
                lookupMessage: { _ in nil },
                authorizeReader: { _, _ in true },
                readinessTimeout: .seconds(3),
                readinessPollInterval: .milliseconds(15),
                readyComposerSettleDelay: .milliseconds(80)
            )
            try await service.start()
            let request = ForkAgentSession(requestID: UUID(), source: source, targetPluginID: "codex")
            _ = try await service.execute(request, expectedWorkspacePane: sourceWorkspace)
            let record = try #require(try await store.record(forRequestID: request.requestID))
            await service.waitForDelivery(record.id)
            let final = try #require(try await store.record(id: record.id))
            #expect(otherFailedOnce.value)
            #expect(carrierObservedA.value)
            if scenario == "replaced-by-b" {
                #expect(final.stage == .awaitingDelivery)
                #expect(final.targetProcessID == nil)
                #expect(final.targetProcessRuntimeID == nil)
                #expect(final.errorMessage?.contains("process changed") == true)
                #expect(delivered.value == 0)
                #expect(lease.value?.isValid == false)
            } else {
                #expect(final.stage == .accepted)
                #expect(final.targetProcessID == 700)
                #expect(delivered.value == 1)
            }
            await service.shutdown()
        }
    }

    @Test(
        "Initial display-message parse failure preserves the existing catalog and running workflow background turn instead of omitting the active Agent, and recovers on the next healthy scan",
        arguments: ["blank-output", "corrupted-output"]
    )
    func initialDisplayMessageParseFailurePreservesCatalogAndRunningWorkflowUntilNextScanRecovers(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-initial-parse-preserve-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let conversationID = UUID().uuidString
        let sessionID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let sep = String(PaneInfo.fieldSeparator)
        let metaRow = ["%40", "100", "codex", "0", "1:100", project.path].joined(separator: sep)
        let paneRow = [
            "%40", "Work", "0", "0", "codex", project.path, "120", "24", "1", "Coder", "", "Coder",
            "1", "", "", "", "@8", "1:100", sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let activePane = PaneState(
            paneId: "%40", sessionName: "Work", tmuxWindowId: "@8",
            currentPath: project.path, windowName: "Coder",
            agentSession: .init(paneId: "%40", pluginID: "codex"),
            claudeSessionID: conversationID, workspaceIdentity: workspace
        )

        let codexCore = CodexPluginCore()
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let splashOutput = "120\u{1f}\(splashScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + splashScreen.ansi
        let corruptRemaining = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                pid == "410" ? "501:410:12:0" : nil
            }
            $0[AgentSessionIdentityClient.self].load = { paneID in
                if paneID == "%40", let source = AgentForkSource(pane: activePane) {
                    return AgentSessionIdentity(source: source, processID: "410", runtimeID: "501:410:12:0")
                }
                return nil
            }
            $0[AgentSessionIdentityClient.self].codexSessionID = { pid, _ in
                pid == "410" ? conversationID : nil
            }
            $0[AgentSessionIdentityClient.self].codexOwnsSession = { pid, _, sid in
                pid == "410" && sid == conversationID
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", project.path], version: "codex-cli 0.180.1")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n100 1 zsh\n410 100 /opt/homebrew/bin/codex\n".utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    if arguments.contains(where: { $0.contains("pane_pid") }) {
                        return ProcessResult(exitCode: 0, stdout: Data((metaRow + "\n").utf8), stderr: Data())
                    }
                    let shouldCorrupt = corruptRemaining.withValue { count -> Bool in
                        guard count > 0 else { return false }
                        count -= 1
                        return true
                    }
                    if shouldCorrupt {
                        let bad = scenario == "blank-output" ? "" : "corrupted\u{1f}output\n"
                        return ProcessResult(exitCode: 0, stdout: Data(bad.utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((paneRow + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    return ProcessResult(exitCode: 0, stdout: Data((paneRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([activePane])

            let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
            }
            coordinator.agentRuntimeCatalog = catalog

            let wfStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("wf.json"), hostID: hostID, inputGate: AgentWorkflowInputGate())
            let wfService = AgentWorkflowService(
                store: wfStore,
                scan: { confirmed in
                    await catalog.seedConfirmedConversations(confirmed)
                    return try await catalog.snapshotEntries(refresh: true).map { entry in
                        var observation = AgentWorkflowObservation(entry.instance)
                        observation.isStartupSplashSkeleton = entry.isStartupSplashSkeleton
                        return observation
                    }
                },
                schedule: { _ in }
            )

            // Baseline healthy scan registers the active Agent and binds a running workflow background turn.
            let initialInstances = try await wfService.refreshInstancesCatalog()
            let writer = try #require(initialInstances.first)
            #expect(writer.processID == 410)

            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: writer.id, input: .init(text: "Work"), completion: .explicit)
            let definition = AgentWorkflowDefinition(
                name: "Preserve On Parse Failure", hostID: hostID, nodes: [node], edges: [],
                entryNodeID: node.id, initialInput: .init(text: "Fix"),
                participants: [.init(agentInstanceID: writer.id, name: "Coder")]
            )
            let now = Date()
            let savedDef = try await wfStore.saveDefinition(definition, expectedRevision: nil)
            let run = try await wfStore.start(
                definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
                now: now, authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            let accepted = try await wfStore.update(runID: run.id) {
                let call = try $0.prepareInvocation(nodeID: run.definition.entryNodeID, now: now)
                try $0.beginWriting(invocationID: call.id, instance: writer, now: now)
                try $0.accept(invocationID: call.id, instance: writer, nativeTurnID: "turn-1", transcriptPath: "/fixture/turn-1.jsonl")
                try $0.requestStepCompletion(invocationID: call.id, instance: writer, turnID: "turn-1", now: now)
            }
            let call = try #require(accepted.invocations.first)
            _ = try await wfStore.recordCompletionEvidence(.init(
                runID: run.id, invocation: call, instance: writer,
                candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-1", transcriptPath: "/fixture/turn-1.jsonl", text: "Still working", hasPendingWork: true)
            ))
            #expect(try await wfStore.snapshot().pendingReceipts?[call.id]?.backgroundTurn?.nativeTurnID == "turn-1")

            // 1. Direct catalog refresh fails on blank/corrupted display-message without dropping the active Agent.
            corruptRemaining.setValue(1)
            await #expect(throws: AgentWorkflowCatalogChanged.self) {
                _ = try await catalog.snapshot(refresh: true)
            }
            let cachedAfterFailure = try await catalog.snapshot(refresh: false)
            #expect(cachedAfterFailure.map(\.processID) == [410])

            // 2. Single transient blank/corrupted display-message recovers via workflow catalog retry
            //    and never marks the running background turn uncertain or pauses the workflow.
            corruptRemaining.setValue(1)
            let recovered = try await wfService.refreshInstancesCatalog()
            #expect(recovered.map(\.processID) == [410])
            let archive = try await wfStore.snapshot()
            let liveRun = try #require(archive.runs.first(where: { $0.id == run.id }))
            #expect(liveRun.status == .running)
            #expect(liveRun.invocations.first?.status == .running)
            #expect(archive.instances.map(\.processID) == [410])
        }
    }

    @Test(
        "Initial scan preserving verified target process A when a later pane returns corrupted display-message blocks A->B with zero writes and allows A->A to recover",
        arguments: ["a-to-b", "a-to-a"]
    )
    func initialScanOtherPaneCorruptedDisplayMessagePreservesProcessAForHandoffAndWorkflow(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-init-corrupt-pin-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let sessionID = UUID()
        let sourceWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let otherWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let sourceConversation = UUID().uuidString
        let otherConversation = UUID().uuidString
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@0", currentPath: project.path,
            agentSession: .init(paneId: "%1", pluginID: "claude-code"), claudeSessionID: sourceConversation, workspaceIdentity: sourceWorkspace
        )))
        let identity = AgentSessionIdentity(source: source, processID: "101", runtimeID: "src-rt")

        let sep = String(PaneInfo.fieldSeparator)
        let targetMetaRow = ["%22", "100", "codex", "0", "1:100", project.path].joined(separator: sep)
        let otherMetaRow = ["%32", "101", "codex", "0", "1:100", project.path].joined(separator: sep)
        let targetRow = [
            "%22", "Work", "0", "0", "codex", project.path, "120", "24", "1", "Target", "", "Target",
            "1", "", "", "", "@4", "1:100", sessionID.uuidString, targetWorkspace.windowID.uuidString, targetWorkspace.paneID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let otherRow = [
            "%32", "Work", "1", "0", "codex", project.path, "120", "24", "1", "Other", "", "Other",
            "1", "", "", "", "@7", "1:100", sessionID.uuidString, otherWorkspace.windowID.uuidString, otherWorkspace.paneID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let targetPane = PaneState(
            paneId: "%22", sessionName: "Work", tmuxWindowId: "@4",
            currentPath: project.path, windowName: "Target", workspaceIdentity: targetWorkspace
        )
        let otherPane = PaneState(
            paneId: "%32", sessionName: "Work", tmuxWindowId: "@7",
            currentPath: project.path, windowName: "Other",
            agentSession: .init(paneId: "%32", pluginID: "codex"),
            claudeSessionID: otherConversation, workspaceIdentity: otherWorkspace
        )
        let codexCore = CodexPluginCore()
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let splashOutput = "120\u{1f}\(splashScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + splashScreen.ansi

        // 1. Handoff path: %22 verified as A (700), then %32 corrupted display-message aborts initial scan.
        let handoffCorruptedOnce = LockIsolated(false)
        let handoffObservedA = LockIsolated(false)
        let handoffDelivered = LockIsolated(0)
        let handoffLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                switch pid {
                case "700": return "501:700:10:0"
                case "701": return "501:701:11:0"
                case "901": return "501:901:9:0"
                default: return nil
                }
            }
            $0[AgentSessionIdentityClient.self].load = { paneID in
                if paneID == "%32", let source = AgentForkSource(pane: otherPane) {
                    return AgentSessionIdentity(source: source, processID: "901", runtimeID: "501:901:9:0")
                }
                return nil
            }
            $0[AgentSessionIdentityClient.self].codexSessionID = { pid, _ in
                pid == "901" ? otherConversation : nil
            }
            $0[AgentSessionIdentityClient.self].codexOwnsSession = { pid, _, sid in
                pid == "901" && sid == otherConversation
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"], version: "codex-cli 0.180.1")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let targetPID = (scenario == "a-to-b" && handoffCorruptedOnce.value) ? "701" : "700"
                    let ps = "PID PPID COMM\n100 1 zsh\n101 1 zsh\n\(targetPID) 100 /opt/homebrew/bin/codex\n901 101 /opt/homebrew/bin/codex\n"
                    return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    if arguments.contains(where: { $0.contains("pane_pid") }) {
                        return ProcessResult(exitCode: 0, stdout: Data(([targetMetaRow, otherMetaRow].joined(separator: "\n") + "\n").utf8), stderr: Data())
                    }
                    if !handoffCorruptedOnce.value {
                        handoffCorruptedOnce.setValue(true)
                        return ProcessResult(exitCode: 0, stdout: Data(([targetRow, "corrupted\u{1f}output"].joined(separator: "\n") + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(([targetRow, otherRow].joined(separator: "\n") + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    if arguments.contains("%32") {
                        return ProcessResult(exitCode: 0, stdout: Data((otherRow + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([targetPane, otherPane])
            let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                do {
                    return try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                } catch let changed as AgentWorkflowCatalogChanged {
                    if changed.observedByPane["%22"]?.processID == 700 {
                        handoffObservedA.setValue(true)
                    }
                    throw changed
                }
            }
            coordinator.agentRuntimeCatalog = catalog

            let store = AgentHandoffStore(directory: root.appendingPathComponent("handoff-\(scenario)"))
            let service = AgentHandoffService(
                store: store,
                inspectSource: { _, _, _ in
                    .init(
                        identity: identity,
                        exporter: StartupAutomationHandoffExporter(pluginID: "claude-code", conversationID: sourceConversation),
                        invocation: nil, displayName: "Claude Code", unavailableReason: nil
                    )
                },
                targetPlugins: {
                    [.init(pluginID: "codex", displayName: "Codex", core: codexCore, providers: [], defaultProviderID: nil)]
                },
                launchTarget: { _, _, _, _, _ in .init(paneID: "%22", workspacePane: targetWorkspace) },
                launchTargetWithLease: { _, _, _, _, _, lease in
                    handoffLease.setValue(lease)
                    return .init(paneID: "%22", workspacePane: targetWorkspace)
                },
                paneExists: { _, _ in true },
                discoverTarget: { paneID, expectedWorkspacePane, targetPluginID in
                    let entries = try await catalog.snapshotEntries(refresh: true)
                    guard
                        let entry = entries.first(where: { candidate in
                            candidate.instance.paneID == paneID
                                && candidate.instance.pluginID == targetPluginID
                                && (expectedWorkspacePane == nil || expectedWorkspacePane?.isSamePane(as: candidate.instance.workspacePane) == true)
                        }) else {
                        return .init(instance: nil, issue: "Waiting")
                    }
                    return .init(
                        instance: entry.instance,
                        issue: entry.instance.capabilityIssue ?? entry.instance.inputIssue,
                        isStartupSplashSkeleton: entry.isStartupSplashSkeleton
                    )
                },
                sendMessage: { message, _ in
                    handoffDelivered.withValue { $0 += 1 }
                    if scenario == "a-to-b" {
                        Issue.record("Must not deliver handoff context to replacement process B")
                    }
                    var done = message
                    done.status = .succeeded
                    return done
                },
                lookupMessage: { _ in nil },
                authorizeReader: { _, _ in true },
                readinessTimeout: .seconds(3),
                readinessPollInterval: .milliseconds(15),
                readyComposerSettleDelay: .milliseconds(80)
            )
            try await service.start()
            let request = ForkAgentSession(requestID: UUID(), source: source, targetPluginID: "codex")
            _ = try await service.execute(request, expectedWorkspacePane: sourceWorkspace)
            let record = try #require(try await store.record(forRequestID: request.requestID))
            await service.waitForDelivery(record.id)
            let final = try #require(try await store.record(id: record.id))
            #expect(handoffCorruptedOnce.value)
            #expect(handoffObservedA.value)
            if scenario == "a-to-b" {
                #expect(final.stage == .awaitingDelivery)
                #expect(final.targetProcessID == nil)
                #expect(final.targetProcessRuntimeID == nil)
                #expect(final.errorMessage?.contains("process changed") == true)
                #expect(handoffDelivered.value == 0)
                #expect(handoffLease.value?.isValid == false)
            } else {
                #expect(final.stage == .accepted)
                #expect(final.targetProcessID == 700)
                #expect(handoffDelivered.value == 1)
            }
            await service.shutdown()
        }

        // 2. Workflow provisioning path: same initial-scan corruption on %32 after %22 verified A.
        let wfScanStarted = LockIsolated(false)
        let wfCorruptedOnce = LockIsolated(false)
        let wfObservedA = LockIsolated(false)
        let wfLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        let gate = AgentWorkflowInputGate()
        let wfStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("wf-\(scenario).json"), hostID: hostID, inputGate: gate)
        let roleID = UUID(), creationID = UUID()
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID, input: .init(text: "Work"))
        var definition = AgentWorkflowDefinition(
            name: "Initial Scan Corrupt Pin", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id,
            initialInput: .init(text: "Fix"),
            participants: [.init(agentInstanceID: roleID, name: "Coder")]
        )
        definition.usesRoles = true
        let spec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: project.path)
        definition.setLaunchSpec(spec, for: roleID)
        let now = Date()
        let savedDef = try await wfStore.saveDefinition(definition, expectedRevision: nil)
        let startedRun = try await wfStore.start(
            definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
            now: now, authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let wfRun = try await wfStore.update(runID: startedRun.id) {
            _ = try $0.beginProvisioningRole(roleID: roleID, creationID: creationID, pluginID: "codex", workingDirectory: project.path, now: now)
        }
        let roleRecord = try #require(wfRun.provisionedRoles?[roleID])

        let provisionWork: () async throws -> AgentWorkflowProvisionedResult = {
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
                $0[AgentSessionIdentityClient.self] = .previewValue
                $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                    switch pid {
                    case "700": return "501:700:10:0"
                    case "701": return "501:701:11:0"
                    case "901": return "501:901:9:0"
                    default: return nil
                    }
                }
                $0[AgentSessionIdentityClient.self].load = { paneID in
                    if paneID == "%32", let source = AgentForkSource(pane: otherPane) {
                        return AgentSessionIdentity(source: source, processID: "901", runtimeID: "501:901:9:0")
                    }
                    return nil
                }
                $0[AgentSessionIdentityClient.self].codexSessionID = { pid, _ in
                    pid == "901" ? otherConversation : nil
                }
                $0[AgentSessionIdentityClient.self].codexOwnsSession = { pid, _, sid in
                    pid == "901" && sid == otherConversation
                }
                $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                    .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"], version: "codex-cli 0.180.1")
                }
                $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [:] }
                $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                    if executable == "/bin/ps" {
                        let targetPID = (scenario == "a-to-b" && wfCorruptedOnce.value) ? "701" : "700"
                        let ps = "PID PPID COMM\n100 1 zsh\n101 1 zsh\n\(targetPID) 100 /opt/homebrew/bin/codex\n901 101 /opt/homebrew/bin/codex\n"
                        return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                    }
                    if arguments.contains("new-session") {
                        return ProcessResult(exitCode: 0, stdout: Data("1:100\u{1f}%22\n".utf8), stderr: Data())
                    }
                    if arguments.joined(separator: " ").contains("capture-pane") {
                        return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                    }
                    if arguments.contains("list-panes") {
                        if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                        }
                        if arguments.contains(where: { $0.contains("pane_pid") }) {
                            return ProcessResult(exitCode: 0, stdout: Data(([targetMetaRow, otherMetaRow].joined(separator: "\n") + "\n").utf8), stderr: Data())
                        }
                        if wfScanStarted.value, !wfCorruptedOnce.value {
                            wfCorruptedOnce.setValue(true)
                            return ProcessResult(exitCode: 0, stdout: Data(([targetRow, "corrupted\u{1f}output"].joined(separator: "\n") + "\n").utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data(([targetRow, otherRow].joined(separator: "\n") + "\n").utf8), stderr: Data())
                    }
                    if arguments.contains("display-message") {
                        if arguments.contains("#{pane_id}") {
                            return ProcessResult(exitCode: 0, stdout: Data("%22\n".utf8), stderr: Data())
                        }
                        if arguments.contains("%32") {
                            return ProcessResult(exitCode: 0, stdout: Data((otherRow + "\n").utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let coordinator = AppCoordinator()
                let registry = PluginRegistry()
                registry.installCoreForTesting("codex", core: codexCore)
                coordinator.pluginRegistry = registry
                coordinator.windowManager.setPaneStatesForPreview([targetPane, otherPane])
                coordinator.agentWorkflowStore = wfStore
                let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                    wfScanStarted.setValue(true)
                    do {
                        return try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                    } catch let changed as AgentWorkflowCatalogChanged {
                        if changed.observedByPane["%22"]?.processID == 700 {
                            wfObservedA.setValue(true)
                        }
                        throw changed
                    }
                }
                coordinator.agentRuntimeCatalog = catalog
                coordinator.agentWorkflowService = AgentWorkflowService(
                    store: wfStore,
                    scan: { confirmed in
                        await catalog.seedConfirmedConversations(confirmed)
                        return try await catalog.snapshotEntries(refresh: true).map { entry in
                            var observation = AgentWorkflowObservation(entry.instance)
                            observation.isStartupSplashSkeleton = entry.isStartupSplashSkeleton
                            return observation
                        }
                    },
                    schedule: { _ in }
                )
                coordinator.tmuxService.workflowInputGate = gate
                coordinator.tmuxService.preparePromptFolderTrust = { context, _, _ in
                    wfLease.setValue(context.trustLease)
                    return nil
                }
                coordinator.tmuxService.onAgentPromptLaunch = { _, _, _, _, _, _ in }
                return try await coordinator.provisionWorkflowRole(
                    run: wfRun, roleID: roleID, spec: spec, record: roleRecord,
                    readyComposerSettleDelay: .milliseconds(80),
                    readinessPollInterval: .milliseconds(15),
                    verifyBeforeLaunch: { },
                    onPaneCreated: { _, _, _ in }
                )
            }
        }
        if scenario == "a-to-b" {
            do {
                _ = try await provisionWork()
                Issue.record("Expected workflow provisioning to reject replacement process B")
            } catch let error as AgentWorkflowError {
                #expect(error.localizedDescription.contains("process changed"))
            }
            #expect(wfCorruptedOnce.value)
            #expect(wfObservedA.value)
            #expect(wfLease.value?.isValid == false)
        } else {
            let provisioned = try await provisionWork()
            #expect(wfCorruptedOnce.value)
            #expect(wfObservedA.value)
            #expect(provisioned.instance.processID == 700)
        }
    }

    @Test(
        "Target process A failing during its own settledCapture retry still preserves A so A->B aborts with zero writes and lease revocation while A->A recovers",
        arguments: ["a-to-b-rejected", "a-to-a-rejected", "a-to-b-capture-error", "a-to-a-capture-error"]
    )
    func targetOwnSettledCaptureFailurePreservesProcessAForHandoffAndWorkflow(scenario: String) async throws {
        let isReplacement = scenario.hasPrefix("a-to-b")
        let isGuardRejection = scenario.hasSuffix("-rejected")

        let root = URL(fileURLWithPath: "/tmp/cx-target-settled-fail-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let sessionID = UUID()
        let sourceWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let sourceConversation = UUID().uuidString
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@0", currentPath: project.path,
            agentSession: .init(paneId: "%1", pluginID: "claude-code"), claudeSessionID: sourceConversation, workspaceIdentity: sourceWorkspace
        )))
        let identity = AgentSessionIdentity(source: source, processID: "101", runtimeID: "src-rt")

        let sep = String(PaneInfo.fieldSeparator)
        let targetMetaRow = ["%22", "100", "codex", "0", "1:100", project.path].joined(separator: sep)
        let targetRow = [
            "%22", "Work", "0", "0", "codex", project.path, "120", "24", "1", "Target", "", "Target",
            "1", "", "", "", "@4", "1:100", sessionID.uuidString, targetWorkspace.windowID.uuidString, targetWorkspace.paneID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let targetPane = PaneState(
            paneId: "%22", sessionName: "Work", tmuxWindowId: "@4",
            currentPath: project.path, windowName: "Target", workspaceIdentity: targetWorkspace
        )
        let codexCore = CodexPluginCore()
        let loadingScreen = codexStartupScreen(statusLine: "loading")
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let loadingOutput = "120\u{1f}\(loadingScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + loadingScreen.ansi
        let splashOutput = "120\u{1f}\(splashScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + splashScreen.ansi

        // 1. Handoff path: A fails on its own settledCapture retry, then next poll sees B (or A).
        let handoffCaptureCalls = LockIsolated(0)
        let handoffFailedRetry = LockIsolated(false)
        let handoffObservedA = LockIsolated(false)
        let handoffDelivered = LockIsolated(0)
        let handoffLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                switch pid {
                case "700": return "501:700:10:0"
                case "701": return "501:701:11:0"
                default: return nil
                }
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"], version: "codex-cli 0.180.1")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let pid = (isReplacement && handoffFailedRetry.value) ? "701" : "700"
                    return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n100 1 zsh\n\(pid) 100 /opt/homebrew/bin/codex\n".utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    let count = handoffCaptureCalls.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    if count == 1 {
                        return ProcessResult(exitCode: 0, stdout: Data(loadingOutput.utf8), stderr: Data())
                    }
                    if count == 2 {
                        handoffFailedRetry.setValue(true)
                        if isGuardRejection {
                            return ProcessResult(exitCode: 0, stdout: Data("\(WorkspaceTerminalInputGuard.rejection)\n".utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("unexpected capture retry error\n".utf8))
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    let output = arguments.contains(where: { $0.contains("pane_pid") }) ? targetMetaRow : targetRow
                    return ProcessResult(exitCode: 0, stdout: Data((output + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([targetPane])
            let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                do {
                    return try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                } catch let carrier as any AgentWorkflowObservedProcessesCarrying {
                    if carrier.observedByPane["%22"]?.processID == 700 {
                        handoffObservedA.setValue(true)
                    }
                    throw carrier
                }
            }
            coordinator.agentRuntimeCatalog = catalog

            let store = AgentHandoffStore(directory: root.appendingPathComponent("handoff-\(scenario)"))
            let service = AgentHandoffService(
                store: store,
                inspectSource: { _, _, _ in
                    .init(
                        identity: identity,
                        exporter: StartupAutomationHandoffExporter(pluginID: "claude-code", conversationID: sourceConversation),
                        invocation: nil, displayName: "Claude Code", unavailableReason: nil
                    )
                },
                targetPlugins: {
                    [.init(pluginID: "codex", displayName: "Codex", core: codexCore, providers: [], defaultProviderID: nil)]
                },
                launchTarget: { _, _, _, _, _ in .init(paneID: "%22", workspacePane: targetWorkspace) },
                launchTargetWithLease: { _, _, _, _, _, lease in
                    handoffLease.setValue(lease)
                    return .init(paneID: "%22", workspacePane: targetWorkspace)
                },
                paneExists: { _, _ in true },
                discoverTarget: { paneID, expectedWorkspacePane, targetPluginID in
                    let entries = try await catalog.snapshotEntries(refresh: true)
                    guard
                        let entry = entries.first(where: { candidate in
                            candidate.instance.paneID == paneID
                                && candidate.instance.pluginID == targetPluginID
                                && (expectedWorkspacePane == nil || expectedWorkspacePane?.isSamePane(as: candidate.instance.workspacePane) == true)
                        }) else {
                        return .init(instance: nil, issue: "Waiting")
                    }
                    return .init(
                        instance: entry.instance,
                        issue: entry.instance.capabilityIssue ?? entry.instance.inputIssue,
                        isStartupSplashSkeleton: entry.isStartupSplashSkeleton
                    )
                },
                sendMessage: { message, _ in
                    handoffDelivered.withValue { $0 += 1 }
                    if isReplacement {
                        Issue.record("Must not deliver handoff context to replacement process B")
                    }
                    var done = message
                    done.status = .succeeded
                    return done
                },
                lookupMessage: { _ in nil },
                authorizeReader: { _, _ in true },
                readinessTimeout: .seconds(3),
                readinessPollInterval: .milliseconds(15),
                readyComposerSettleDelay: .milliseconds(80)
            )
            try await service.start()
            let request = ForkAgentSession(requestID: UUID(), source: source, targetPluginID: "codex")
            _ = try await service.execute(request, expectedWorkspacePane: sourceWorkspace)
            let record = try #require(try await store.record(forRequestID: request.requestID))
            await service.waitForDelivery(record.id)
            let final = try #require(try await store.record(id: record.id))
            #expect(handoffFailedRetry.value)
            #expect(handoffObservedA.value)
            if isReplacement {
                #expect(final.stage == .awaitingDelivery)
                #expect(final.targetProcessID == nil)
                #expect(final.targetProcessRuntimeID == nil)
                #expect(final.errorMessage?.contains("process changed") == true)
                #expect(handoffDelivered.value == 0)
                #expect(handoffLease.value?.isValid == false)
            } else {
                #expect(final.stage == .accepted)
                #expect(final.targetProcessID == 700)
                #expect(handoffDelivered.value == 1)
            }
            await service.shutdown()
        }

        // 2. Workflow provisioning path: on guard rejection A->B rejects B and A->A recovers;
        //    on non-catalog capture error, provisioning fails loud (never binds B) and revokes lease.
        let wfCaptureCalls = LockIsolated(0)
        let wfFailedRetry = LockIsolated(false)
        let wfObservedA = LockIsolated(false)
        let wfLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        let gate = AgentWorkflowInputGate()
        let wfStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("wf-\(scenario).json"), hostID: hostID, inputGate: gate)
        let roleID = UUID(), creationID = UUID()
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID, input: .init(text: "Work"))
        var definition = AgentWorkflowDefinition(
            name: "Target Capture Retry Pin", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id,
            initialInput: .init(text: "Fix"),
            participants: [.init(agentInstanceID: roleID, name: "Coder")]
        )
        definition.usesRoles = true
        let spec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: project.path)
        definition.setLaunchSpec(spec, for: roleID)
        let now = Date()
        let savedDef = try await wfStore.saveDefinition(definition, expectedRevision: nil)
        let startedRun = try await wfStore.start(
            definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
            now: now, authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let wfRun = try await wfStore.update(runID: startedRun.id) {
            _ = try $0.beginProvisioningRole(roleID: roleID, creationID: creationID, pluginID: "codex", workingDirectory: project.path, now: now)
        }
        let roleRecord = try #require(wfRun.provisionedRoles?[roleID])

        let provisionWork: () async throws -> AgentWorkflowProvisionedResult = {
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
                $0[AgentSessionIdentityClient.self] = .previewValue
                $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                    switch pid {
                    case "700": return "501:700:10:0"
                    case "701": return "501:701:11:0"
                    default: return nil
                    }
                }
                $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                    .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"], version: "codex-cli 0.180.1")
                }
                $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [:] }
                $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                    if executable == "/bin/ps" {
                        let pid = (isReplacement && wfFailedRetry.value) ? "701" : "700"
                        return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n100 1 zsh\n\(pid) 100 /opt/homebrew/bin/codex\n".utf8), stderr: Data())
                    }
                    if arguments.contains("new-session") {
                        return ProcessResult(exitCode: 0, stdout: Data("1:100\u{1f}%22\n".utf8), stderr: Data())
                    }
                    if arguments.joined(separator: " ").contains("capture-pane") {
                        let count = wfCaptureCalls.withValue { value -> Int in
                            value += 1
                            return value
                        }
                        if count == 1 {
                            return ProcessResult(exitCode: 0, stdout: Data(loadingOutput.utf8), stderr: Data())
                        }
                        if count == 2 {
                            wfFailedRetry.setValue(true)
                            if isGuardRejection {
                                return ProcessResult(exitCode: 0, stdout: Data("\(WorkspaceTerminalInputGuard.rejection)\n".utf8), stderr: Data())
                            }
                            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("unexpected capture retry error\n".utf8))
                        }
                        return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                    }
                    if arguments.contains("list-panes") {
                        if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                        }
                        let output = arguments.contains(where: { $0.contains("pane_pid") }) ? targetMetaRow : targetRow
                        return ProcessResult(exitCode: 0, stdout: Data((output + "\n").utf8), stderr: Data())
                    }
                    if arguments.contains("display-message") {
                        if arguments.contains("#{pane_id}") {
                            return ProcessResult(exitCode: 0, stdout: Data("%22\n".utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let coordinator = AppCoordinator()
                let registry = PluginRegistry()
                registry.installCoreForTesting("codex", core: codexCore)
                coordinator.pluginRegistry = registry
                coordinator.windowManager.setPaneStatesForPreview([targetPane])
                coordinator.agentWorkflowStore = wfStore
                let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                    do {
                        return try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                    } catch let carrier as any AgentWorkflowObservedProcessesCarrying {
                        if carrier.observedByPane["%22"]?.processID == 700 {
                            wfObservedA.setValue(true)
                        }
                        throw carrier
                    }
                }
                coordinator.agentRuntimeCatalog = catalog
                coordinator.agentWorkflowService = AgentWorkflowService(
                    store: wfStore,
                    scan: { confirmed in
                        await catalog.seedConfirmedConversations(confirmed)
                        return try await catalog.snapshotEntries(refresh: true).map { entry in
                            var observation = AgentWorkflowObservation(entry.instance)
                            observation.isStartupSplashSkeleton = entry.isStartupSplashSkeleton
                            return observation
                        }
                    },
                    schedule: { _ in }
                )
                coordinator.tmuxService.workflowInputGate = gate
                coordinator.tmuxService.preparePromptFolderTrust = { context, _, _ in
                    wfLease.setValue(context.trustLease)
                    return nil
                }
                coordinator.tmuxService.onAgentPromptLaunch = { _, _, _, _, _, _ in }
                return try await coordinator.provisionWorkflowRole(
                    run: wfRun, roleID: roleID, spec: spec, record: roleRecord,
                    readyComposerSettleDelay: .milliseconds(80),
                    readinessPollInterval: .milliseconds(15),
                    verifyBeforeLaunch: { },
                    onPaneCreated: { _, _, _ in }
                )
            }
        }
        if isGuardRejection, !isReplacement {
            let provisioned = try await provisionWork()
            #expect(wfFailedRetry.value)
            #expect(wfObservedA.value)
            #expect(provisioned.instance.processID == 700)
        } else if isGuardRejection {
            do {
                _ = try await provisionWork()
                Issue.record("Expected workflow provisioning to reject replacement process B")
            } catch let error as AgentWorkflowError {
                #expect(error.localizedDescription.contains("process changed"))
            }
            #expect(wfFailedRetry.value)
            #expect(wfObservedA.value)
            #expect(wfLease.value?.isValid == false)
        } else {
            do {
                _ = try await provisionWork()
                Issue.record("Expected non-catalog capture error to fail workflow provisioning without binding")
            } catch let error as AgentWorkflowCatalogInspectionError {
                #expect(error.observedByPane["%22"]?.processID == 700)
            }
            #expect(wfFailedRetry.value)
            #expect(wfObservedA.value)
            #expect(wfLease.value?.isValid == false)
        }
    }

    @Test("Real Codex process A exiting right before workflowInputIssue still preserves A in observedByPane so A->B aborts Handoff and Workflow provisioning with zero writes and lease revocation")
    func processAExitingBeforeWorkflowInputIssuePreservesIdentityForHandoffAndWorkflow() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-input-issue-exit-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let sessionID = UUID()
        let sourceWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let sourceConversation = UUID().uuidString
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@0", currentPath: project.path,
            agentSession: .init(paneId: "%1", pluginID: "claude-code"), claudeSessionID: sourceConversation, workspaceIdentity: sourceWorkspace
        )))
        let identity = AgentSessionIdentity(source: source, processID: "101", runtimeID: "src-rt")

        let sep = String(PaneInfo.fieldSeparator)
        let targetMetaRow = ["%22", "100", "codex", "0", "1:100", project.path].joined(separator: sep)
        let targetRow = [
            "%22", "Work", "0", "0", "codex", project.path, "120", "24", "1", "Target", "", "Target",
            "1", "", "", "", "@4", "1:100", sessionID.uuidString, targetWorkspace.windowID.uuidString, targetWorkspace.paneID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let targetPane = PaneState(
            paneId: "%22", sessionName: "Work", tmuxWindowId: "@4",
            currentPath: project.path, windowName: "Target", workspaceIdentity: targetWorkspace
        )
        let codexCore = CodexPluginCore()
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let splashOutput = "120\u{1f}\(splashScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + splashScreen.ansi

        // 1. Handoff path: A exits immediately after inspectWorkflowCapabilities, before workflowInputIssue.
        let handoffAExited = LockIsolated(false)
        let handoffObservedA = LockIsolated(false)
        let handoffCapturedBeforeExit = LockIsolated(false)
        let handoffDelivered = LockIsolated(0)
        let handoffLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                switch pid {
                case "700": return handoffAExited.value ? nil : "501:700:10:0"
                case "701": return "501:701:11:0"
                default: return nil
                }
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { pid, _ in
                if pid == "700" {
                    // Process A exits right after CLI verification, before workflowInputIssue runs.
                    handoffAExited.setValue(true)
                }
                return .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"], version: "codex-cli 0.180.1")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let pid = handoffAExited.value ? "701" : "700"
                    return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n100 1 zsh\n\(pid) 100 /opt/homebrew/bin/codex\n".utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    if !handoffAExited.value {
                        handoffCapturedBeforeExit.setValue(true)
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    let output = arguments.contains(where: { $0.contains("pane_pid") }) ? targetMetaRow : targetRow
                    return ProcessResult(exitCode: 0, stdout: Data((output + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([targetPane])
            let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                do {
                    return try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                } catch let changed as AgentWorkflowCatalogChanged {
                    if changed.observedByPane["%22"]?.processID == 700 {
                        handoffObservedA.setValue(true)
                    }
                    throw changed
                }
            }
            coordinator.agentRuntimeCatalog = catalog

            let store = AgentHandoffStore(directory: root.appendingPathComponent("handoff"))
            let service = AgentHandoffService(
                store: store,
                inspectSource: { _, _, _ in
                    .init(
                        identity: identity,
                        exporter: StartupAutomationHandoffExporter(pluginID: "claude-code", conversationID: sourceConversation),
                        invocation: nil, displayName: "Claude Code", unavailableReason: nil
                    )
                },
                targetPlugins: {
                    [.init(pluginID: "codex", displayName: "Codex", core: codexCore, providers: [], defaultProviderID: nil)]
                },
                launchTarget: { _, _, _, _, _ in .init(paneID: "%22", workspacePane: targetWorkspace) },
                launchTargetWithLease: { _, _, _, _, _, lease in
                    handoffLease.setValue(lease)
                    return .init(paneID: "%22", workspacePane: targetWorkspace)
                },
                paneExists: { _, _ in true },
                discoverTarget: { paneID, expectedWorkspacePane, targetPluginID in
                    let entries = try await catalog.snapshotEntries(refresh: true)
                    guard
                        let entry = entries.first(where: { candidate in
                            candidate.instance.paneID == paneID
                                && candidate.instance.pluginID == targetPluginID
                                && (expectedWorkspacePane == nil || expectedWorkspacePane?.isSamePane(as: candidate.instance.workspacePane) == true)
                        }) else {
                        return .init(instance: nil, issue: "Waiting")
                    }
                    return .init(
                        instance: entry.instance,
                        issue: entry.instance.capabilityIssue ?? entry.instance.inputIssue,
                        isStartupSplashSkeleton: entry.isStartupSplashSkeleton
                    )
                },
                sendMessage: { _, _ in
                    handoffDelivered.withValue { $0 += 1 }
                    Issue.record("Must not deliver handoff context to replacement process B after A exited before workflowInputIssue")
                    return nil
                },
                lookupMessage: { _ in nil },
                authorizeReader: { _, _ in true },
                readinessTimeout: .seconds(3),
                readinessPollInterval: .milliseconds(15),
                readyComposerSettleDelay: .milliseconds(80)
            )
            try await service.start()
            let request = ForkAgentSession(requestID: UUID(), source: source, targetPluginID: "codex")
            _ = try await service.execute(request, expectedWorkspacePane: sourceWorkspace)
            let record = try #require(try await store.record(forRequestID: request.requestID))
            await service.waitForDelivery(record.id)
            let final = try #require(try await store.record(id: record.id))
            #expect(handoffAExited.value)
            #expect(!handoffCapturedBeforeExit.value)
            #expect(handoffObservedA.value)
            #expect(final.stage == .awaitingDelivery)
            #expect(final.targetProcessID == nil)
            #expect(final.targetProcessRuntimeID == nil)
            #expect(final.errorMessage?.contains("process changed") == true)
            #expect(handoffDelivered.value == 0)
            #expect(handoffLease.value?.isValid == false)
            await service.shutdown()
        }

        // 2. Workflow provisioning path: same exit right before workflowInputIssue, then B appears on rescan.
        let wfAExited = LockIsolated(false)
        let wfObservedA = LockIsolated(false)
        let wfLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        let gate = AgentWorkflowInputGate()
        let wfStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("wf.json"), hostID: hostID, inputGate: gate)
        let roleID = UUID(), creationID = UUID()
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID, input: .init(text: "Work"))
        var definition = AgentWorkflowDefinition(
            name: "Workflow Input Issue Exit Pin", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id,
            initialInput: .init(text: "Fix"),
            participants: [.init(agentInstanceID: roleID, name: "Coder")]
        )
        definition.usesRoles = true
        let spec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: project.path)
        definition.setLaunchSpec(spec, for: roleID)
        let now = Date()
        let savedDef = try await wfStore.saveDefinition(definition, expectedRevision: nil)
        let startedRun = try await wfStore.start(
            definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
            now: now, authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let wfRun = try await wfStore.update(runID: startedRun.id) {
            _ = try $0.beginProvisioningRole(roleID: roleID, creationID: creationID, pluginID: "codex", workingDirectory: project.path, now: now)
        }
        let roleRecord = try #require(wfRun.provisionedRoles?[roleID])

        do {
            _ = try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[RoomDirectoryClient.self] = .init(
                    resolve: { $0 },
                    folderTrustIdentity: { _ in nil },
                    list: { _ in throw CancellationError() },
                    create: { _ in throw CancellationError() }
                )
                $0[AgentSessionIdentityClient.self] = .previewValue
                $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                    switch pid {
                    case "700": return wfAExited.value ? nil : "501:700:10:0"
                    case "701": return "501:701:11:0"
                    default: return nil
                    }
                }
                $0[WorkspaceAgentProcessClient.self].invocation = { pid, _ in
                    if pid == "700" {
                        wfAExited.setValue(true)
                    }
                    return .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"], version: "codex-cli 0.180.1")
                }
                $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [:] }
                $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                    if executable == "/bin/ps" {
                        let pid = wfAExited.value ? "701" : "700"
                        return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n100 1 zsh\n\(pid) 100 /opt/homebrew/bin/codex\n".utf8), stderr: Data())
                    }
                    if arguments.contains("new-session") {
                        return ProcessResult(exitCode: 0, stdout: Data("1:100\u{1f}%22\n".utf8), stderr: Data())
                    }
                    if arguments.joined(separator: " ").contains("capture-pane") {
                        return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                    }
                    if arguments.contains("list-panes") {
                        if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                        }
                        let output = arguments.contains(where: { $0.contains("pane_pid") }) ? targetMetaRow : targetRow
                        return ProcessResult(exitCode: 0, stdout: Data((output + "\n").utf8), stderr: Data())
                    }
                    if arguments.contains("display-message") {
                        if arguments.contains("#{pane_id}") {
                            return ProcessResult(exitCode: 0, stdout: Data("%22\n".utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data((targetRow + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let coordinator = AppCoordinator()
                let registry = PluginRegistry()
                registry.installCoreForTesting("codex", core: codexCore)
                coordinator.pluginRegistry = registry
                coordinator.windowManager.setPaneStatesForPreview([targetPane])
                coordinator.agentWorkflowStore = wfStore
                let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                    do {
                        return try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                    } catch let changed as AgentWorkflowCatalogChanged {
                        if changed.observedByPane["%22"]?.processID == 700 {
                            wfObservedA.setValue(true)
                        }
                        throw changed
                    }
                }
                coordinator.agentRuntimeCatalog = catalog
                coordinator.agentWorkflowService = AgentWorkflowService(
                    store: wfStore,
                    scan: { confirmed in
                        await catalog.seedConfirmedConversations(confirmed)
                        return try await catalog.snapshotEntries(refresh: true).map { entry in
                            var observation = AgentWorkflowObservation(entry.instance)
                            observation.isStartupSplashSkeleton = entry.isStartupSplashSkeleton
                            return observation
                        }
                    },
                    schedule: { _ in }
                )
                coordinator.tmuxService.workflowInputGate = gate
                coordinator.tmuxService.preparePromptFolderTrust = { context, _, _ in
                    wfLease.setValue(context.trustLease)
                    return nil
                }
                coordinator.tmuxService.onAgentPromptLaunch = { _, _, _, _, _, _ in }
                return try await coordinator.provisionWorkflowRole(
                    run: wfRun, roleID: roleID, spec: spec, record: roleRecord,
                    readyComposerSettleDelay: .milliseconds(80),
                    readinessPollInterval: .milliseconds(15),
                    verifyBeforeLaunch: { },
                    onPaneCreated: { _, _, _ in }
                )
            }
            Issue.record("Expected workflow provisioning to reject replacement process B after A exited before workflowInputIssue")
        } catch let error as AgentWorkflowError {
            #expect(error.localizedDescription.contains("process changed"))
        }
        #expect(wfAExited.value)
        #expect(wfObservedA.value)
        #expect(wfLease.value?.isValid == false)
    }

    @Test(
        "A concurrent conversation-confirmation conflict in AgentRuntimeCatalog or AgentWorkflowStore.reconcile preserves verified process A so A->B aborts with zero writes and lease revocation while A->A recovers",
        arguments: ["a-to-b", "a-to-a"]
    )
    func reconcileConversationConfirmationConflictPreservesProcessAForHandoffAndWorkflow(scenario: String) async throws {
        let isReplacement = scenario == "a-to-b"
        let root = URL(fileURLWithPath: "/tmp/cx-reconcile-conflict-pin-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let sessionID = UUID()
        let sourceWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let otherWorkspace = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let sourceConversation = UUID().uuidString
        let confirmedOtherConversation = UUID().uuidString
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@0", currentPath: project.path,
            agentSession: .init(paneId: "%1", pluginID: "claude-code"), claudeSessionID: sourceConversation, workspaceIdentity: sourceWorkspace
        )))
        let identity = AgentSessionIdentity(source: source, processID: "101", runtimeID: "src-rt")

        let sep = String(PaneInfo.fieldSeparator)
        let targetMetaRow = ["%22", "100", "codex", "0", "1:100", project.path].joined(separator: sep)
        let otherMetaRow = ["%32", "101", "codex", "0", "1:100", project.path].joined(separator: sep)
        let targetRow = [
            "%22", "Work", "0", "0", "codex", project.path, "120", "24", "1", "Target", "", "Target",
            "1", "", "", "", "@4", "1:100", sessionID.uuidString, targetWorkspace.windowID.uuidString, targetWorkspace.paneID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let otherRow = [
            "%32", "Work", "1", "0", "codex", project.path, "120", "24", "1", "Other", "", "Other",
            "1", "", "", "", "@7", "1:100", sessionID.uuidString, otherWorkspace.windowID.uuidString, otherWorkspace.paneID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let targetPane = PaneState(
            paneId: "%22", sessionName: "Work", tmuxWindowId: "@4",
            currentPath: project.path, windowName: "Target", workspaceIdentity: targetWorkspace
        )
        let otherPane = PaneState(
            paneId: "%32", sessionName: "Work", tmuxWindowId: "@7",
            currentPath: project.path, windowName: "Other",
            agentSession: .init(paneId: "%32", pluginID: "codex"),
            claudeSessionID: confirmedOtherConversation, workspaceIdentity: otherWorkspace
        )
        let codexCore = CodexPluginCore()
        let splashScreen = codexStartupScreen(statusLine: project.path)
        let splashOutput = "120\u{1f}\(splashScreen.height)\u{1f}2\u{1f}21\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n" + splashScreen.ansi

        // 1. Handoff path: AgentRuntimeCatalog.refreshInstances() throws AgentWorkflowCatalogChanged(observations:)
        //    when %32 already confirmed its conversation in the catalog while Poll 1 scanned %32 with empty conversationID.
        let handoffConflictFired = LockIsolated(false)
        let handoffCatalogObservedA = LockIsolated(false)
        let handoffDelivered = LockIsolated(0)
        let handoffLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                switch pid {
                case "700": return "501:700:10:0"
                case "701": return "501:701:11:0"
                case "901": return "501:901:9:0"
                default: return nil
                }
            }
            $0[AgentSessionIdentityClient.self].load = { paneID in
                if paneID == "%32", handoffConflictFired.value, let source = AgentForkSource(pane: otherPane) {
                    return AgentSessionIdentity(source: source, processID: "901", runtimeID: "501:901:9:0")
                }
                return nil
            }
            $0[AgentSessionIdentityClient.self].codexSessionID = { pid, _ in
                (pid == "901" && handoffConflictFired.value) ? confirmedOtherConversation : nil
            }
            $0[AgentSessionIdentityClient.self].codexOwnsSession = { pid, _, sid in
                pid == "901" && handoffConflictFired.value && sid == confirmedOtherConversation
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"], version: "codex-cli 0.180.1")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    let targetPID = (isReplacement && handoffConflictFired.value) ? "701" : "700"
                    let ps = "PID PPID COMM\n100 1 zsh\n101 1 zsh\n\(targetPID) 100 /opt/homebrew/bin/codex\n901 101 /opt/homebrew/bin/codex\n"
                    return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                }
                if arguments.contains("list-panes") {
                    if arguments.contains(where: { $0.contains("pane_pid") }) {
                        return ProcessResult(exitCode: 0, stdout: Data(([targetMetaRow, otherMetaRow].joined(separator: "\n") + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(([targetRow, otherRow].joined(separator: "\n") + "\n").utf8), stderr: Data())
                }
                if arguments.contains("display-message") {
                    let row = arguments.contains("%32") ? otherRow : targetRow
                    return ProcessResult(exitCode: 0, stdout: Data((row + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([targetPane, otherPane])

            let seededOnce = LockIsolated(false)
            let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                if !seededOnce.value {
                    seededOnce.setValue(true)
                    // Baseline directory contains %32 with a confirmed conversation already bound.
                    return [
                        AgentWorkflowObservation(
                            pluginID: "codex", processID: 901, processRuntimeID: "501:901:9:0",
                            workspacePane: otherWorkspace, paneID: "%32", conversationID: confirmedOtherConversation,
                            displayName: "Work · Other", workingDirectory: project.path,
                            capabilities: codexCore.workflowCapabilities, readiness: .ready
                        ),
                    ]
                }
                // Poll 1: real scan sees %22 (A, 700) and %32 (901, empty conversationID) before %32's confirmation reaches pane state.
                var observations = try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                if !handoffConflictFired.value {
                    // Simulate %32's observation having been scanned just before its conversation was confirmed.
                    observations = observations.map { obs in
                        guard obs.paneID == "%32" else { return obs }
                        var stale = obs
                        stale.conversationID = ""
                        return stale
                    }
                }
                return observations
            }
            coordinator.agentRuntimeCatalog = catalog
            _ = try await catalog.snapshotEntries(refresh: true)

            let store = AgentHandoffStore(directory: root.appendingPathComponent("handoff-\(scenario)"))
            let service = AgentHandoffService(
                store: store,
                inspectSource: { _, _, _ in
                    .init(
                        identity: identity,
                        exporter: StartupAutomationHandoffExporter(pluginID: "claude-code", conversationID: sourceConversation),
                        invocation: nil, displayName: "Claude Code", unavailableReason: nil
                    )
                },
                targetPlugins: {
                    [.init(pluginID: "codex", displayName: "Codex", core: codexCore, providers: [], defaultProviderID: nil)]
                },
                launchTarget: { _, _, _, _, _ in .init(paneID: "%22", workspacePane: targetWorkspace) },
                launchTargetWithLease: { _, _, _, _, _, lease in
                    handoffLease.setValue(lease)
                    return .init(paneID: "%22", workspacePane: targetWorkspace)
                },
                paneExists: { _, _ in true },
                discoverTarget: { paneID, expectedWorkspacePane, targetPluginID in
                    do {
                        let entries = try await catalog.snapshotEntries(refresh: true)
                        guard
                            let entry = entries.first(where: { candidate in
                                candidate.instance.paneID == paneID
                                    && candidate.instance.pluginID == targetPluginID
                                    && (expectedWorkspacePane == nil || expectedWorkspacePane?.isSamePane(as: candidate.instance.workspacePane) == true)
                            }) else {
                            return .init(instance: nil, issue: "Waiting")
                        }
                        return .init(
                            instance: entry.instance,
                            issue: entry.instance.capabilityIssue ?? entry.instance.inputIssue,
                            isStartupSplashSkeleton: entry.isStartupSplashSkeleton
                        )
                    } catch let changed as AgentWorkflowCatalogChanged {
                        handoffConflictFired.setValue(true)
                        if changed.observedByPane["%22"]?.processID == 700 {
                            handoffCatalogObservedA.setValue(true)
                        }
                        throw changed
                    }
                },
                sendMessage: { message, _ in
                    handoffDelivered.withValue { $0 += 1 }
                    if isReplacement {
                        Issue.record("Must not deliver handoff context to replacement process B after catalog reconcile conflict")
                    }
                    var done = message
                    done.status = .succeeded
                    return done
                },
                lookupMessage: { _ in nil },
                authorizeReader: { _, _ in true },
                readinessTimeout: .seconds(3),
                readinessPollInterval: .milliseconds(15),
                readyComposerSettleDelay: .milliseconds(80)
            )
            try await service.start()
            let request = ForkAgentSession(requestID: UUID(), source: source, targetPluginID: "codex")
            _ = try await service.execute(request, expectedWorkspacePane: sourceWorkspace)
            let record = try #require(try await store.record(forRequestID: request.requestID))
            await service.waitForDelivery(record.id)
            let final = try #require(try await store.record(id: record.id))
            #expect(handoffConflictFired.value)
            #expect(handoffCatalogObservedA.value)
            if isReplacement {
                #expect(final.stage == .awaitingDelivery)
                #expect(final.targetProcessID == nil)
                #expect(final.targetProcessRuntimeID == nil)
                #expect(final.errorMessage?.contains("process changed") == true)
                #expect(handoffDelivered.value == 0)
                #expect(handoffLease.value?.isValid == false)
            } else {
                #expect(final.stage == .accepted)
                #expect(final.targetProcessID == 700)
                #expect(handoffDelivered.value == 1)
            }
            await service.shutdown()
        }

        // 2. Workflow provisioning path: AgentWorkflowStore.reconcile(_:) throws
        //    AgentWorkflowCatalogChanged(observations:) when %32 confirms its conversation in wfStore mid-scan.
        let wfStoreConflictFired = LockIsolated(false)
        let wfStoreObservedA = LockIsolated(false)
        let wfLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        let gate = AgentWorkflowInputGate()
        let wfStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("wf-\(scenario).json"), hostID: hostID, inputGate: gate)
        let roleID = UUID(), creationID = UUID()
        let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID, input: .init(text: "Work"))
        var definition = AgentWorkflowDefinition(
            name: "Store Reconcile Conflict Pin", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id,
            initialInput: .init(text: "Fix"),
            participants: [.init(agentInstanceID: roleID, name: "Coder")]
        )
        definition.usesRoles = true
        let spec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: project.path)
        definition.setLaunchSpec(spec, for: roleID)
        let now = Date()
        let savedDef = try await wfStore.saveDefinition(definition, expectedRevision: nil)
        let startedRun = try await wfStore.start(
            definitionID: savedDef.id, expectedRevision: savedDef.revision, requestID: UUID(),
            now: now, authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let wfRun = try await wfStore.update(runID: startedRun.id) {
            _ = try $0.beginProvisioningRole(roleID: roleID, creationID: creationID, pluginID: "codex", workingDirectory: project.path, now: now)
        }
        let roleRecord = try #require(wfRun.provisionedRoles?[roleID])

        // Pre-seed %32 in wfStore with empty conversationID; a concurrent receipt confirms it right before Poll 1 reconciles.
        _ = try await wfStore.reconcile([
            AgentWorkflowObservation(
                pluginID: "codex", processID: 901, processRuntimeID: "501:901:9:0",
                workspacePane: otherWorkspace, paneID: "%32", conversationID: "",
                displayName: "Work · Other", workingDirectory: project.path,
                capabilities: codexCore.workflowCapabilities, readiness: .ready
            ),
        ])

        let provisionWork: () async throws -> AgentWorkflowProvisionedResult = {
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
                $0[AgentSessionIdentityClient.self] = .previewValue
                $0[AgentSessionIdentityClient.self].runtimeID = { pid -> String? in
                    switch pid {
                    case "700": return "501:700:10:0"
                    case "701": return "501:701:11:0"
                    case "901": return "501:901:9:0"
                    default: return nil
                    }
                }
                $0[AgentSessionIdentityClient.self].load = { paneID in
                    if paneID == "%32", wfStoreConflictFired.value, let source = AgentForkSource(pane: otherPane) {
                        return AgentSessionIdentity(source: source, processID: "901", runtimeID: "501:901:9:0")
                    }
                    return nil
                }
                $0[AgentSessionIdentityClient.self].codexSessionID = { pid, _ in
                    (pid == "901" && wfStoreConflictFired.value) ? confirmedOtherConversation : nil
                }
                $0[AgentSessionIdentityClient.self].codexOwnsSession = { pid, _, sid in
                    pid == "901" && wfStoreConflictFired.value && sid == confirmedOtherConversation
                }
                $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                    .init(executable: "/opt/homebrew/bin/codex", arguments: ["-C", project.path, "--dangerously-bypass-hook-trust"], version: "codex-cli 0.180.1")
                }
                $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [:] }
                $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                    if executable == "/bin/ps" {
                        let targetPID = (isReplacement && wfStoreConflictFired.value) ? "701" : "700"
                        let ps = "PID PPID COMM\n100 1 zsh\n101 1 zsh\n\(targetPID) 100 /opt/homebrew/bin/codex\n901 101 /opt/homebrew/bin/codex\n"
                        return ProcessResult(exitCode: 0, stdout: Data(ps.utf8), stderr: Data())
                    }
                    if arguments.contains("new-session") {
                        return ProcessResult(exitCode: 0, stdout: Data("1:100\u{1f}%22\n".utf8), stderr: Data())
                    }
                    if arguments.joined(separator: " ").contains("capture-pane") {
                        return ProcessResult(exitCode: 0, stdout: Data(splashOutput.utf8), stderr: Data())
                    }
                    if arguments.contains("list-panes") {
                        if arguments.contains(WorkflowProvisionedPaneLookup.listFormat) {
                            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                        }
                        if arguments.contains(where: { $0.contains("pane_pid") }) {
                            return ProcessResult(exitCode: 0, stdout: Data(([targetMetaRow, otherMetaRow].joined(separator: "\n") + "\n").utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 0, stdout: Data(([targetRow, otherRow].joined(separator: "\n") + "\n").utf8), stderr: Data())
                    }
                    if arguments.contains("display-message") {
                        if arguments.contains("#{pane_id}") {
                            return ProcessResult(exitCode: 0, stdout: Data("%22\n".utf8), stderr: Data())
                        }
                        let row = arguments.contains("%32") ? otherRow : targetRow
                        return ProcessResult(exitCode: 0, stdout: Data((row + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let coordinator = AppCoordinator()
                let registry = PluginRegistry()
                registry.installCoreForTesting("codex", core: codexCore)
                coordinator.pluginRegistry = registry
                coordinator.windowManager.setPaneStatesForPreview([targetPane, otherPane])
                coordinator.agentWorkflowStore = wfStore
                let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                    try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                }
                coordinator.agentRuntimeCatalog = catalog
                coordinator.agentWorkflowService = AgentWorkflowService(
                    store: wfStore,
                    scan: { confirmed in
                        await catalog.seedConfirmedConversations(confirmed)
                        let entries = try await catalog.snapshotEntries(refresh: true)
                        let observations = entries.map { entry in
                            var observation = AgentWorkflowObservation(entry.instance)
                            observation.isStartupSplashSkeleton = entry.isStartupSplashSkeleton
                            return observation
                        }
                        if !wfStoreConflictFired.value {
                            wfStoreConflictFired.setValue(true)
                            // Concurrent receipt binds %32's conversation in wfStore right before store.reconcile(observations).
                            _ = try await wfStore.reconcile([
                                AgentWorkflowObservation(
                                    pluginID: "codex", processID: 901, processRuntimeID: "501:901:9:0",
                                    workspacePane: otherWorkspace, paneID: "%32", conversationID: confirmedOtherConversation,
                                    displayName: "Work · Other", workingDirectory: project.path,
                                    capabilities: codexCore.workflowCapabilities, readiness: .ready
                                ),
                            ])
                            // Directly verify store.reconcile emits observedByPane["%22"] == 700 before returning to service.
                            do {
                                _ = try await wfStore.reconcile(observations)
                            } catch let changed as AgentWorkflowCatalogChanged {
                                if changed.observedByPane["%22"]?.processID == 700 {
                                    wfStoreObservedA.setValue(true)
                                }
                            }
                        }
                        return observations
                    },
                    schedule: { _ in }
                )
                coordinator.tmuxService.workflowInputGate = gate
                coordinator.tmuxService.preparePromptFolderTrust = { context, _, _ in
                    wfLease.setValue(context.trustLease)
                    return nil
                }
                coordinator.tmuxService.onAgentPromptLaunch = { _, _, _, _, _, _ in }
                return try await coordinator.provisionWorkflowRole(
                    run: wfRun, roleID: roleID, spec: spec, record: roleRecord,
                    readyComposerSettleDelay: .milliseconds(80),
                    readinessPollInterval: .milliseconds(15),
                    verifyBeforeLaunch: { },
                    onPaneCreated: { _, _, _ in }
                )
            }
        }
        if isReplacement {
            do {
                _ = try await provisionWork()
                Issue.record("Expected workflow provisioning to reject replacement process B after store.reconcile conflict")
            } catch let error as AgentWorkflowError {
                #expect(error.localizedDescription.contains("process changed"))
            }
            #expect(wfStoreConflictFired.value)
            #expect(wfStoreObservedA.value)
            #expect(wfLease.value?.isValid == false)
        } else {
            let provisioned = try await provisionWork()
            #expect(wfStoreConflictFired.value)
            #expect(wfStoreObservedA.value)
            #expect(provisioned.instance.processID == 700)
        }
    }

    // MARK: - Codex 0.180+ pre-bootstrap, initialUnbound & prompt monitor regressions (TC4, TC8, TC12)

    private func codex0180StartupScreen(
        statusLine: String,
        bootstrapped: Bool
    ) -> AgentWorkflowTerminalCapture {
        let width = 120
        let height = 40
        let rule = "\u{1b}[38;2;128;128;128m" + String(repeating: "─", count: width) + "\u{1b}[39m"
        var rows = Array(repeating: "", count: height)
        rows[1] = "  \u{1b}[38;2;28;100;200;49m>_ \u{1b}[1m\u{1b}[39;49mOpenAI Codex\u{1b}[22m\u{1b}[2m (v0.180.1)\u{1b}[0m"
        rows[2] = "     \u{1b}[2m\(statusLine)\u{1b}[0m"
        let brailleLine = "                                          ⣿⣶⣤⣀⠀⠀⠀⣀⣤⣶⣿"
        for idx in 11...27 {
            rows[idx] = brailleLine
        }
        let promptRow = bootstrapped ? 36 : 37
        rows[promptRow - 1] = rule
        rows[promptRow] = "\u{1b}[1m\u{1b}[39m›\u{1b}[0m \u{1b}[2mAsk Codex to do anything\u{1b}[0m"
        rows[promptRow + 1] = rule
        if bootstrapped {
            rows[38] = "\u{1b}[39m  \u{1b}[38;2;246;226;183mGPT-6.3 Astra default fast\u{1b}[39m · \u{1b}[38;2;171;223;167m\(statusLine)\u{1b}[39m"
            rows[39] = "  \u{1b}[1m←\u{1b}[0m for agents · \u{1b}[1m?\u{1b}[0m for shortcuts                                                               ⚠ \u{1b}[38;2;196;167;103m1 warning\u{1b}[39m · \u{1b}[1mf2\u{1b}[0m to view"
        } else {
            rows[39] = "  ? for shortcuts"
        }
        return .init(
            ansi: rows.joined(separator: "\n") + "\n",
            width: width,
            height: height,
            cursorX: 2,
            cursorY: promptRow,
            cursorVisible: true,
            bracketedPaste: true,
            inCopyMode: false,
            foregroundCommand: "codex"
        )
    }

    @Test("TC4/TC12: Codex 0.180+ readiness waits through F1 pre-bootstrap and F2 initialUnbound beyond 1.5s, settles on F5 verified, and does not block non-native-chat first unbound")
    func codex0180ReadinessWaitsThroughPreBootstrapAndInitialUnboundPast1500ms() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-codex0180-tc4-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "1:500", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let codexCore = CodexPluginCore()
        let f1 = codex0180StartupScreen(statusLine: project.path, bootstrapped: false)
        let f5 = codex0180StartupScreen(statusLine: project.path, bootstrapped: true)
        let legacyBlank = codexStartupScreen(statusLine: project.path)

        let activeScreen = LockIsolated<AgentWorkflowTerminalCapture>(f1)
        let nativeBinding = LockIsolated<CodexNativeChatBinding?>(
            CodexNativeChatBinding(
                runtimeID: "rt-700",
                serverPID: 701,
                serverRuntimeID: "rt-701",
                socketPath: "/tmp/fake-control.sock",
                tuiSocketPath: "/tmp/fake-tui.sock",
                conversationID: nil,
                selectionState: .initial,
                hasHadConversation: false,
                selectionEpoch: 0
            )
        )

        let instance = AgentWorkflowInstance(
            id: UUID(),
            hostID: hostID,
            pluginID: "codex",
            processID: 700,
            processRuntimeID: "rt-700",
            workspacePane: workspace,
            paneID: "%12",
            conversationID: "",
            displayName: "Bugfix · codex",
            workingDirectory: project.path,
            capabilities: codexCore.workflowCapabilities,
            readiness: .unavailable
        )

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[CodexNativeChatClient.self].bindingAtLaunch = { pid, rt in
                guard pid == 700, rt == "rt-700" else { return nil }
                return nativeBinding.value
            }
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in pid == "700" ? "rt-700" : nil }
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.joined(separator: " ").contains("capture-pane") {
                    let s = activeScreen.value
                    let meta = "\(s.width)\u{1f}\(s.height)\u{1f}\(s.cursorX)\u{1f}\(s.cursorY)\u{1f}\(s.cursorVisible ? "1" : "0")\u{1f}\(s.bracketedPaste == true ? "1" : "0")\u{1f}\(s.inCopyMode ? "1" : "0")\u{1f}\(s.foregroundCommand)\n"
                    return ProcessResult(exitCode: 0, stdout: Data((meta + s.ansi).utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            registry.installCoreForTesting("codex", core: codexCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.updatePaneStates(from: [
                PaneInfo(
                    paneId: "%12",
                    target: "Bugfix:0.0",
                    sessionName: "Bugfix",
                    windowIndex: 0,
                    tmuxWindowId: "@12",
                    paneIndex: 0,
                    command: "codex",
                    currentPath: project.path,
                    width: 120,
                    height: 40,
                    isActive: true,
                    windowName: "codex",
                    workspaceIdentity: workspace
                ),
            ])

            var tracker = AgentStartupComposerSettleTracker(delay: .milliseconds(1_500))
            let t0 = ContinuousClock.now
            let checkpoints: [(Duration, AgentWorkflowTerminalCapture)] = [
                (.milliseconds(967), f1),
                (.milliseconds(1_490), f1),
                (.milliseconds(1_500), f5), // Even if screen already shows F5, F2 initialUnbound still holds back readiness!
                (.milliseconds(2_470), f5),
            ]
            for (offset, screen) in checkpoints {
                activeScreen.setValue(screen)
                let detailed = try await coordinator.inspectWorkflowReadinessDetailed(instance)
                #expect(detailed.instance.readiness == .unavailable)
                #expect(detailed.instance.capabilityIssue == nil)
                let waitState = tracker.observeForReadinessWait(
                    processID: 700,
                    processRuntimeID: "rt-700",
                    readiness: detailed.instance.readiness,
                    isStartupSplashSkeleton: detailed.isStartupSplashSkeleton,
                    now: t0.advanced(by: offset)
                )
                #expect(waitState == .notReady)
            }

            // Transition native_chat to F5 verified conversationID -> first poll enters settlingSplash, then settles.
            nativeBinding.setValue(
                CodexNativeChatBinding(
                    runtimeID: "rt-700",
                    serverPID: 701,
                    serverRuntimeID: "rt-701",
                    socketPath: "/tmp/fake-control.sock",
                    tuiSocketPath: "/tmp/fake-tui.sock",
                    conversationID: UUID().uuidString,
                    selectionState: .verified,
                    hasHadConversation: true,
                    selectionEpoch: 1
                )
            )
            activeScreen.setValue(f5)
            let verifiedFirst = try await coordinator.inspectWorkflowReadinessDetailed(instance)
            #expect(verifiedFirst.instance.readiness == .ready)
            #expect(verifiedFirst.isStartupSplashSkeleton)
            let settlingState = tracker.observeForReadinessWait(
                processID: 700,
                processRuntimeID: "rt-700",
                readiness: verifiedFirst.instance.readiness,
                isStartupSplashSkeleton: verifiedFirst.isStartupSplashSkeleton,
                now: t0.advanced(by: .milliseconds(2_500))
            )
            #expect(settlingState == .settlingSplash)
            let settledState = tracker.observeForReadinessWait(
                processID: 700,
                processRuntimeID: "rt-700",
                readiness: verifiedFirst.instance.readiness,
                isStartupSplashSkeleton: verifiedFirst.isStartupSplashSkeleton,
                now: t0.advanced(by: .milliseconds(4_000))
            )
            #expect(settledState == .settled)

            // TC12: non-native_chat Codex (no binding) with legacy blank screen still becomes ready without blocking.
            nativeBinding.setValue(nil)
            activeScreen.setValue(legacyBlank)
            let legacyDetailed = try await coordinator.inspectWorkflowReadinessDetailed(instance)
            #expect(legacyDetailed.instance.readiness == .ready)
            #expect(legacyDetailed.isStartupSplashSkeleton)
        }
    }

    @Test(
        "TC8: Codex 0.180+ splash keeps AgentPromptMonitor and folder-trust lease alive for Folder access and Hooks review, and rejects revoked lease or replaced process",
        arguments: ["folder-access-authorized", "hooks-review-authorized", "folder-access-revoked", "process-replaced"]
    )
    func codex0180SplashKeepsPromptMonitorAliveForModalsAndGuardsAuthorization(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-codex0180-tc8-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let codexCore = CodexPluginCore()
        let gate = AgentWorkflowInputGate()
        let claim = gate.claim(paneID: "%7")

        let bindingA = try #require(AgentProcessBinding(
            paneID: "%7",
            workspacePane: workspace,
            detected: .init(path: root.path, pluginID: "codex", processIDs: ["700"]),
            runtimeID: { _ in "rt-700" }
        ))
        let bindingB = try #require(AgentProcessBinding(
            paneID: "%7",
            workspacePane: workspace,
            detected: .init(path: root.path, pluginID: "codex", processIDs: ["701"]),
            runtimeID: { _ in "rt-701" }
        ))

        let f1 = codex0180StartupScreen(statusLine: root.path, bootstrapped: false)
        let f5 = codex0180StartupScreen(statusLine: root.path, bootstrapped: true)
        let modal: AgentWorkflowTerminalCapture = (scenario == "hooks-review-authorized")
            ? hookReviewScreen()
            : codexAsciiTrustScreen(root.path)

        let writeAuth = AgentWorkflowWriteAuthorization(expiresAt: .distantFuture)
        if scenario == "folder-access-revoked" {
            writeAuth.revoke()
        }
        let lease = AgentPromptFolderTrustLease(
            deadline: ContinuousClock.now.advanced(by: .seconds(10)),
            verify: { },
            writeAuthorization: writeAuth
        )

        let polls = LockIsolated(0)
        let sentActions = LockIsolated<[AgentPromptAction]>([])
        let hookReviewAuthorized = LockIsolated(0)

        let monitor = AgentPromptMonitor(
            hostID: hostID,
            gate: gate,
            timeout: .seconds(3),
            pollInterval: .milliseconds(15),
            readyComposerSettleDelay: .milliseconds(120),
            provider: { $0 == "codex" ? codexCore : nil },
            capture: { _ in
                let n = polls.withValue { v -> Int in
                    v += 1
                    return v
                }
                if scenario == "process-replaced", n >= 2 {
                    return .init(binding: bindingB, directory: root.path, terminal: modal)
                }
                switch n {
                case 1:
                    // Real Codex 0.180+ F1 pre-bootstrap screen (must NOT end monitor early!).
                    return .init(binding: bindingA, directory: root.path, terminal: f1)
                case 2:
                    // Real Codex 0.180+ F5 splash (must enter settle window, NOT end immediately!).
                    return .init(binding: bindingA, directory: root.path, terminal: f5)
                case 3,
                     4,
                     5:
                    return .init(binding: bindingA, directory: root.path, terminal: modal)
                default:
                    return .init(binding: bindingA, directory: root.path, terminal: f5)
                }
            },
            validate: { _ in },
            authorizeHookReview: { _ in
                hookReviewAuthorized.withValue { $0 += 1 }
                return .init(checkWrite: { }, markAttempted: { })
            },
            send: { action, _, _, auth, checkWrite in
                try checkWrite()
                if let auth {
                    try auth.perform {
                        sentActions.withValue { $0.append(action) }
                    }
                } else {
                    sentActions.withValue { $0.append(action) }
                }
            },
            onFailure: { error in
                if scenario != "folder-access-revoked" {
                    Issue.record("Unexpected prompt monitor error: \(error)")
                }
            }
        )

        await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { pid, rt in
                guard pid == "700", rt == "rt-700" else {
                    throw WorkspaceRecoveryError("The Agent process changed while its startup configuration was being recorded.")
                }
                return .init(executable: "codex", arguments: [], version: "0.180.1")
            }
        } operation: {
            monitor.start(
                workspace: workspace,
                directory: root.path,
                claim: claim,
                previousRuntime: nil,
                pluginID: "codex",
                folderTrust: .init(
                    original: nil,
                    mode: .fresh,
                    lease: lease,
                    authorize: { _ in scenario != "folder-access-revoked" },
                    checkWrite: { _ in }
                )
            )
            await monitor.wait(paneID: "%7")
        }

        switch scenario {
        case "folder-access-authorized":
            #expect(sentActions.value == [.trustFolder])
            #expect(polls.value >= 4)
        case "hooks-review-authorized":
            #expect(sentActions.value == [.skipHookReview])
            #expect(hookReviewAuthorized.value == 1)
            #expect(polls.value >= 4)
        case "folder-access-revoked":
            #expect(sentActions.value.isEmpty)
        case "process-replaced":
            #expect(sentActions.value.isEmpty)
        default:
            Issue.record("Unknown scenario")
        }
    }
}

private actor StartupAutomationHandoffExporter: AgentContextExporting, AgentWorkflowProviding {
    let pluginID: String
    let conversationID: String

    init(pluginID: String, conversationID: String) {
        self.pluginID = pluginID
        self.conversationID = conversationID
    }

    func exportHandoffHistory(sessionID _: String, projectPath _: String, invocation _: AgentResumeInvocation?, afterCursor _: String?) async throws -> AgentHandoffExport {
        AgentHandoffExport(
            pluginID: pluginID,
            conversationID: conversationID,
            items: [
                .init(id: "u1", sequence: 1, kind: .userMessage, role: .user, text: "Implement feature", timestamp: Date(timeIntervalSince1970: 100)),
                .init(id: "a1", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Done", timestamp: Date(timeIntervalSince1970: 101)),
            ],
            evidence: AgentHandoffFileEvidence(path: "/fixture/rollout.jsonl", byteCount: 256, modifiedAt: Date(timeIntervalSince1970: 101), contentSHA256: "abc123")
        )
    }

    nonisolated var workflowCapabilities: AgentWorkflowCapabilities {
        .init(maximumInputBytes: 256 * 1_024, mediaTypes: [])
    }

    nonisolated var workflowComposer: AgentWorkflowComposer {
        .init(prompt: "> ")
    }

    nonisolated func workflowTranscript(conversationID _: String, nativeTurnID _: String, prompt _: String, candidate _: String) -> any AgentWorkflowTranscriptParser {
        fatalError("Not used")
    }

    func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
    func handleIngress(_: IngressFrame) async -> PluginEvent? {
        nil
    }

    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
    func refreshProjects() async { }
    func commandForLaunch(projectPath _: String) async -> LaunchCommand? {
        LaunchCommand(command: pluginID, args: [])
    }

    func install(configRoot _: String?) async throws -> InstallResult {
        .alreadyInstalled
    }

    func uninstall(configRoot _: String?) async throws { }
    func installStatus(configRoot _: String?) async -> PluginInstallStatus {
        .notInstalled
    }

    func applySettings(_: Data) async -> SettingsResult {
        .applied
    }

    func shutdown() async { }
}
