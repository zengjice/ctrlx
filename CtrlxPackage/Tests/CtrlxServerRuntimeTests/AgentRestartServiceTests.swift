import CtrlxLoopbackTestSupport
import ClaudeCodePluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import CtrlxVaultCore
import CtrlxVaultProtocol
import Dependencies
import Foundation
import PiPluginCore
import Testing
@testable import CodexPluginCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
struct AgentRestartServiceTests {
    @Test("pi rejects an unverified launcher before requesting exit")
    func piRuntimeCannotExitTheSource() async throws {
        let identity = try proof(plugin: "pi")
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in .init(executable: "/runtime/node", arguments: [], version: "v22.0.0") }
        } operation: {
            let core = PiPluginCore(sidecar: EchoPluginCore())
            var exits = 0
            let service = AgentRestartService(capture: { _, _ in identity }, core: { _ in core }, resume: { _, _ in exits += 1 })
            await #expect(throws: AgentResumeConfigurationError.self) { try await service.restart(.init(source: identity.source, runtimeID: identity.runtimeID)) }
            #expect(exits == 0)
        }
    }

    @Test("Only verified process tokens replace the session's last known owner")
    func publishesProcessIncarnation() async throws {
        let runtime = LockIsolated<String?>("first")
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in runtime.value }
        } operation: {
            let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
            let manager = MirrorWindowManager(
                settings: AppSettings(),
                tmuxService: tmux,
                paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                editorSessionManager: EditorSessionManager()
            )
            manager.updatePaneStates(from: [.init(paneId: "%1", target: "work:0.0", sessionName: "work", windowIndex: 0, tmuxWindowId: "@1", paneIndex: 0, command: "codex", currentPath: "/repo", width: 80, height: 24, isActive: true)])
            manager.applyState(pluginID: "codex", sessionID: UUID().uuidString, state: .working, tmuxPane: "%1", projectPath: "/repo")
            let detected: [String: TmuxService.DetectedAgentPane] = ["%1": .init(path: "/repo", pluginID: "codex", processIDs: ["123"])]
            #expect(manager.reconcileDetectedAgentSessions(detected))
            #expect(manager.paneStates["%1"]?.agentSession?.processRuntimeID == "first")
            #expect(manager.paneStates["%1"]?.agentSession?.isWorking == true)
            runtime.setValue("replacement")
            #expect(manager.reconcileDetectedAgentSessions(detected))
            #expect(manager.paneStates["%1"]?.agentSession?.processRuntimeID == "replacement")
            runtime.setValue(nil)
            #expect(!manager.reconcileDetectedAgentSessions(detected))
            #expect(manager.paneStates["%1"]?.agentSession?.processRuntimeID == "replacement")
            // A verified successor keeps its identity through a scan miss,
            // but does not inherit the previous process's working state.
            #expect(manager.paneStates["%1"]?.agentSession?.isWorking == false)
        }
    }

    private func proof(plugin: String) throws -> AgentSessionIdentity {
        let source = try #require(AgentForkSource(pane: .init(
            paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/project with spaces",
            agentSession: .init(paneId: "%1", pluginID: plugin), claudeSessionID: UUID().uuidString,
            workspaceIdentity: .init(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        )))
        return .init(source: source, processID: "123", runtimeID: "original")
    }

    @Test("Exit and Resume retains the model and effort changed inside the running Codex", arguments: [false, true])
    func liveModelSelection(logout: Bool) async throws {
        let identity = try proof(plugin: "codex")
        let core = CodexPluginCore()
        let catalog = [AgentModelOption(id: "gpt-6.1-sol", name: "GPT-6.1-Sol", efforts: ["high", "xhigh", "max"], defaultEffort: "high")]
        let live = try #require(core.modelSelection(lines: [
            "• Model changed to gpt-6.1-sol max for this session only",
            "• Model changed to gpt-6.1-sol xhigh for this session only",
            "› Ask Codex to do anything",
            "GPT-6.1-Sol xhigh fast · ~ · ops",
        ], models: catalog))
        var resumed = false
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/agent", arguments: ["--model", "gpt-6.2-astra", "-c", "model_reasoning_effort=max", "-c", #"service_tier="fast""#])
            }
            $0[AgentForkHistoryClient.self].root = { _, roots, _ in try #require(roots.first) }
            $0[AgentResumeExecutableClient.self].resolve = { _, _ in "/agent" }
        } operation: {
            let service = AgentRestartService(capture: { _, _ in identity }, core: { _ in core }, models: { proof in
                #expect(proof == identity)
                return .init(runtimeID: proof.runtimeID, models: catalog, selection: live, unavailableReason: nil)
            }, resume: { _, launch in
                let text = launch.resume.command.args.joined(separator: " ")
                #expect(text.contains(#"model="gpt-6.1-sol""#))
                #expect(text.contains(#"model_reasoning_effort="xhigh""#))
                #expect(text.contains(#"service_tier="fast""#))
                #expect(!text.contains("gpt-6.2-astra") && !text.contains("max"))
                #expect(text.contains(identity.source.sessionID))
                resumed = true
            })
            try await service.restart(.init(source: identity.source, runtimeID: identity.runtimeID, logoutBeforeResume: logout))
            #expect(resumed)
        }
    }

    @Test("A model snapshot from a replacement process cannot restart the source")
    func staleModelSnapshot() async throws {
        let identity = try proof(plugin: "codex")
        var stopped = false
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in .init(executable: "/agent", arguments: []) }
        } operation: {
            let service = AgentRestartService(capture: { _, _ in identity }, core: { _ in CodexPluginCore() }, models: { _ in
                .init(runtimeID: "replacement", models: [], selection: .init(model: "wrong-model", effort: "max"), unavailableReason: nil)
            }, resume: { _, _ in stopped = true })
            await #expect(throws: AgentRestartError.self) { try await service.restart(.init(source: identity.source, runtimeID: identity.runtimeID)) }
            #expect(!stopped)
        }
    }

    @Test("Restart refreshes a verified conversation switch and distinguishes an unavailable writer", arguments: [false, true], [false, true])
    func liveConversationVerification(switched: Bool, hookOwned: Bool) async throws {
        let old = try proof(plugin: "codex")
        let workspace = try #require(old.source.workspaceIdentity)
        let changedID = UUID().uuidString
        let writer = LockIsolated<String?>(switched ? changedID : nil)
        let stored = LockIsolated<AgentSessionIdentity?>(old)
        let signals = LockIsolated(0)
        let separator = String(PaneInfo.fieldSeparator)
        let paneRow = [
            "%1",
            "work",
            "0",
            "0",
            "codex",
            old.source.workingDirectory,
            "80",
            "24",
            "1",
            "",
            "",
            "",
            "1",
            "",
            "",
            "",
            "@1",
            workspace.serverID,
            workspace.sessionID.uuidString,
            workspace.windowID.uuidString,
            workspace.paneID.uuidString,
            "$1",
        ].joined(separator: separator)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { $0 == old.processID ? old.runtimeID : nil }
            $0[AgentSessionIdentityClient.self].load = { _ in stored.value }
            $0[AgentSessionIdentityClient.self].save = { stored.setValue($0)
                return true
            }
            $0[AgentSessionIdentityClient.self].invalidate = { _ in stored.setValue(nil) }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in writer.value }
            $0[AgentRestartProcessClient.self].terminate = { _, _ in signals.withValue { $0 += 1 } }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n123 100 codex"
                } else if arguments.last?.contains("#{pane_pid}") == true {
                    output = ["%1", "100", old.source.workingDirectory].joined(separator: separator)
                } else if arguments.contains("list-panes") || arguments.contains("display-message") {
                    output = paneRow
                } else if arguments.contains("list-clients") {
                    output = ""
                } else {
                    throw AgentRestartError("Unexpected process request")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.pluginRegistry = PluginRegistry()
            let manager = coordinator.windowManager
            manager.updatePaneStates(from: await coordinator.tmuxService.refreshPanes())
            await coordinator.refreshAgentCommandIdentity()
            if hookOwned {
                manager.applyState(pluginID: "codex", sessionID: old.source.sessionID, state: .working, tmuxPane: "%1", projectPath: old.source.workingDirectory)
            }
            var published: [String] = []
            manager.onAgentProcessReconciliationChanged = { [weak manager] in
                if let id = manager?.paneStates["%1"]?.claudeSessionID {
                    published.append(id)
                }
            }
            let error = await #expect(throws: AgentRestartError.self) {
                try await coordinator.restartAgentSession(.init(source: old.source, runtimeID: old.runtimeID))
            }
            #expect(error?.message.hasPrefix(switched ? "The active conversation changed." : "Could not verify the active conversation.") == true)
            let expected = switched ? changedID : old.source.sessionID
            let pane = try #require(manager.paneStates["%1"])
            #expect(pane.claudeSessionID == expected)
            #expect(pane.agentSession?.state == (hookOwned && !switched ? .working : .idle))
            #expect(stored.value?.source.sessionID == expected)
            #expect(published == (switched ? [changedID] : []))
            // A fresh request for the verified identity reaches command preparation.
            // The fixture has no enabled plugin, so it cannot start a restart.
            writer.setValue(expected)
            let source = try #require(AgentForkSource(pane: pane))
            let retry = await #expect(throws: AgentRestartError.self) {
                try await coordinator.restartAgentSession(.init(source: source, runtimeID: old.runtimeID))
            }
            #expect(retry?.message == "This Agent does not support Resume.")
            #expect(signals.value == 0)
        }
    }

    @Test("Both native plugins preserve conversation and config; a retry does not stop the replacement", arguments: ["codex", "claude-code"], [false, true])
    func sameConversation(plugin: String, logout: Bool) async throws {
        let proof = try proof(plugin: plugin)
        let core: any AgentSessionResuming = plugin == "codex" ? CodexPluginCore() : ClaudeCodePluginCore()
        var commands: [AgentForkLaunch] = []
        var captures = 0
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/original/agent", arguments: ["--model", "fixture-model"], configurationRoots: ["CODEX_HOME": "/private/config", "CLAUDE_CONFIG_DIR": "/private/config"])
            }
            $0[AgentForkHistoryClient.self].root = { _, roots, _ in try #require(roots.first) }
            $0[AgentResumeExecutableClient.self].resolve = { recorded, _ in try #require(recorded) }
            $0[CodexAccountClient.self].checkResume = { command, directory in
                #expect(plugin == "codex" && !logout)
                #expect(command.command == "/original/agent")
                #expect(command.env["CODEX_HOME"] == "/private/config")
                #expect(directory == proof.source.workingDirectory)
            }
        } operation: {
            let service = AgentRestartService(capture: { request, _ in
                #expect(request.matches(proof.source, runtimeID: proof.runtimeID))
                captures += 1
                return proof
            }, core: { _ in core }, resume: { identity, command in
                #expect(identity == proof)
                try await command.checkReadiness?(command.resume.command.env)
                commands.append(command.resume)
            })
            let request = RestartAgentSession(source: proof.source, runtimeID: proof.runtimeID, logoutBeforeResume: logout)
            try await service.restart(request)
            try await service.restart(request)
            await #expect(throws: AgentRestartError.self) {
                try await service.restart(.init(requestID: request.requestID, source: proof.source, runtimeID: proof.runtimeID, logoutBeforeResume: !logout))
            }
            #expect(commands.count == 1 && captures == 2)
            let command = try #require(commands.first).command
            #expect(command.env[plugin == "codex" ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR"] == "/private/config")
            if logout {
                #expect(command.command == "/bin/sh")
                let script = try #require(command.args.last)
                #expect(script.hasPrefix(plugin == "codex" ? "if '/original/agent' 'logout';" : "if '/original/agent' 'auth' 'logout';"))
                let resume = try plugin == "codex"
                    ? ["/usr/bin/python3", "-I", #require(CodexNativeChatLaunch.launcherPath), "launch", "/original/agent", "resume", proof.source.sessionID]
                    : ["/original/agent", "--resume", proof.source.sessionID]
                #expect(script.contains("exec " + resume.map(\.posixSingleQuoted).joined(separator: " ")))
                #expect(script.contains("'--model' 'fixture-model'"))
                #expect(!script.contains("'login'"))
                return
            }
            let arguments: [String]
            if plugin == "codex" {
                #expect(command.command == "/usr/bin/python3")
                #expect(try command.args.prefix(4) == ["-I", #require(CodexNativeChatLaunch.launcherPath), "launch", "/original/agent"])
                arguments = Array(command.args.dropFirst(4))
                #expect(arguments.prefix(4) == ["resume", proof.source.sessionID, "-C", proof.source.workingDirectory])
                #expect(arguments.contains("--no-daemon"))
            } else {
                #expect(command.command == "/original/agent")
                arguments = command.args
                #expect(arguments.prefix(2) == ["--resume", proof.source.sessionID])
            }
            #expect(arguments.contains(proof.source.sessionID) && arguments.contains("fixture-model"))
            #expect(!arguments.contains("--last") && !arguments.contains("--fork-session"))
        }
    }

    @Test("History, invocation and process failures are rejected before exit", arguments: ["history", "invocation", "process", "identity", "stale-request"], [false, true])
    func preflightFailure(failure: String, logout: Bool) async throws {
        let proof = try proof(plugin: "codex")
        var captures = 0
        var stopped = false
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                if failure == "invocation" {
                    throw AgentRestartError("Unavailable startup config")
                }
                return .init(executable: "/original/agent", arguments: [])
            }
            $0[AgentForkHistoryClient.self].root = { _, roots, _ in
                if failure == "history" {
                    throw AgentRestartError("Unavailable history")
                }
                return try #require(roots.first)
            }
            $0[AgentResumeExecutableClient.self].resolve = { _, _ in "/original/agent" }
            $0[CodexAccountClient.self].checkResume = { _, _ in }
        } operation: {
            let service = AgentRestartService(capture: { _, _ in
                captures += 1
                if failure == "identity" {
                    throw AgentRestartError("Unverified conversation")
                }
                return (captures == 2 && failure == "process") || failure == "stale-request" ? .init(source: proof.source, processID: "456", runtimeID: "replacement") : proof
            }, core: { _ in CodexPluginCore() }, resume: { _, _ in stopped = true })
            await #expect(throws: AgentRestartError.self) { try await service.restart(.init(source: proof.source, runtimeID: proof.runtimeID, logoutBeforeResume: logout)) }
            #expect(!stopped)
        }
    }

    @Test("Unavailable Codex workspace routing keeps the current Agent running")
    func codexWorkspaceRoutingFailureKeepsSource() async throws {
        let source = try proof(plugin: "codex")
        var resumed = false
        await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/agent", arguments: ["-c", #"model_provider="openai""#])
            }
            $0[AgentForkHistoryClient.self].root = { _, roots, _ in try #require(roots.first) }
            $0[AgentResumeExecutableClient.self].resolve = { _, _ in "/agent" }
            $0[CodexAccountClient.self].checkResume = { command, _ in
                #expect(command.args == ["--config", #"model_provider="openai""#])
                throw CodexAccountError.workspaceRouting
            }
        } operation: {
            let service = AgentRestartService(capture: { _, _ in source }, core: { _ in CodexPluginCore() }, resume: { _, command in
                try await command.checkReadiness?(command.resume.command.env)
                resumed = true
            })
            let error = await #expect(throws: AgentResumeConfigurationError.self) {
                try await service.restart(.init(source: source.source, runtimeID: source.runtimeID))
            }
            #expect(error?.message.contains("workspace routing") == true)
            #expect(!resumed)
        }
    }

    @Test("Logging out an API Provider is rejected before stopping its Agent", arguments: ["codex", "claude-code"])
    func apiProvider(plugin: String) async throws {
        let proof = try proof(plugin: plugin)
        let core: any AgentSessionResuming = plugin == "codex" ? CodexPluginCore() : ClaudeCodePluginCore()
        var stopped = false
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/agent", arguments: [], providerID: "custom-api")
            }
            $0[AgentForkHistoryClient.self].root = { _, roots, _ in try #require(roots.first) }
        } operation: {
            let service = AgentRestartService(capture: { _, _ in proof }, core: { _ in core }, resume: { _, _ in stopped = true })
            let error = await #expect(throws: AgentProviderError.self) {
                try await service.restart(.init(source: proof.source, runtimeID: proof.runtimeID, logoutBeforeResume: true))
            }
            #expect(error?.localizedDescription.contains("Do not log out.") == true)
            #expect(!stopped)
        }
    }

    @Test("Concurrent clients cannot independently restart the same Agent")
    func concurrentRequests() async throws {
        let proof = try proof(plugin: "codex")
        let entered = AsyncStream<Void>.makeStream(), released = AsyncStream<Void>.makeStream()
        defer { entered.continuation.finish()
            released.continuation.finish()
        }
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in .init(executable: "/agent", arguments: []) }
            $0[AgentForkHistoryClient.self].root = { _, roots, _ in try #require(roots.first) }
            $0[AgentResumeExecutableClient.self].resolve = { _, _ in "/agent" }
            $0[CodexAccountClient.self].checkResume = { _, _ in }
        } operation: {
            var count = 0
            let service = AgentRestartService(capture: { _, _ in proof }, core: { _ in CodexPluginCore() }, resume: { _, _ in
                count += 1
                entered.continuation.yield(())
                var iterator = released.stream.makeAsyncIterator()
                _ = await iterator.next()
            })
            let request = RestartAgentSession(source: proof.source, runtimeID: proof.runtimeID)
            let first = Task { try await service.restart(request) }
            var iterator = entered.stream.makeAsyncIterator()
            _ = await iterator.next()
            await #expect(throws: AgentRestartError.self) { try await service.restart(.init(source: proof.source, runtimeID: proof.runtimeID)) }
            let duplicate = Task { try await service.restart(request) }
            released.continuation.yield(())
            try await first.value
            try await duplicate.value
            #expect(count == 1)
        }
    }

    @Test("R01: targetDefault and custom cross-account Fork still re-verify conversation identity after reading startup invocation", arguments: [AgentForkModelPolicy.targetDefault, .custom], [true, false])
    func r01TargetDefaultAndCustomReverifyConversationIdentityAfterInvocation(
        policy: AgentForkModelPolicy,
        switched: Bool
    ) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r01-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let accountRegistry = AccountRegistry(
            ctrlxRootDirectory: root.appendingPathComponent(".cx"),
            homeDirectory: root
        )
        var c1 = try accountRegistry.allocateAccount(pluginID: "codex", alias: "Source Pro")
        c1.accountHint = "source@example.test"
        try accountRegistry.registerAccount(c1)
        let c1Path = c1.path
        var c2 = try accountRegistry.allocateAccount(pluginID: "codex", alias: "Target Pro")
        c2.accountHint = "target@example.test"
        try accountRegistry.registerAccount(c2)

        let old = try proof(plugin: "codex")
        let workspace = try #require(old.source.workspaceIdentity)
        let changedID = UUID().uuidString
        let writer = LockIsolated<String?>(old.source.sessionID)
        let stored = LockIsolated<AgentSessionIdentity?>(old)
        let modelReads = LockIsolated(0)
        let worktreeCalls = LockIsolated(0)
        let forkCopyCalls = LockIsolated(0)

        let rolloutPath = URL(fileURLWithPath: c1Path)
            .appendingPathComponent("sessions/2026/04/01/rollout-2026-04-01T00-00-00-\(old.source.sessionID).jsonl")
        try FileManager.default.createDirectory(at: rolloutPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(old.source.sessionID)\",\"cwd\":\"\(old.source.workingDirectory)\"}}\n".utf8)
            .write(to: rolloutPath)

        let separator = String(PaneInfo.fieldSeparator)
        let paneRow = [
            "%1",
            "work",
            "0",
            "0",
            "codex",
            old.source.workingDirectory,
            "80",
            "24",
            "1",
            "",
            "",
            "",
            "1",
            "",
            "",
            "",
            "@1",
            workspace.serverID,
            workspace.sessionID.uuidString,
            workspace.windowID.uuidString,
            workspace.paneID.uuidString,
            "$1",
        ].joined(separator: separator)

        let sentinelMessage = "r01-fork-copy-reached"
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AccountRegistryClient.self] = .backed(by: accountRegistry)
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkHistoryClient.self].root = { _, _, _ in c1Path }
            $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: c1Path, filePath: rolloutPath.path) }
            $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
            $0[AgentSessionIdentityClient.self].runtimeID = { $0 == old.processID ? old.runtimeID : nil }
            $0[AgentSessionIdentityClient.self].load = { _ in stored.value }
            $0[AgentSessionIdentityClient.self].save = {
                stored.setValue($0)
                return true
            }
            $0[AgentSessionIdentityClient.self].invalidate = { _ in stored.setValue(nil) }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in writer.value }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                if switched {
                    // Simulate same PID switching to another conversation while reading startup invocation.
                    writer.setValue(changedID)
                }
                return .init(
                    executable: "/opt/homebrew/bin/codex",
                    arguments: [],
                    configurationRoots: ["CODEX_HOME": c1Path],
                    providerID: "openai:c1"
                )
            }
            $0[WorkspaceAgentProcessClient.self].modelContext = { _, _, _, _ in
                modelReads.withValue { $0 += 1 }
                throw AgentModelError("Live model discovery must not run for targetDefault/custom")
            }
            $0[AgentForkWorktreeClient.self].create = { directory, request in
                worktreeCalls.withValue { $0 += 1 }
                return "\(directory)/.worktrees/\(request.name)"
            }
            $0[CodexForkClient.self].forkThread = { _ in
                forkCopyCalls.withValue { $0 += 1 }
                throw AgentForkError(sentinelMessage)
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n123 100 codex"
                } else if arguments.last?.contains("#{pane_pid}") == true {
                    output = ["%1", "100", old.source.workingDirectory].joined(separator: separator)
                } else if arguments.contains("list-panes") || arguments.contains("display-message") {
                    output = paneRow
                } else if arguments.contains("list-clients") {
                    output = ""
                } else {
                    throw AgentRestartError("Unexpected process request: \(executable) \(arguments)")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            let registry = PluginRegistry()
            try await registry.enable(
                "codex",
                host: MockPluginHost(),
                env: .init(
                    pluginRoot: root,
                    stateDir: root,
                    appVersion: "test",
                    settings: JSONEncoder().encode(CodexSettings(commandPath: "/opt/homebrew/bin/codex", exportTelemetry: false)),
                    marketplaceSource: root
                )
            )
            coordinator.pluginRegistry = registry

            do {
                let manager = coordinator.windowManager
                manager.updatePaneStates(from: await coordinator.tmuxService.refreshPanes())
                await coordinator.refreshAgentCommandIdentity()
                manager.applyState(pluginID: "codex", sessionID: old.source.sessionID, state: .idle, tmuxPane: "%1", projectPath: old.source.workingDirectory)

                let pane = try #require(manager.paneStates["%1"])
                let source = try #require(AgentForkSource(pane: pane))
                let request = ForkAgentSession(
                    source: source,
                    worktree: .init(name: "r01-wt", expectedHead: "deadbeef", allowUncommittedChanges: true),
                    targetProviderID: "openai:c2",
                    inheritsSourceConfiguration: false,
                    modelPolicy: policy,
                    modelSelection: policy == .custom ? .init(model: "gpt-5.4", effort: "high") : nil
                )

                let error = await #expect(throws: (any Error).self) {
                    try await coordinator.forkAgentSession(request, expectedWorkspacePane: workspace)
                }
                if switched {
                    #expect(error?.localizedDescription.contains("The active conversation changed.") == true)
                    #expect(modelReads.value == 0)
                    #expect(worktreeCalls.value == 0)
                    #expect(forkCopyCalls.value == 0)
                } else {
                    // Preserved path: unchanged conversation skips live model discovery and reaches worktree + fork copy.
                    #expect(error?.localizedDescription.contains(sentinelMessage) == true)
                    #expect(modelReads.value == 0)
                    #expect(worktreeCalls.value == 1)
                    #expect(forkCopyCalls.value == 1)
                }
            } catch {
                await registry.disable("codex")
                throw error
            }
            await registry.disable("codex")
        }
    }

    @Test("R02: Failed forced process scan never falls back to a <1s cached snapshot across Restart, Fork, and preloaded scan modes")
    func r02ForcedRefreshFailureNeverReusesStaleCachedSnapshot() async throws {
        let old = try proof(plugin: "codex")
        let workspace = try #require(old.source.workspaceIdentity)
        let stored = LockIsolated<AgentSessionIdentity?>(old)
        let psShouldFail = LockIsolated(false)
        let signals = LockIsolated(0)
        let separator = String(PaneInfo.fieldSeparator)
        let paneRow = [
            "%1",
            "work",
            "0",
            "0",
            "codex",
            old.source.workingDirectory,
            "80",
            "24",
            "1",
            "",
            "",
            "",
            "1",
            "",
            "",
            "",
            "@1",
            workspace.serverID,
            workspace.sessionID.uuidString,
            workspace.windowID.uuidString,
            workspace.paneID.uuidString,
            "$1",
        ].joined(separator: separator)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { $0 == old.processID ? old.runtimeID : nil }
            $0[AgentSessionIdentityClient.self].load = { _ in stored.value }
            $0[AgentSessionIdentityClient.self].save = {
                stored.setValue($0)
                return true
            }
            $0[AgentSessionIdentityClient.self].invalidate = { _ in stored.setValue(nil) }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in old.source.sessionID }
            $0[AgentRestartProcessClient.self].terminate = { _, _ in signals.withValue { $0 += 1 } }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    if psShouldFail.value {
                        return .init(exitCode: 1, stdout: Data(), stderr: Data("ps failed".utf8))
                    }
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex".utf8), stderr: Data())
                }
                let output: String
                if arguments.last?.contains("#{pane_pid}") == true {
                    output = ["%1", "100", old.source.workingDirectory].joined(separator: separator)
                } else if arguments.contains("list-panes") || arguments.contains("display-message") {
                    output = paneRow
                } else if arguments.contains("list-clients") {
                    output = ""
                } else {
                    throw AgentRestartError("Unexpected process request")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.pluginRegistry = PluginRegistry()
            let manager = coordinator.windowManager
            manager.updatePaneStates(from: await coordinator.tmuxService.refreshPanes())

            // 1. Prime TmuxService's 1s cached single-agent snapshot.
            let initialScan = await coordinator.refreshAgentCommandIdentity()
            #expect(initialScan?["%1"]?.processIDs == ["123"])
            #expect(coordinator.tmuxService.cachedAgentPaneShellPIDs(for: ["%1"]) == [100])

            let pane = try #require(manager.paneStates["%1"])
            let source = try #require(AgentForkSource(pane: pane))

            // 2. Immediately fail `/bin/ps` while the <1s cache is still fresh.
            psShouldFail.setValue(true)

            // Restart path (`.fresh`) must fail closed.
            await #expect(throws: AgentRestartError.self) {
                try await coordinator.restartAgentSession(.init(source: source, runtimeID: old.runtimeID))
            }
            // Fork/Handoff direct capture (`.fresh`) must fail closed.
            await #expect(throws: AgentRestartError.self) {
                try await coordinator.captureAgentForkIdentity(source, runtimeID: old.runtimeID, scanMode: .fresh)
            }
            // Fork `prepare()`/`fork()` refresh + `.preloaded(nil)` must fail closed.
            let failedRefresh = await coordinator.refreshAgentCommandIdentity()
            #expect(failedRefresh == nil)
            await #expect(throws: AgentRestartError.self) {
                try await coordinator.captureAgentForkIdentity(source, runtimeID: old.runtimeID, scanMode: .preloaded(failedRefresh))
            }
            #expect(signals.value == 0)
            // CLICallerAuthorizer's cached shell PID lookup remains intact.
            #expect(coordinator.tmuxService.cachedAgentPaneShellPIDs(for: ["%1"]) == [100])

            // 3. Preserved path: once `/bin/ps` recovers, both `.fresh` and `.preloaded(scan)` succeed.
            psShouldFail.setValue(false)
            let directCaptured = try await coordinator.captureAgentForkIdentity(source, runtimeID: old.runtimeID, scanMode: .fresh)
            #expect(directCaptured.processID == old.processID)

            let recoveredScan = await coordinator.refreshAgentCommandIdentity()
            #expect(recoveredScan?["%1"]?.processIDs == ["123"])
            let preloadedCaptured = try await coordinator.captureAgentForkIdentity(source, runtimeID: old.runtimeID, scanMode: .preloaded(recoveredScan))
            #expect(preloadedCaptured.processID == old.processID)
        }
    }

    @Test("R02 (Round 2): Concurrent Fork/Prepare requests carry isolated per-request scans and survive sibling scan completion or failure", arguments: [false, true])
    func r02ConcurrentForkAndPrepareNeverContendOnSharedScan(siblingScanFails: Bool) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r02-conc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let accountRegistry = AccountRegistry(
            ctrlxRootDirectory: root.appendingPathComponent(".cx"),
            homeDirectory: root
        )
        var c1 = try accountRegistry.allocateAccount(pluginID: "codex", alias: "Source Pro")
        c1.accountHint = "source@example.test"
        try accountRegistry.registerAccount(c1)
        let c1Path = c1.path
        var c2 = try accountRegistry.allocateAccount(pluginID: "codex", alias: "Target Pro")
        c2.accountHint = "target@example.test"
        try accountRegistry.registerAccount(c2)

        let dirA = root.appendingPathComponent("repoA").path
        let dirB = root.appendingPathComponent("repoB").path
        try FileManager.default.createDirectory(atPath: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: dirB, withIntermediateDirectories: true)

        let sessionA = UUID().uuidString
        let sessionB = UUID().uuidString
        let wsA = WorkspacePaneIdentity(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let wsB = WorkspacePaneIdentity(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sourceA = try #require(AgentForkSource(pane: .init(
            paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: dirA,
            agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: sessionA,
            workspaceIdentity: wsA
        )))
        let sourceB = try #require(AgentForkSource(pane: .init(
            paneId: "%2", sessionName: "work", tmuxWindowId: "@2", currentPath: dirB,
            agentSession: .init(paneId: "%2", pluginID: "codex"), claudeSessionID: sessionB,
            workspaceIdentity: wsB
        )))
        let idA = AgentSessionIdentity(source: sourceA, processID: "123", runtimeID: "rt-A")
        let idB = AgentSessionIdentity(source: sourceB, processID: "124", runtimeID: "rt-B")

        let rolloutA = URL(fileURLWithPath: c1Path).appendingPathComponent("sessions/2026/04/01/rollout-2026-04-01T00-00-00-\(sessionA).jsonl")
        let rolloutB = URL(fileURLWithPath: c1Path).appendingPathComponent("sessions/2026/04/01/rollout-2026-04-01T00-00-01-\(sessionB).jsonl")
        try FileManager.default.createDirectory(at: rolloutA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(sessionA)\",\"cwd\":\"\(dirA)\"}}\n".utf8).write(to: rolloutA)
        try Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(sessionB)\",\"cwd\":\"\(dirB)\"}}\n".utf8).write(to: rolloutB)

        let separator = String(PaneInfo.fieldSeparator)
        let rowA = ["%1", "work", "0", "0", "codex", dirA, "80", "24", "1", "", "", "", "1", "", "", "", "@1", wsA.serverID, wsA.sessionID.uuidString, wsA.windowID.uuidString, wsA.paneID.uuidString, "$1"].joined(separator: separator)
        let rowB = ["%2", "work", "1", "0", "codex", dirB, "80", "24", "0", "", "", "", "1", "", "", "", "@2", wsB.serverID, wsB.sessionID.uuidString, wsB.windowID.uuidString, wsB.paneID.uuidString, "$1"].joined(separator: separator)

        let storedByPane = LockIsolated<[String: AgentSessionIdentity]>([
            "%1": idA,
            "%2": idB,
        ])
        let psShouldFail = LockIsolated(false)
        let aPausedInResolve = AsyncStream<Void>.makeStream()
        let releaseA = AsyncStream<Void>.makeStream()
        let reachedForkCopyA = LockIsolated(false)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AccountRegistryClient.self] = .backed(by: accountRegistry)
            $0[AgentForkWorktreeClient.self].inspect = { dir in
                .init(repositoryRoot: dir, primaryRoot: dir, head: "abc123", relativeDirectory: "", hasUncommittedChanges: false)
            }
            $0[AgentForkWorktreeClient.self].create = { dir, req in "\(dir)/.worktrees/\(req.name)" }
            $0[RoomDirectoryClient.self].resolve = { path in
                if path == dirA {
                    aPausedInResolve.continuation.yield(())
                    aPausedInResolve.continuation.finish()
                    for await _ in releaseA.stream { break }
                }
                return path
            }
            $0[AgentForkHistoryClient.self].root = { _, _, _ in c1Path }
            $0[AgentForkHistoryClient.self].locate = { sid, _, _ in
                .init(root: c1Path, filePath: sid == sessionA ? rolloutA.path : rolloutB.path)
            }
            $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in
                pid == "123" ? "rt-A" : pid == "124" ? "rt-B" : nil
            }
            $0[AgentSessionIdentityClient.self].load = { paneID in
                storedByPane.value[paneID]
            }
            $0[AgentSessionIdentityClient.self].save = { identity in
                storedByPane.withValue { $0[identity.source.paneID] = identity }
                return true
            }
            $0[AgentSessionIdentityClient.self].invalidate = { _ in }
            $0[AgentSessionIdentityClient.self].codexSessionID = { pid, _ in
                pid == "123" ? sessionA : pid == "124" ? sessionB : nil
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(
                    executable: "/opt/homebrew/bin/codex",
                    arguments: [],
                    configurationRoots: ["CODEX_HOME": c1Path],
                    providerID: "openai:c1"
                )
            }
            $0[CodexForkClient.self].forkThread = { req in
                if req.sourceSessionID == sessionA {
                    reachedForkCopyA.setValue(true)
                    throw AgentForkError("r02-fork-A-reached")
                }
                throw AgentForkError("r02-fork-B-reached")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    if psShouldFail.value {
                        return .init(exitCode: 1, stdout: Data(), stderr: Data("ps failed".utf8))
                    }
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex\n200 1 zsh\n124 200 codex".utf8), stderr: Data())
                }
                let output: String
                if arguments.last?.contains("#{pane_pid}") == true {
                    output = [
                        ["%1", "100", dirA].joined(separator: separator),
                        ["%2", "200", dirB].joined(separator: separator),
                    ].joined(separator: "\n")
                } else if arguments.contains("display-message") {
                    if let targetIdx = arguments.firstIndex(of: "-t"), arguments.indices.contains(targetIdx + 1) {
                        output = arguments[targetIdx + 1] == "%2" ? rowB : rowA
                    } else {
                        output = rowA
                    }
                } else if arguments.contains("list-panes") {
                    output = [rowA, rowB].joined(separator: "\n")
                } else if arguments.contains("list-clients") {
                    output = ""
                } else {
                    throw AgentRestartError("Unexpected process request: \(executable) \(arguments)")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            let registry = PluginRegistry()
            try await registry.enable(
                "codex",
                host: MockPluginHost(),
                env: .init(
                    pluginRoot: root,
                    stateDir: root,
                    appVersion: "test",
                    settings: JSONEncoder().encode(CodexSettings(commandPath: "/opt/homebrew/bin/codex", exportTelemetry: false)),
                    marketplaceSource: root
                )
            )
            coordinator.pluginRegistry = registry

            do {
                let manager = coordinator.windowManager
                manager.updatePaneStates(from: await coordinator.tmuxService.refreshPanes())
                await coordinator.refreshAgentCommandIdentity()
                manager.applyState(pluginID: "codex", sessionID: sessionA, state: .idle, tmuxPane: "%1", projectPath: dirA)
                manager.applyState(pluginID: "codex", sessionID: sessionB, state: .idle, tmuxPane: "%2", projectPath: dirB)

                let paneA = try #require(manager.paneStates["%1"])
                let paneB = try #require(manager.paneStates["%2"])
                let liveSourceA = try #require(AgentForkSource(pane: paneA))
                let liveSourceB = try #require(AgentForkSource(pane: paneB))

                // Start Fork A (with Worktree so preflight consumes A's initial per-request scan after resolving dirA).
                let reqA = ForkAgentSession(
                    source: liveSourceA,
                    worktree: .init(name: "wt-a", expectedHead: "abc123", allowUncommittedChanges: true),
                    targetProviderID: "openai:c2",
                    inheritsSourceConfiguration: false,
                    modelPolicy: .targetDefault
                )
                let taskA = Task {
                    try await coordinator.forkAgentSession(reqA, expectedWorkspacePane: wsA)
                }

                // Wait until Fork A has completed its initial refresh and suspended in `directories.resolve(dirA)`.
                for await _ in aPausedInResolve.stream { break }

                // Interleave sibling Prepare B on pane %2 while Fork A is suspended.
                if siblingScanFails {
                    psShouldFail.setValue(true)
                    await #expect(throws: AgentRestartError.self) {
                        _ = try await coordinator.prepareAgentFork(liveSourceB, expectedWorkspacePane: wsB, includeHandoffPreview: false)
                    }
                    psShouldFail.setValue(false)
                } else {
                    let prepB = try await coordinator.prepareAgentFork(liveSourceB, expectedWorkspacePane: wsB, includeHandoffPreview: false)
                    #expect(prepB.source == liveSourceB)
                    #expect(prepB.sourceSettings?.providerID == "openai:c1")
                }

                // Release Fork A: A must still consume its own per-request scan and reach fork copy cleanly.
                releaseA.continuation.yield(())
                releaseA.continuation.finish()
                let errA = await #expect(throws: (any Error).self) {
                    try await taskA.value
                }
                #expect(errA?.localizedDescription.contains("r02-fork-A-reached") == true)
                #expect(reachedForkCopyA.value)
            } catch {
                await registry.disable("codex")
                throw error
            }
            await registry.disable("codex")
        }
    }
}
