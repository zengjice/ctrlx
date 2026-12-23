import ClaudeCodePluginCore
import CodexPluginCore
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct AgentModelShortcutDefaultsTests {
    @Test("New custom Codex tabs hide None without changing Traex", arguments: ["codex", "traex"])
    func customEffortDefaults(pluginID: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-custom-effort-defaults-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: { () async throws in
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let settings = CodexSettings(providers: [
                .init(id: "first", name: "First", baseURL: "https://example.com", model: "deepseek-v4-1-flash-261017", environmentKey: "FIRST_KEY", reasoningEffort: .max),
                .init(id: "second", name: "Second", baseURL: "https://example.org", model: "deepseek-v4-1-flash-261201", environmentKey: "SECOND_KEY", reasoningEffort: .high),
            ], defaultProviderID: "second", modelShortcutDefaults: ["first": .init(efforts: ["none"])])
            #expect(try await coordinator.setPluginSettings(id: pluginID, JSONEncoder().encode(settings)) == nil)
            let defaults = coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: nil)
            let visible = CodexReasoningEffort.allCases.filter { defaults.shows(effort: $0.rawValue, selection: nil) }
            #expect(visible == (pluginID == "codex" ? [.minimal, .low, .medium, .high, .xhigh, .max, .ultra] : CodexReasoningEffort.allCases))
            #expect(coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: "first") == .init(efforts: ["none"]))
            #expect(coordinator.forkAgentModelShortcuts(pluginID: pluginID, providerID: "second") == defaults)
            #expect(coordinator.forkAgentModelShortcuts(pluginID: pluginID, providerID: nil) == .init())
        }
    }

    @Test("Provider settings read native model metadata without starting a conversation", arguments: [("codex", false), ("codex", true), ("traex", false)])
    func catalog(pluginID: String, official: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-shortcut-catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[LoginShellPath.self] = .testValue
            $0[AgentResumeExecutableClient.self].resolve = { _, configured in
                #expect(configured == "traex")
                return "/fixture/traex"
            }
            $0[WorkspaceAgentProcessClient.self].version = { executable in
                #expect(executable == "/fixture/traex")
                return "traecli 0.213.1"
            }
            $0[AgentCLIClient.self].inspect = { agent, _ in
                #expect(agent == .codex)
                return .available(path: "/fixture/codex", version: "codex-cli 0.165.0")
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { executable, arguments, _, _, _, input in
                #expect(executable == "/usr/bin/env")
                #expect(arguments.prefix(5).elementsEqual(["-C", FileManager.default.homeDirectoryForCurrentUser.path, "/fixture/\(pluginID)", "debug", "models"]))
                #expect(arguments.contains(#"model_provider="openai""#) == official)
                #expect(input == nil)
                return ProcessResult(exitCode: 0, stdout: Data(#"{"models":[{"slug":"model","display_name":"Model","visibility":"list","supported_reasoning_levels":[{"effort":"high"}]}]}"#.utf8), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let settings = try JSONEncoder().encode(CodexSettings(commandPath: pluginID, exportTelemetry: false, defaultProviderID: "team"))
            #expect(await coordinator.setPluginSettings(id: pluginID, settings) == nil)
            let registry = PluginRegistry()
            await registry.enable(pluginID, host: MockPluginHost(), env: PluginEnv(
                pluginRoot: root.appendingPathComponent("plugin"), stateDir: root,
                appVersion: "test", settings: settings, marketplaceSource: root
            ))
            coordinator.pluginRegistry = registry
            let options = try await coordinator.agentProviderModels(pluginID: pluginID, providerID: official ? "openai" : nil)
            #expect(options.map(\.id) == ["model"])
            #expect(options.first?.efforts == ["high"])
            await registry.disable(pluginID)
        }
    }

    @Test("Provider defaults persist independently and only initialize new tabs", arguments: ["codex", "claude-code", "traex"])
    func providerDefaults(pluginID: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-shortcuts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: { () async throws in
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let official = pluginID != "claude-code" ? "openai" : "anthropic"
            var configured = [
                "": AgentModelShortcuts(models: ["cli-hidden"]),
                official: AgentModelShortcuts(efforts: ["low"]),
                "team": AgentModelShortcuts(models: ["team-hidden"], efforts: ["medium"]),
            ]
            func encoded() throws -> Data {
                if pluginID != "claude-code" {
                    return try JSONEncoder().encode(CodexSettings(
                        providers: [.init(id: "team", name: "Team", baseURL: "https://example.com", model: "model", environmentKey: "API_KEY")],
                        defaultProviderID: "team", modelShortcutDefaults: configured
                    ))
                }
                return try JSONEncoder().encode(ClaudeCodeSettings(
                    providers: [.init(id: "team", name: "Team", baseURL: "https://example.com", model: "model", authKind: .apiKey, environmentKey: "ANTHROPIC_API_KEY")],
                    defaultProviderID: "team", modelShortcutDefaults: configured
                ))
            }
            #expect(try await coordinator.setPluginSettings(id: pluginID, encoded()) == nil)
            #expect(coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: nil) == configured["team"])
            #expect(coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: official) == configured[official])
            #expect(coordinator.forkAgentModelShortcuts(pluginID: pluginID, providerID: nil) == configured[""])
            #expect(coordinator.forkAgentModelShortcuts(pluginID: pluginID, providerID: official) == configured[official])
            #expect(coordinator.forkAgentModelShortcuts(pluginID: pluginID, providerID: "team") == configured["team"])
            let pane = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let key = AgentModelPreferences.Key(hostID: "local", windowID: pane.windowID)
            let original = coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: nil)
            coordinator.agentModelPreferences.initialize(.init(pane: pane, defaults: original), hostID: "local")
            coordinator.agentModelPreferences.tabs[key]?.models.insert("tab-hidden")
            let forkPane = WorkspacePaneIdentity(serverID: pane.serverID, sessionID: pane.sessionID, windowID: UUID(), paneID: UUID())
            let forkKey = AgentModelPreferences.Key(hostID: "local", windowID: forkPane.windowID)
            let forkDefaults = coordinator.forkAgentModelShortcuts(pluginID: pluginID, providerID: official)
            coordinator.agentModelPreferences.initialize(.init(pane: forkPane, defaults: forkDefaults), hostID: "local")
            #expect(coordinator.agentModelPreferences.tabs[forkKey] == configured[official])
            #expect(coordinator.agentModelPreferences.defaults[forkKey] == configured[official])
            configured["team"] = .init(models: ["new-default"])
            configured[official] = .init(models: ["new-official-default"])
            #expect(try await coordinator.setPluginSettings(id: pluginID, encoded()) == nil)
            #expect(coordinator.agentModelPreferences.tabs[key]?.models == ["team-hidden", "tab-hidden"])
            #expect(coordinator.agentModelPreferences.defaults[key] == original)
            #expect(coordinator.agentModelPreferences.tabs[forkKey] == forkDefaults)
            #expect(coordinator.agentModelPreferences.defaults[forkKey] == forkDefaults)

            let next = WorkspacePaneIdentity(serverID: pane.serverID, sessionID: pane.sessionID, windowID: UUID(), paneID: UUID())
            let nextDefaults = coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: nil)
            coordinator.agentModelPreferences.initialize(.init(pane: next, defaults: nextDefaults), hostID: "local")
            #expect(nextDefaults.models == ["new-default"])
            // An unrelated settings save must preserve the stored display defaults.
            let saved = coordinator.pluginSettingsData(id: pluginID)
            if pluginID != "claude-code" {
                var settings = CodexSettings.decode(from: saved)
                settings.autoRun = false
                #expect(try JSONDecoder().decode(CodexSettings.self, from: JSONEncoder().encode(settings)).modelShortcutDefaults == configured)
            } else {
                var settings = ClaudeCodeSettings.decode(from: saved)
                settings.autoRun = false
                #expect(try JSONDecoder().decode(ClaudeCodeSettings.self, from: JSONEncoder().encode(settings)).modelShortcutDefaults == configured)
            }
            #expect(await coordinator.setPluginSettings(id: pluginID, Data("{}".utf8)) == nil)
            #expect(coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: nil) == .init())
            #expect(coordinator.forkAgentModelShortcuts(pluginID: pluginID, providerID: nil) == .init())
        }
    }

    @Test("Creation snapshots do not overwrite tab edits, cross Hosts or survive closing")
    func snapshots() {
        let store = AgentModelPreferences()
        let pane = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let defaults = AgentModelShortcuts(models: ["hidden"], efforts: ["low"])
        let key = AgentModelPreferences.Key(hostID: "office", windowID: pane.windowID)
        store.initialize(.init(pane: pane, defaults: defaults), hostID: "office")
        store.tabs[key]?.models.insert("edited")
        store.initialize(.init(pane: pane, defaults: .init()), hostID: "office")
        #expect(store.defaults[key] == defaults)
        #expect(store.tabs[key]?.models == ["hidden", "edited"])
        store.initialize(.init(pane: pane, defaults: .init()), hostID: "home")
        let home = AgentModelPreferences.Key(hostID: "home", windowID: pane.windowID)
        #expect(store.tabs[home]?.models.isEmpty == true)
        store.prune(hostID: "office", identities: [pane])
        #expect(store.defaults[key] == defaults)
        store.prune(hostID: "office", identities: [])
        #expect(store.defaults[key] == nil && store.tabs[key] == nil)
        #expect(store.defaults[home] != nil)
    }

    @Test("Old settings show all buttons and old peers ignore the creation snapshot")
    func compatibility() throws {
        #expect(try JSONDecoder().decode(CodexSettings.self, from: Data("{}".utf8)).modelShortcutDefaults.isEmpty)
        #expect(try JSONDecoder().decode(ClaudeCodeSettings.self, from: Data("{}".utf8)).modelShortcutDefaults.isEmpty)
        let old = Data("{\"commandId\":\"\(UUID())\",\"success\":true}".utf8)
        #expect(try JSONDecoder().decode(CommandResponseMessage.self, from: old).agentModelShortcuts == nil)
        let pane = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let initialization = AgentModelShortcutInitialization(pane: pane, defaults: .init(models: ["a"], efforts: ["low"]))
        let response = CommandResponseMessage(commandId: UUID(), success: true, paneId: "%7", agentModelShortcuts: initialization)
        let data = try JSONEncoder().encode(response)
        #expect(try JSONDecoder().decode(CommandResponseMessage.self, from: data).agentModelShortcuts == initialization)
        struct OldResponse: Decodable { let success: Bool
            let paneId: String?
        }
        #expect(try JSONDecoder().decode(OldResponse.self, from: data).paneId == "%7")
    }

    @Test("Absolute Codex path unwraps native chat launcher for model discovery while preserving interactive launch", arguments: [true, false])
    func absoluteCodexPathUnwrapsNativeLauncherForModelDiscovery(explicitProvider: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-abs-models-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[LoginShellPath.self] = .testValue
            $0[AgentCLIClient.self].inspect = { agent, configured in
                #expect(agent == .codex)
                #expect(configured == "/custom/bin/codex")
                return .available(path: "/custom/bin/codex", version: "codex-cli 0.165.0")
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { executable, arguments, _, _, _, input in
                #expect(executable == "/usr/bin/env")
                #expect(arguments.prefix(5).elementsEqual(["-C", FileManager.default.homeDirectoryForCurrentUser.path, "/custom/bin/codex", "debug", "models"]))
                #expect(!arguments.contains("/usr/bin/python3"))
                #expect(arguments.contains(#"model_provider="openai""#))
                #expect(input == nil)
                return ProcessResult(exitCode: 0, stdout: Data(#"{"models":[{"slug":"gpt-5.4","display_name":"GPT-5.4","visibility":"list","supported_reasoning_levels":[{"effort":"high"}]}]}"#.utf8), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let settings = try JSONEncoder().encode(CodexSettings(
                commandPath: "/custom/bin/codex",
                exportTelemetry: false,
                defaultProviderID: "openai"
            ))
            #expect(await coordinator.setPluginSettings(id: "codex", settings) == nil)
            let registry = PluginRegistry()
            await registry.enable("codex", host: MockPluginHost(), env: PluginEnv(
                pluginRoot: root.appendingPathComponent("plugin"), stateDir: root,
                appVersion: "test", settings: settings, marketplaceSource: root
            ))
            coordinator.pluginRegistry = registry

            // Real interactive launch must still go through the native chat launcher.
            let selecting = try #require(registry.core("codex") as? any AgentProviderSelecting)
            let interactive = try #require(try await selecting.commandForLaunch(projectPath: root.path, providerID: explicitProvider ? "openai" : nil))
            #expect(interactive.command == "/usr/bin/python3")
            let unwrapped = CodexNativeChatLaunch.unwrapped(interactive)
            #expect(unwrapped.command == "/custom/bin/codex")
            #expect(unwrapped.args.contains(#"model_provider="openai""#))

            // Model discovery must inspect the unwrapped Codex binary instead of python3.
            let provider = explicitProvider ? "openai" : coordinator.agentProviderPresentation(id: "codex").defaultProviderID
            let options = try await coordinator.agentProviderModels(pluginID: "codex", providerID: provider)
            #expect(options.map(\.id) == ["gpt-5.4"])
            await registry.disable("codex")
        }
    }
}
