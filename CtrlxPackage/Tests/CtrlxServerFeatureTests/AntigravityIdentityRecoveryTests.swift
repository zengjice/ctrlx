import ConcurrencyExtras
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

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
            var snapshot = WorkspaceRecoveryStoreTests.snapshot()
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
}
