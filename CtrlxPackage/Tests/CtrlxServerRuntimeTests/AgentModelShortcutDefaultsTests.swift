import CtrlxLoopbackTestSupport
import AntigravityPluginCore
import ClaudeCodePluginCore
import CodexPluginCore
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
#if os(macOS)
    import CtrlxVaultCore
    import CtrlxVaultProtocol
#endif
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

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

    @Test("R03: Unconfigured Auto launches honor edited Official shortcuts over legacy empty key while preserving custom default, project binding, Fork and Traex", arguments: ["codex", "claude-code", "antigravity"])
    func unconfiguredAutoLaunchesHonorOfficialShortcutsOverLegacyEmptyKey(pluginID: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r03-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let unboundDir = root.appendingPathComponent("unbound", isDirectory: true)
        let boundDir = root.appendingPathComponent("bound", isDirectory: true)
        try FileManager.default.createDirectory(at: unboundDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        #if os(macOS)
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let managed = try registry.allocateAccount(pluginID: pluginID, alias: "BoundWork")
            try registry.registerAccount(managed)
            try registry.bindProject(pluginID: pluginID, directory: boundDir.path, identifier: managed.id)
        #endif

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            #if os(macOS)
                $0[AccountRegistryClient.self] = .backed(by: registry)
            #endif
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
            let officialID: String = switch pluginID {
            case "claude-code": "anthropic"
            case "antigravity": "google"
            default: "openai"
            }
            let legacyA = AgentModelShortcuts(models: ["legacy-a"])
            let editedB = AgentModelShortcuts(models: ["edited-b"], efforts: ["low"])
            let boundOnly = AgentModelShortcuts(models: ["bound-scoped"])
            let teamShortcuts = AgentModelShortcuts(models: ["team-hidden"])

            func save(defaultProviderID: String? = nil, shortcuts: [String: AgentModelShortcuts]) async throws {
                let data: Data = switch pluginID {
                case "claude-code":
                    try JSONEncoder().encode(ClaudeCodeSettings(
                        providers: [.init(id: "team", name: "Team", baseURL: "https://example.com", model: "m", authKind: .apiKey, environmentKey: "ANTHROPIC_API_KEY")],
                        defaultProviderID: defaultProviderID,
                        modelShortcutDefaults: shortcuts
                    ))
                case "antigravity":
                    try JSONEncoder().encode(AntigravitySettings(
                        providers: [.init(id: "team", name: "Team", baseURL: "https://example.com", model: "m", environmentKey: "GEMINI_API_KEY")],
                        defaultProviderID: defaultProviderID,
                        modelShortcutDefaults: shortcuts
                    ))
                default:
                    try JSONEncoder().encode(CodexSettings(
                        providers: [.init(id: "team", name: "Team", baseURL: "https://example.com", model: "m", environmentKey: "OPENAI_API_KEY")],
                        defaultProviderID: defaultProviderID,
                        modelShortcutDefaults: shortcuts
                    ))
                }
                #expect(await coordinator.setPluginSettings(id: pluginID, data) == nil)
            }

            // 1. Legacy "" = A, user edits Built-in Official = B -> new Auto launch in unbound dir MUST get B (not A),
            //    while unmanaged external Fork (`forkAgentModelShortcuts(providerID: nil)`) preserves "".
            try await save(shortcuts: ["": legacyA, officialID: editedB])
            #expect(coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: nil, workingDirectory: unboundDir.path) == editedB)
            #expect(coordinator.forkAgentModelShortcuts(pluginID: pluginID, providerID: nil) == legacyA)

            // 2. Fresh install (no "" key), user saves Built-in Official = B -> new Auto launch MUST get B.
            try await save(shortcuts: [officialID: editedB])
            #expect(coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: nil, workingDirectory: unboundDir.path) == editedB)

            // 3. Legacy "" = A, user explicitly clears Built-in Official -> new Auto launch gets empty (not stale A).
            try await save(shortcuts: ["": legacyA, officialID: .init()])
            #expect(coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: nil, workingDirectory: unboundDir.path) == .init())

            // 4. Legacy "" = A, Official unset -> new Auto launch gracefully falls back to A.
            try await save(shortcuts: ["": legacyA])
            #expect(coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: nil, workingDirectory: unboundDir.path) == legacyA)

            // 5. Preserved paths: --here project binding wins in boundDir, and explicit custom default wins in unboundDir.
            #if os(macOS)
                try await save(defaultProviderID: "team", shortcuts: ["": legacyA, officialID: editedB, managed.providerID: boundOnly, "team": teamShortcuts])
                #expect(coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: nil, workingDirectory: boundDir.path) == boundOnly)
                #expect(coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: nil, workingDirectory: unboundDir.path) == teamShortcuts)
            #endif
        }
    }

    #if os(macOS)
        @Test("R03: Resumed historical roles ignore later --here bindings and global defaults while honoring launch markers and historical roots", arguments: ["codex", "claude-code", "antigravity"])
        func resumedRoleShortcutsIgnoreProjectBindingAndLaterGlobalDefaults(pluginID: String) async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-r03-res-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let boundDir = root.appendingPathComponent("bound", isDirectory: true)
            let externalRoot = root.appendingPathComponent("external-config", isDirectory: true)
            try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: externalRoot, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let boundAccount = try registry.allocateAccount(pluginID: pluginID, alias: "BoundLater")
            try registry.registerAccount(boundAccount)
            let globalAccount = try registry.allocateAccount(pluginID: pluginID, alias: "GlobalLater")
            try registry.registerAccount(globalAccount)
            let historicalAccount = try registry.allocateAccount(pluginID: pluginID, alias: "HistoricalManaged")
            try registry.registerAccount(historicalAccount)
            try registry.bindProject(pluginID: pluginID, directory: boundDir.path, identifier: boundAccount.id)
            try registry.setDefaultAccount(pluginID: pluginID, identifier: globalAccount.id)

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
                let managedPlugin = try #require(ManagedAccountPlugin(rawValue: pluginID))
                let officialID = managedPlugin.builtInProviderID
                let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(managedPlugin.defaultDirectoryName).path

                let legacyCLI = AgentModelShortcuts(models: ["legacy-cli"])
                let official = AgentModelShortcuts(models: ["official-default"], efforts: ["low"])
                let boundShortcuts = AgentModelShortcuts(models: ["later-bound-only"])
                let globalShortcuts = AgentModelShortcuts(models: ["later-global-only"])
                let historicalShortcuts = AgentModelShortcuts(models: ["historical-managed"])
                let teamShortcuts = AgentModelShortcuts(models: ["later-team-only"])

                func save(shortcuts: [String: AgentModelShortcuts]) async throws {
                    let data: Data = switch pluginID {
                    case "claude-code":
                        try JSONEncoder().encode(ClaudeCodeSettings(
                            providers: [.init(id: "team", name: "Team", baseURL: "https://example.com", model: "m", authKind: .apiKey, environmentKey: "ANTHROPIC_API_KEY")],
                            defaultProviderID: "team",
                            modelShortcutDefaults: shortcuts
                        ))
                    case "antigravity":
                        try JSONEncoder().encode(AntigravitySettings(
                            providers: [.init(id: "team", name: "Team", baseURL: "https://example.com", model: "m", environmentKey: "GEMINI_API_KEY")],
                            defaultProviderID: "team",
                            modelShortcutDefaults: shortcuts
                        ))
                    default:
                        try JSONEncoder().encode(CodexSettings(
                            providers: [.init(id: "team", name: "Team", baseURL: "https://example.com", model: "m", environmentKey: "OPENAI_API_KEY")],
                            defaultProviderID: "team",
                            modelShortcutDefaults: shortcuts
                        ))
                    }
                    #expect(await coordinator.setPluginSettings(id: pluginID, data) == nil)
                }

                try await save(shortcuts: [
                    "": legacyCLI,
                    officialID: official,
                    boundAccount.providerID: boundShortcuts,
                    globalAccount.providerID: globalShortcuts,
                    historicalAccount.providerID: historicalShortcuts,
                    "team": teamShortcuts,
                ])

                // 1. Historical default-root role with providerID == nil (note Codex records usesDefaultConfiguration == false)
                //    must NOT adopt later --here binding, AccountRegistry global default, or custom defaultProviderID.
                let defaultRootDescriptor = AgentResumeDescriptor(
                    pluginID: pluginID,
                    sessionID: UUID().uuidString,
                    projectPath: boundDir.path,
                    configurationRoot: defaultRoot,
                    usesDefaultConfiguration: pluginID != "codex",
                    providerID: nil
                )
                #expect(coordinator.resumedAgentModelShortcuts(descriptor: defaultRootDescriptor) == official)

                // 2. Historical external non-default root with providerID == nil reads CLI ("") shortcuts only.
                let externalDescriptor = AgentResumeDescriptor(
                    pluginID: pluginID,
                    sessionID: UUID().uuidString,
                    projectPath: boundDir.path,
                    configurationRoot: externalRoot.path,
                    usesDefaultConfiguration: false,
                    providerID: nil
                )
                #expect(coordinator.resumedAgentModelShortcuts(descriptor: externalDescriptor) == legacyCLI)

                // 3. Historical managed-account root with providerID == nil resolves to that historical managed account,
                //    even when the project is later bound to a different managed account.
                let managedRootDescriptor = AgentResumeDescriptor(
                    pluginID: pluginID,
                    sessionID: UUID().uuidString,
                    projectPath: boundDir.path,
                    configurationRoot: historicalAccount.path,
                    usesDefaultConfiguration: false,
                    providerID: nil
                )
                #expect(coordinator.resumedAgentModelShortcuts(descriptor: managedRootDescriptor) == historicalShortcuts)

                // 4. Actual launch marker emitted by commandForResume takes precedence.
                let markedPrep = RoomLaunchPreparation(
                    workingDirectory: boundDir.path,
                    fork: AgentForkLaunch(
                        command: LaunchCommand(
                            command: "/bin/true",
                            args: [],
                            env: [AgentProviderEnvironment.markerKey: historicalAccount.providerID]
                        )
                    )
                )
                #expect(coordinator.resumedAgentModelShortcuts(descriptor: externalDescriptor, prepared: markedPrep) == historicalShortcuts)

                // 5. Explicit descriptor.providerID is honored directly.
                let explicitDescriptor = AgentResumeDescriptor(
                    pluginID: pluginID,
                    sessionID: UUID().uuidString,
                    projectPath: boundDir.path,
                    configurationRoot: defaultRoot,
                    usesDefaultConfiguration: false,
                    providerID: "team"
                )
                #expect(coordinator.resumedAgentModelShortcuts(descriptor: explicitDescriptor) == teamShortcuts)

                // 6. Legacy fallback when Official shortcuts are unset: default-root resume still falls back to "".
                try await save(shortcuts: [
                    "": legacyCLI,
                    boundAccount.providerID: boundShortcuts,
                    globalAccount.providerID: globalShortcuts,
                    "team": teamShortcuts,
                ])
                #expect(coordinator.resumedAgentModelShortcuts(descriptor: defaultRootDescriptor) == legacyCLI)

                // 7. Preserved path: fresh launches in boundDir still honor --here project binding.
                #expect(coordinator.newAgentModelShortcuts(pluginID: pluginID, providerID: nil, workingDirectory: boundDir.path) == boundShortcuts)
            }
        }

        @Test("R03: Resumed Traex role with omitted provider preserves CLI shortcuts instead of later global default")
        func resumedTraexRoleIgnoresLaterGlobalDefault() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-r03-trx-\(UUID().uuidString.prefix(6))", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
                let cliShortcuts = AgentModelShortcuts(models: ["traex-cli"])
                let teamShortcuts = AgentModelShortcuts(models: ["traex-team"])
                let data = try JSONEncoder().encode(CodexSettings(
                    providers: [.init(id: "team", name: "Team", baseURL: "https://example.com", model: "m", environmentKey: "API_KEY")],
                    defaultProviderID: "team",
                    modelShortcutDefaults: ["": cliShortcuts, "team": teamShortcuts]
                ))
                #expect(await coordinator.setPluginSettings(id: "traex", data) == nil)
                let descriptor = AgentResumeDescriptor(
                    pluginID: "traex",
                    sessionID: UUID().uuidString,
                    projectPath: root.path,
                    configurationRoot: root.path,
                    usesDefaultConfiguration: false,
                    providerID: nil
                )
                #expect(coordinator.resumedAgentModelShortcuts(descriptor: descriptor) == cliShortcuts)
                #expect(coordinator.newAgentModelShortcuts(pluginID: "traex", providerID: nil, workingDirectory: root.path) == teamShortcuts)
            }
        }

        @Test("R03: createRoleResume initializes pane shortcuts from historical account instead of current --here binding")
        func createRoleResumeInitializesHistoricalShortcutsInsteadOfProjectBinding() async throws {
            let binary = "/opt/homebrew/bin/tmux"
            try #require(FileManager.default.isExecutableFile(atPath: binary))
            let root = URL(fileURLWithPath: "/tmp/cx-r03-e2e-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let boundDir = root.appendingPathComponent("project", isDirectory: true)
            let externalRoot = root.appendingPathComponent("external-codex", isDirectory: true)
            try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: externalRoot, withIntermediateDirectories: true)
            let socket = root.appendingPathComponent("tmux.sock").path
            let runner = ProcessRunner.liveValue

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let boundAccount = try registry.allocateAccount(pluginID: "codex", alias: "LaterBound")
            try registry.registerAccount(boundAccount)
            let historicalAccount = try registry.allocateAccount(pluginID: "codex", alias: "HistoricalAccount")
            try registry.registerAccount(historicalAccount)
            try registry.bindProject(pluginID: "codex", directory: boundDir.path, identifier: boundAccount.id)

            let envDump = root.appendingPathComponent("launched-env.txt")
            let fixtureCodex = root.appendingPathComponent("fixture-codex")
            try """
            #!/bin/sh
            printf '%s|%s\\n' "${CODEX_HOME:-}" "${CTRLX_AGENT_PROVIDER_ID:-}" >> \(envDump.path.posixSingleQuoted)
            exec /bin/cat
            """.write(to: fixtureCodex, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixtureCodex.path)

            let defaultCodexRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
            let legacyCLI = AgentModelShortcuts(models: ["legacy-cli"])
            let officialShortcuts = AgentModelShortcuts(models: ["official-resumed"])
            let boundShortcuts = AgentModelShortcuts(models: ["later-bound"])
            let historicalShortcuts = AgentModelShortcuts(models: ["historical-managed"])
            let teamShortcuts = AgentModelShortcuts(models: ["later-team"])

            let settingsData = try JSONEncoder().encode(CodexSettings(
                commandPath: fixtureCodex.path,
                exportTelemetry: false,
                providers: [.init(id: "team", name: "Team", baseURL: "https://example.com", model: "m", environmentKey: "OPENAI_API_KEY")],
                defaultProviderID: "team",
                modelShortcutDefaults: [
                    "": legacyCLI,
                    "openai": officialShortcuts,
                    boundAccount.providerID: boundShortcuts,
                    historicalAccount.providerID: historicalShortcuts,
                    "team": teamShortcuts,
                ]
            ))

            let cleanup: () async -> Void = {
                _ = try? await runner.run(binary, ["-S", socket, "kill-server"], nil, nil)
                try? FileManager.default.removeItem(at: root)
            }

            do {
                try await withDependencies {
                    $0[ProcessRunner.self] = runner
                    $0[PreferencesService.self] = .inMemory()
                    $0[SecretsService.self] = .inMemory()
                    $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                    $0[AccountRegistryClient.self] = .backed(by: registry)
                    $0[AgentForkHistoryClient.self].root = { _, roots, _ in
                        guard let first = roots.first else { throw AgentForkError("Missing root") }
                        return first
                    }
                    $0[AgentResumeExecutableClient.self].resolve = { _, _ in fixtureCodex.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                } operation: {
                    let hostID = UUID()
                    let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
                    let appSettings = AppSettings()
                    appSettings.tmuxPath = binary
                    appSettings.tmuxSocket = socket
                    let coordinator = AppCoordinator(settings: appSettings)
                    coordinator.ctrlxPaths = paths
                    coordinator.tmuxService.zdotDirOverride = root.path
                    // Isolate the test tmux server from any ambient agent marker inherited by the test runner.
                    let initServer = try await coordinator.tmuxService.runTmuxCommand([
                        "start-server", ";",
                        "set-option", "-s", "exit-empty", "off", ";",
                        "set-environment", "-g", "-u", AgentProviderEnvironment.markerKey,
                    ])
                    try #require(initServer.isSuccess)
                    coordinator.orbieSessionPlacement = OrbieSessionPlacement(hostID: hostID, tmux: coordinator.tmuxService)
                    #expect(await coordinator.setPluginSettings(id: "codex", settingsData) == nil)
                    let pluginRegistry = PluginRegistry()
                    await pluginRegistry.enable("codex", host: MockPluginHost(), env: PluginEnv(
                        pluginRoot: root.appendingPathComponent("plugin"),
                        stateDir: paths.pluginStateDir("codex"),
                        appVersion: "test",
                        settings: settingsData,
                        marketplaceSource: root
                    ))
                    coordinator.pluginRegistry = pluginRegistry

                    // 1. Resume older default-root role (providerID == nil) in a later --here bound project.
                    let defaultIdentity = try await coordinator.createRoleResume(
                        UUID(),
                        descriptor: AgentResumeDescriptor(
                            pluginID: "codex",
                            sessionID: UUID().uuidString,
                            projectPath: boundDir.path,
                            configurationRoot: defaultCodexRoot,
                            usesDefaultConfiguration: false,
                            executable: fixtureCodex.path,
                            providerID: nil
                        ),
                        hostID: hostID,
                        title: "Resumed Default"
                    )
                    let defaultKey = AgentModelPreferences.Key(hostID: "local", windowID: defaultIdentity.windowID)
                    #expect(coordinator.agentModelPreferences.defaults[defaultKey] == officialShortcuts)
                    #expect(coordinator.agentModelPreferences.tabs[defaultKey] == officialShortcuts)

                    // 2. Resume legacy managed-root role (providerID == nil) in a project bound to a different account.
                    let managedIdentity = try await coordinator.createRoleResume(
                        UUID(),
                        descriptor: AgentResumeDescriptor(
                            pluginID: "codex",
                            sessionID: UUID().uuidString,
                            projectPath: boundDir.path,
                            configurationRoot: historicalAccount.path,
                            usesDefaultConfiguration: false,
                            executable: fixtureCodex.path,
                            providerID: nil
                        ),
                        hostID: hostID,
                        title: "Resumed Managed"
                    )
                    let managedKey = AgentModelPreferences.Key(hostID: "local", windowID: managedIdentity.windowID)
                    #expect(coordinator.agentModelPreferences.defaults[managedKey] == historicalShortcuts)
                    #expect(coordinator.agentModelPreferences.tabs[managedKey] == historicalShortcuts)

                    // 3. Resume external non-default root role (providerID == nil).
                    let externalIdentity = try await coordinator.createRoleResume(
                        UUID(),
                        descriptor: AgentResumeDescriptor(
                            pluginID: "codex",
                            sessionID: UUID().uuidString,
                            projectPath: boundDir.path,
                            configurationRoot: externalRoot.path,
                            usesDefaultConfiguration: false,
                            executable: fixtureCodex.path,
                            providerID: nil
                        ),
                        hostID: hostID,
                        title: "Resumed External"
                    )
                    let externalKey = AgentModelPreferences.Key(hostID: "local", windowID: externalIdentity.windowID)
                    #expect(coordinator.agentModelPreferences.defaults[externalKey] == legacyCLI)
                    #expect(coordinator.agentModelPreferences.tabs[externalKey] == legacyCLI)

                    // Verify actual resumed commands kept their historical CODEX_HOME without injecting the later --here provider marker.
                    for _ in 0..<100 {
                        let content = (try? String(contentsOf: envDump, encoding: .utf8)) ?? ""
                        if content.split(separator: "\n").count >= 3 {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    let lines = try String(contentsOf: envDump, encoding: .utf8)
                        .split(separator: "\n")
                        .map(String.init)
                    #expect(lines.count == 3)
                    let expectedPairs = Set([
                        "\(defaultCodexRoot)|",
                        "\(historicalAccount.path)|",
                        "\(externalRoot.path)|",
                    ])
                    #expect(Set(lines) == expectedPairs)

                    await pluginRegistry.disable("codex")
                }
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }
    #endif
}
