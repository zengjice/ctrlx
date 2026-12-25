import AntigravityPluginCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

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
            cliVersion: "codex-cli 0.180.0",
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
                        cliVersion: "codex-cli 0.180.0",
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
                version: { _ in "codex-cli 0.180.0" },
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
            executable: "/bin/codex", cliVersion: "codex-cli 0.180.0", arguments: []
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
}
