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
struct TmuxAgentRestartTests {
    private struct ProcessFailure: Error, CustomStringConvertible {
        let description: String
    }

    @Test("Restart and SessionEnd preserve the pane; ordinary and successor exits still close it", arguments: ["direct", "shell", "environment", "preflight-ready", "preflight-failed", "changed", "busy", "busy-late", "busy-cached", "busy-cached-late", "cli-error", "normal-exit", "terminate-error", "successor-exit", "successor-cached-exit", "automatic", "automatic-input", "automatic-input-late"])
    func terminalLifecycle(mode: String) async throws {
        let directory = URL(fileURLWithPath: "/tmp/ctrlx-restart-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Shell shutdown must not race fixture removal by writing history.
        try Data("unset HISTFILE\n".utf8).write(to: directory.appendingPathComponent(".zshrc"))
        let socket = directory.appendingPathComponent("tmux.sock").path
        let binary = try #require(ProcessInfo.processInfo.environment["CTRLX_RESTART_TMUX"] ?? TmuxBinaryLocator.liveValue.find())
        let runner = ProcessRunner.liveValue
        let environment = ["HOME": directory.path, "ZDOTDIR": directory.path, "TMUX": "", "TMUX_PANE": ""]
        let execute: @Sendable (String, [String], [String: String]?, TimeInterval?) async throws -> ProcessResult = { path, arguments, supplied, timeout in
            do {
                return try await runner.run(executable: path, arguments: arguments, environment: (supplied ?? [:]).merging(environment) { _, isolated in isolated }, timeout: timeout)
            } catch {
                throw ProcessFailure(description: "\(mode): \(path) \(arguments) failed: \(error)")
            }
        }
        let run: @Sendable ([String]) async throws -> ProcessResult = { arguments in
            try await withDependencies { $0.continuousClock = ContinuousClock() } operation: {
                try await execute(binary, ["-S", socket, "-f", "/dev/null"] + arguments, environment, 10)
            }
        }
        do {
            try await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[LoginItemService.self] = .previewValue
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AgentRestartProcessClient.self].terminate = { pid, runtime in
                    if mode == "terminate-error" {
                        throw AgentRestartError("Fixture: signal was not sent")
                    }
                    try AgentRestartProcessClient.liveValue.terminate(pid, runtime)
                }
                $0[AgentSessionIdentityClient.self].runtimeID = { AgentSessionIdentityClient.processRuntimeID($0) }
                $0[ProcessRunner.self].run = execute
                $0[ProcessRunner.self].runWithExactEnvironment = runner.runWithExactEnvironment
                $0[ProcessRunner.self].runWithInput = { path, arguments, supplied, timeout, input in
                    #expect(!arguments.joined().contains("private-provider-value"))
                    return try await runner.runWithInput(executable: path, arguments: arguments, environment: (supplied ?? [:]).merging(environment) { _, isolated in isolated }, timeout: timeout, input: input)
                }
            } operation: {
                let busy = mode.hasPrefix("busy")
                let cached = busy && mode.contains("cached")
                let wrapped = mode == "shell" || busy
                let command = wrapped ? ["/bin/zsh", "-f", "-c", busy ? "/bin/sleep 60 & /bin/cat; wait" : "/bin/sleep 60; exec /bin/zsh -f"] : ["/bin/sleep", "60"]
                try #require(try await run(["new-session", "-d", "-s", "fixture", "-c", directory.path] + command).isSuccess)
                let settings = AppSettings()
                settings.tmuxPath = binary
                settings.tmuxSocket = socket
                let coordinator = AppCoordinator(settings: settings)
                coordinator.pluginRegistry = PluginRegistry()
                let tmux = coordinator.tmuxService
                tmux.zdotDirOverride = directory.path
                tmux.workflowInputGate = AgentWorkflowInputGate()
                let info = try #require(await tmux.refreshPanes().first)
                let workspace = try #require(info.workspaceIdentity)
                let rootPID = try await run(["display-message", "-p", "-t", info.paneId, "#{pane_pid}"]).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                var pid = rootPID
                var children: [String] = []
                if wrapped {
                    for _ in 0..<80 {
                        let rows = try await runner.run(executable: "/bin/ps", arguments: ["-eo", "pid,ppid,comm"], environment: environment, timeout: 5).stdoutString.split(separator: "\n")
                        children = rows.compactMap { row in
                            let values = row.split(whereSeparator: \.isWhitespace)
                            return values.count >= 3 && values[1] == rootPID && values.last == "/bin/sleep" ? String(values[0]) : nil
                        }.sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }
                        let foreground = rows.compactMap { row -> String? in
                            let values = row.split(whereSeparator: \.isWhitespace)
                            return values.count >= 3 && values[1] == rootPID && values.last == (busy ? "/bin/cat" : "/bin/sleep") ? String(values[0]) : nil
                        }
                        if children.count == 1, let child = foreground.first {
                            pid = child
                            break
                        }
                        try await Task.sleep(for: .milliseconds(25))
                    }
                    try #require(pid != rootPID)
                }
                let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
                var pane = PaneState(
                    paneId: info.paneId, sessionName: info.sessionName, tmuxWindowId: info.tmuxWindowId,
                    currentPath: info.currentPath, agentSession: .init(paneId: info.paneId, pluginID: "codex", processRuntimeID: runtime),
                    claudeSessionID: UUID().uuidString, workspaceIdentity: workspace
                )
                coordinator.windowManager.setPaneStatesForPreview([pane])
                coordinator.windowManager.setYoloMode(enabled: true, for: pane.paneId)
                let source = try #require(AgentForkSource(pane: pane))
                let end = {
                    let action = AppAction.sessionEnded(sessionID: source.paneID, closePaneEligible: true)
                    await coordinator.handlePluginAppAction(
                        action,
                        event: .init(pluginID: source.pluginID, sessionID: source.sessionID, appActions: [action], tmuxPane: source.paneID),
                        peer: nil,
                        origin: .init(pluginID: source.pluginID, paneID: source.paneID, workspacePane: workspace, conversationID: source.sessionID, processID: pid, runtimeID: pane.agentSession?.processRuntimeID ?? runtime)
                    )
                    #expect(coordinator.windowManager.paneStates[source.paneID]?.agentSession == nil)
                    #expect(coordinator.windowManager.paneStates[source.paneID]?.claudeSessionID == nil)
                    #expect(!coordinator.windowManager.isYoloModeEnabled(for: source.paneID))
                }
                let marker = directory.appendingPathComponent("resumed.txt")
                let startupLoads = directory.appendingPathComponent("startup-loads")
                let proxy = "http://127.0.0.1:24681"
                let usesPreflight = mode.hasPrefix("preflight-")
                if mode == "environment" {
                    for file in [".bash_profile", ".zshrc"] {
                        try Data("unset HISTFILE\nexport CTRLX_RESTART_UPDATED_ENV=fresh\n".utf8).write(to: directory.appendingPathComponent(file))
                    }
                }
                if usesPreflight {
                    let startup = """
                    unset HISTFILE CTRLX_RESTART_CLEARED
                    export PPID
                    umask 077
                    if test -t 0; then export HTTPS_PROXY=\(proxy); fi
                    printf 'loaded\\n' >> \(startupLoads.path.posixSingleQuoted)
                    """
                    for file in [".bash_profile", ".zshrc"] {
                        try Data(startup.utf8).write(to: directory.appendingPathComponent(file))
                    }
                    try #require(try await run(["set-environment", "-r", "-t", "fixture", "HTTPS_PROXY"]).isSuccess)
                    try #require(try await run(["set-environment", "-t", "fixture", "CTRLX_RESTART_CLEARED", "old"]).isSuccess)
                }
                let output = if usesPreflight {
                    #"printf '%s|%s|%s|%s' "$HTTPS_PROXY" "$CTRLX_RESTART_FIXTURE" "${CTRLX_RESTART_CLEARED+x}" "${CTRLX_RESTART_LATE+x}""#
                } else if mode == "environment" {
                    #"printf 'resumed[%s]' "$CTRLX_RESTART_UPDATED_ENV""#
                } else {
                    "printf resumed"
                }
                let resume = AgentForkLaunch(command: .init(command: mode == "cli-error" ? "/usr/bin/false" : "/bin/sh", args: mode == "cli-error" ? [] : ["-c", "\(output) > \(marker.path.posixSingleQuoted); exec /bin/cat"], env: ["CTRLX_RESTART_FIXTURE": "private-provider-value"]))
                let launch: AgentRestartLaunch
                if usesPreflight {
                    launch = AgentRestartLaunch(resume: resume) { environment in
                        #expect(environment["HTTPS_PROXY"] == proxy)
                        #expect(environment["TMUX_PANE"] == info.paneId)
                        #expect(environment["CTRLX_RESTART_FIXTURE"] == "private-provider-value")
                        #expect(environment["CTRLX_RESTART_CLEARED"] == nil)
                        if mode == "preflight-failed" {
                            throw AgentRestartError("Fixture: workspace routing unavailable")
                        }
                        try #require(try await run(["set-environment", "-t", "fixture", "CTRLX_RESTART_LATE", "late"]).isSuccess)
                    }
                } else {
                    launch = .init(resume: resume)
                }
                let gate = try #require(tmux.workflowInputGate)
                let claim = mode.hasPrefix("automatic") ? gate.claim(paneID: info.paneId) : nil
                var promptStarts = 0
                tmux.onAgentPromptLaunch = { target, directory, inputClaim, previousRuntime, pluginID, _ in
                    #expect(target.isSamePane(as: workspace))
                    #expect(directory == source.workingDirectory)
                    #expect(inputClaim.paneID == source.paneID && previousRuntime == runtime)
                    #expect(pluginID == source.pluginID)
                    promptStarts += 1
                }
                let editing = LockIsolated<Task<Void, Error>?>(nil)
                if mode == "automatic-input" {
                    try await gate.human(paneID: info.paneId) { }
                }
                let restart = {
                    try await tmux.restartAgent(.init(source: source, processID: pid, runtimeID: runtime), command: launch, inputClaim: claim) {
                        if mode == "changed" {
                            throw AgentRestartError("The Agent changed")
                        }
                        if mode == "automatic-input-late", let claim {
                            editing.setValue(Task { try await gate.human(paneID: info.paneId) { } })
                            while (try? gate.validate(claim)) != nil {
                                await Task.yield()
                            }
                        }
                        if cached {
                            // Production validation primes this same one-second
                            // cache immediately before sending SIGTERM.
                            let detected = await tmux.detectAgentPanesIfAvailable(processNamesByPlugin: ["codex": ["cat"]], refreshSnapshot: true)
                            #expect(detected?[info.paneId]?.processIDs == [pid])
                        }
                    }
                }
                let automaticRejection = mode == "automatic-input" || mode == "automatic-input-late"
                let restartRejected = mode == "changed" || mode == "preflight-failed" || automaticRejection
                if restartRejected || mode == "terminate-error" {
                    if automaticRejection {
                        await #expect(throws: AgentWorkflowError.self) { try await restart() }
                        try await editing.value?.value
                    } else {
                        let error = await #expect(throws: AgentRestartError.self) { try await restart() }
                        if mode == "preflight-failed" {
                            #expect(error?.message == "Fixture: workspace routing unavailable")
                        }
                    }
                    #expect(!FileManager.default.fileExists(atPath: marker.path))
                    #expect(AgentSessionIdentityClient.processRuntimeID(pid) == runtime)
                    if restartRejected {
                        let event = PluginEvent(pluginID: source.pluginID, sessionID: source.sessionID, tmuxPane: source.paneID)
                        #expect(try tmux.shouldCloseAgentPane(after: #require(AgentSessionEndContext(event: event, pane: pane)), eligible: true))
                    }
                } else if busy {
                    let task = Task { try await restart() }
                    defer { task.cancel() }
                    if mode == "busy" || cached {
                        for _ in 0..<120 where AgentSessionIdentityClient.processRuntimeID(pid) == runtime {
                            try await Task.sleep(for: .milliseconds(25))
                        }
                        try #require(AgentSessionIdentityClient.processRuntimeID(pid) == nil)
                        if cached {
                            await coordinator.windowManager.refreshDetectedAgentSessions(processNamesByPlugin: ["codex": ["cat"]])
                            let refreshed = coordinator.windowManager.paneStates[source.paneID]
                            // The production cached-PID lookup now returns nil,
                            // but the session's last verified owner must survive.
                            #expect(refreshed?.agentSession != nil)
                            #expect(refreshed?.agentSession?.processRuntimeID == runtime)
                            #expect(refreshed?.claudeSessionID == source.sessionID)
                        }
                        if !mode.hasSuffix("-late") {
                            await end()
                        }
                    }
                    await #expect(throws: AgentRestartError.self) { try await task.value }
                    if mode.hasSuffix("-late") {
                        await end()
                    }
                    #expect(!FileManager.default.fileExists(atPath: marker.path))
                    #expect(try AgentSessionIdentityClient.processRuntimeID(#require(children.first)) != nil)
                } else if mode != "normal-exit" {
                    try await restart()
                    if mode != "cli-error" {
                        for _ in 0..<80 where !FileManager.default.fileExists(atPath: marker.path) {
                            try await Task.sleep(for: .milliseconds(25))
                        }
                        let expected = usesPreflight ? "\(proxy)|private-provider-value||" : (mode == "environment" ? "resumed[fresh]" : "resumed")
                        #expect(try String(contentsOf: marker, encoding: .utf8) == expected)
                        if usesPreflight {
                            let permissions = try FileManager.default.attributesOfItem(atPath: marker.path)[.posixPermissions] as? Int
                            #expect(permissions == 0o600)
                        }
                    } else {
                        try await Task.sleep(for: .milliseconds(200))
                    }
                    #expect(AgentSessionIdentityClient.processRuntimeID(pid) == nil)
                }
                if usesPreflight {
                    #expect(try String(contentsOf: startupLoads, encoding: .utf8) == "loaded\n")
                }
                #expect(promptStarts == (["direct", "shell", "environment", "preflight-ready", "cli-error", "successor-exit", "successor-cached-exit"].contains(mode) ? 1 : 0))
                if ["normal-exit", "terminate-error", "successor-exit", "successor-cached-exit"].contains(mode) {
                    if mode.hasPrefix("successor") {
                        // Same conversation and pane, but the resumed process's
                        // ordinary exit must not inherit the predecessor's opt-out.
                        let detected = await tmux.detectAgentPanesIfAvailable(processNamesByPlugin: ["codex": ["cat"]], refreshSnapshot: true)
                        let nextPID = try #require(detected?[info.paneId]?.processIDs.first)
                        let nextRuntime: String = try #require(AgentSessionIdentityClient.processRuntimeID(nextPID))
                        pid = nextPID
                        pane.agentSession?.processRuntimeID = nextRuntime
                        #expect(pane.agentSession?.processRuntimeID != runtime)
                        coordinator.windowManager.setPaneStatesForPreview([pane])
                        if mode == "successor-cached-exit" {
                            try AgentRestartProcessClient.liveValue.terminate(nextPID, nextRuntime)
                            for _ in 0..<120 where AgentSessionIdentityClient.processRuntimeID(nextPID) == nextRuntime {
                                try await Task.sleep(for: .milliseconds(10))
                            }
                            try #require(AgentSessionIdentityClient.processRuntimeID(nextPID) == nil)
                            await coordinator.windowManager.refreshDetectedAgentSessions(processNamesByPlugin: ["codex": ["cat"]])
                            #expect(coordinator.windowManager.paneStates[source.paneID]?.agentSession?.processRuntimeID == nextRuntime)
                        }
                    } else {
                        try #require(try await run(["set-option", "-p", "-t", info.paneId, "remain-on-exit", "on"]).isSuccess)
                        try AgentRestartProcessClient.liveValue.terminate(pid, runtime)
                        for _ in 0..<120 where AgentSessionIdentityClient.processRuntimeID(pid) == runtime {
                            try await Task.sleep(for: .milliseconds(25))
                        }
                        try #require(AgentSessionIdentityClient.processRuntimeID(pid) == nil)
                    }
                    await end()
                    for _ in 0..<100 {
                        if try await !run(["has-session", "-t", "fixture"]).isSuccess {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    #expect(try await !run(["has-session", "-t", "fixture"]).isSuccess)
                    return
                }
                if !busy, !restartRejected {
                    await end()
                }
                if !restartRejected {
                    // Includes a late end after restart returned (CLI error and
                    // busy timeout), beyond the auto-close task's two-second grace.
                    try await Task.sleep(for: .milliseconds(2_300))
                }
                let after = await tmux.refreshPanes()
                #expect(after.count == 1 && after.first?.paneId == info.paneId && after.first?.workspaceIdentity == workspace)
                #expect(try await run(["display-message", "-p", "-t", info.paneId, "#{pane_dead}"]).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == "0")
                #expect(try await run(["show-options", "-p", "-q", "-t", info.paneId, "remain-on-exit"]).stdoutString.isEmpty)
                if mode == "direct" {
                    try await verifyNewLaunches(tmux: tmux, gate: gate, workspace: workspace, directory: directory.path, session: info.sessionName)
                }
            }
        } catch {
            _ = try? await run(["kill-server"])
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        _ = try? await run(["kill-server"])
        try FileManager.default.removeItem(at: directory)
    }

    private func verifyNewLaunches(tmux: TmuxService, gate: AgentWorkflowInputGate, workspace: WorkspacePaneIdentity, directory: String, session: String) async throws {
        var launches: [(workspace: WorkspacePaneIdentity, directory: String)] = []
        tmux.onAgentPromptLaunch = { target, path, inputClaim, previousRuntime, pluginID, folderTrust in
            #expect(previousRuntime == nil)
            #expect(pluginID == nil)
            #expect(folderTrust == nil)
            #expect(throws: Never.self) { try gate.validate(inputClaim) }
            launches.append((target, path))
        }
        let window = try await tmux.newWindow(
            sessionName: session, workingDirectory: directory,
            runCommand: "/bin/sleep 60", expectedWorkspacePane: workspace
        )
        let room = try await tmux.createSession(
            baseName: "new-agent", width: 80, height: 24,
            workingDirectory: directory, runCommand: "/bin/sleep 60"
        )
        let windowScope = try await tmux.captureWorkspacePane(target: window)
        let roomScope = try await tmux.captureWorkspacePane(target: room.paneId)
        try #require(launches.count == 2)
        #expect(launches[0].workspace.isSamePane(as: windowScope.identity))
        #expect(launches[0].directory == windowScope.info.currentPath)
        #expect(launches[1].workspace.isSamePane(as: roomScope.identity))
        #expect(launches[1].directory == roomScope.info.currentPath)
    }
}
