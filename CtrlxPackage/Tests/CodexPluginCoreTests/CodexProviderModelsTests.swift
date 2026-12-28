import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CodexPluginCore

struct CodexProviderModelsTests {
    @Test("Custom Provider shortcuts hide None without sharing preferences across similar model IDs")
    func shortcutDefaults() throws {
        let first = CodexProviderProfile(id: "first", name: "First", baseURL: "https://example.com", model: "deepseek-v4-1-flash-261017", environmentKey: "FIRST_KEY", reasoningEffort: .max)
        let second = CodexProviderProfile(id: "second", name: "Second", baseURL: "https://example.org", model: "deepseek-v4-1-flash-261201", environmentKey: "SECOND_KEY", reasoningEffort: .high)
        let firstSaved = AgentModelShortcuts(models: ["hidden-model"], efforts: ["none", "minimal"])
        var settings = CodexSettings(providers: [first, second], defaultProviderID: "second", modelShortcutDefaults: ["first": firstSaved])
        let secondDefaults = settings.modelShortcuts(forProviderID: "second")
        #expect(secondDefaults.efforts == ["none"])
        #expect(CodexReasoningEffort.allCases.filter { secondDefaults.shows(effort: $0.rawValue, selection: nil) } == [.minimal, .low, .medium, .high, .xhigh, .max, .ultra])
        #expect(secondDefaults.models.isEmpty)
        #expect(settings.modelShortcuts(forProviderID: nil) == secondDefaults)
        #expect(settings.modelShortcuts(forProviderID: "first") == firstSaved)
        #expect(settings.modelShortcuts(forProviderID: "openai") == .init())
        #expect(settings.modelShortcuts(forProviderID: "") == .init())
        settings.modelShortcutDefaults["second"] = .init()
        let restored = try JSONDecoder().decode(CodexSettings.self, from: JSONEncoder().encode(settings))
        #expect(restored.modelShortcuts(forProviderID: "second") == .init())

        // 3A / R03: Official OpenAI (`openai` / `openai:c1`) and unconfigured default (`nil`)
        // prefer explicit `openai` (including empty clear) over legacy `""`, while explicit `""`
        // remains isolated for unmanaged Fork and custom API providers do not inherit `""`.
        let legacyEmpty = AgentModelShortcuts(models: ["legacy-codex-model"], efforts: ["low"])
        let explicitOfficial = AgentModelShortcuts(models: ["official-codex-model"])
        let withLegacyEmpty = CodexSettings(providers: [first], modelShortcutDefaults: ["": legacyEmpty])
        #expect(withLegacyEmpty.modelShortcuts(forProviderID: "openai") == legacyEmpty)
        #expect(withLegacyEmpty.modelShortcuts(forProviderID: "openai:c1") == legacyEmpty)
        #expect(withLegacyEmpty.modelShortcuts(forProviderID: nil) == legacyEmpty)
        #expect(withLegacyEmpty.modelShortcuts(forProviderID: "") == legacyEmpty)
        #expect(withLegacyEmpty.modelShortcuts(forProviderID: "first") == .init(efforts: [CodexReasoningEffort.none.rawValue]))
        let explicitOverLegacy = CodexSettings(providers: [first], modelShortcutDefaults: ["": legacyEmpty, "openai": explicitOfficial])
        #expect(explicitOverLegacy.modelShortcuts(forProviderID: nil) == explicitOfficial)
        #expect(explicitOverLegacy.modelShortcuts(forProviderID: "") == legacyEmpty)
        let freshOfficialOnly = CodexSettings(providers: [first], modelShortcutDefaults: ["openai": explicitOfficial])
        #expect(freshOfficialOnly.modelShortcuts(forProviderID: nil) == explicitOfficial)
        #expect(freshOfficialOnly.modelShortcuts(forProviderID: "") == .init())
        let explicitEmptyOverride = CodexSettings(providers: [first], modelShortcutDefaults: ["": legacyEmpty, "openai": .init()])
        #expect(explicitEmptyOverride.modelShortcuts(forProviderID: "openai") == .init())
        #expect(explicitEmptyOverride.modelShortcuts(forProviderID: "openai:c1") == .init())
        #expect(explicitEmptyOverride.modelShortcuts(forProviderID: nil) == .init())
        #expect(explicitEmptyOverride.modelShortcuts(forProviderID: "") == legacyEmpty)
    }

    @Test("Custom Provider defaults keep a current None visible even when following the CLI")
    func liveEffortShortcut() {
        let profile = CodexProviderProfile(id: "team", name: "Team", baseURL: "https://example.com", model: "model", environmentKey: "API_KEY")
        let settings = CodexSettings(providers: [profile])
        let defaults = settings.modelShortcuts(forProviderID: "team")
        let selection = AgentModelSelection(model: "model", effort: "none")
        #expect(defaults.efforts == ["none"])
        #expect(defaults.shows(effort: "none", selection: selection))
    }

    @Test("Legacy single-model profiles and new lists keep the launch default")
    func persistence() throws {
        let legacy = Data(#"{"id":"team","name":"Team","base_url":"https://example.com","model":"model-a","environment_key":"API_KEY"}"#.utf8)
        var profile = try JSONDecoder().decode(CodexProviderProfile.self, from: legacy)
        #expect(profile.modelIDs == ["model-a"])
        profile.models = [" model-b ", "model-a", "", "model-b", "vendor/model@revision"]
        let restored = try JSONDecoder().decode(CodexProviderProfile.self, from: JSONEncoder().encode(profile))
        #expect(restored.model == "model-a")
        #expect(restored.modelIDs == ["model-a", "model-b", "vendor/model@revision"])
        #expect(AgentProviderModels.isValid(defaultModel: restored.model, models: restored.models))
        #expect(!CodexSettings.isValidEnvironmentKey("TRAE_HOME"))
        #expect(!AgentProviderModels.isValid(defaultModel: "", models: ["model-a"]))
        #expect(!AgentProviderModels.isValid(defaultModel: "model-a", models: ["bad model", "bad\nmodel"]))
        #expect(!AgentProviderModels.isValid(defaultModel: "model-a", models: (0..<100).map { "model-\($0)" }))
    }

    @Test("Codex and Traex launch, Fork and resume use all Provider models and separate credentials", arguments: [CodexDistribution.codex, .traex], [false, true])
    func launches(distribution: CodexDistribution, hasLiveSelection: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-provider-models-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = SecretsService.inMemory()
        for plugin in ["codex", "traex"] {
            try await secrets.storeSecret("\(plugin)-key", AgentProviderKeychainAccount.account(pluginID: plugin, providerID: "team"))
        }
        var profile = CodexProviderProfile(id: "team", name: "Team", baseURL: "http://127.0.0.1:9/v1", model: "model-a", models: ["model-a", "vendor/model@revision"], environmentKey: "API_KEY", reasoningEffort: .high)
        try await withDependencies {
            $0[SecretsService.self] = secrets
            $0[AgentForkHistoryClient.self].root = { _, _, layout in
                #expect(layout == (distribution == .codex ? .codex : .traex))
                return "/source/config"
            }
            $0[AgentResumeExecutableClient.self].resolve = { _, configured in configured }
            $0[ProcessRunner.self].runBounded = { _, args, _, _, _ in
                #expect(args == [distribution.command, "debug", "models", "--bundled"])
                return ProcessResult(exitCode: 0, stdout: Data(#"{"models":[{"model_messages":{"instructions_template":"instructions"}}]}"#.utf8), stderr: Data())
            }
        } operation: {
            let core = CodexPluginCore(distribution: distribution)
            func encoded() throws -> Data {
                try JSONEncoder().encode(CodexSettings(commandPath: distribution.command, exportTelemetry: false, providers: [profile], defaultProviderID: profile.id))
            }
            try await core.initialize(.init(pluginRoot: root, stateDir: root, appVersion: "test", settings: encoded(), marketplaceSource: root), host: MockPluginHost())
            #expect(await core.providerOptions().contains { $0.id == "team" })
            #expect(await core.providerOptions().contains { $0.id == "openai" } == (distribution == .codex))
            let launch = try #require(try await core.commandForLaunch(projectPath: "/project", providerID: nil))
            #expect(launch.env["API_KEY"] == "\(distribution.pluginID)-key")
            #expect(launch.args.suffix(4) == ["--model", "model-a", "--dangerously-bypass-hook-trust", "--no-daemon"])
            let catalog = root.appendingPathComponent("model-catalogs/team.json")
            #expect(try CodexModelCatalog.parse(Data(contentsOf: catalog)).map(\.id) == ["model-a", "vendor/model@revision"])
            let id = UUID().uuidString
            let fork = try await core.commandForFork(sessionID: id, projectPath: "/project", targetProviderID: "team")
            #expect(fork.command.env[distribution == .codex ? "CODEX_HOME" : "TRAE_HOME"] == "/source/config")
            #expect(fork.command.args.contains("model-a"))
            let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: .init(
                executable: "/tools/\(distribution.command)", arguments: launch.args, providerID: "team",
                modelSelection: hasLiveSelection ? .init(model: "vendor/model@revision", effort: "low") : nil
            ))
            #expect(!descriptor.arguments.joined().contains("-key"))
            profile.model = "model-c"
            profile.models = ["model-a", "model-c", "vendor/model@revision"]
            profile.reasoningEffort = .max
            _ = try await core.applySettings(encoded())
            let sourceOptions = launch.args.map { $0 == "model-a" ? "source-model" : ($0 == "model_reasoning_effort=\"high\"" ? "model_reasoning_effort=\"low\"" : $0) }
            let inherited = try await core.commandForFork(sessionID: id, projectPath: "/project", inheriting: .init(executable: "/tools/agent", arguments: sourceOptions, providerID: "team"))
            #expect(inherited.command.args.contains("source-model"))
            #expect(!inherited.command.args.contains("model-a"))
            #expect(inherited.command.args.contains("model_reasoning_effort=\"low\""))
            #expect(!inherited.command.args.contains("model_reasoning_effort=\"high\""))
            #expect(inherited.command.env["API_KEY"] == "\(distribution.pluginID)-key")
            let resumed = try await core.commandForResume(descriptor)
            #expect(resumed.command.env["API_KEY"] == "\(distribution.pluginID)-key")
            #expect(resumed.command.args.contains("model-c") == !hasLiveSelection)
            #expect(!resumed.command.args.contains(#"model_reasoning_effort="max""#))
            #expect(resumed.command.args.contains(hasLiveSelection ? #"model="vendor/model@revision""# : "model-c"))
            #expect(resumed.command.args.contains(hasLiveSelection ? #"model_reasoning_effort="low""# : #"model_reasoning_effort="high""#))
            // Older descriptors without a recorded selection still get Provider defaults.
            let legacy = AgentResumeDescriptor(pluginID: distribution.pluginID, sessionID: id, projectPath: "/project", configurationRoot: "/source/config", usesDefaultConfiguration: false, providerID: "team")
            let fallback = try await core.commandForResume(legacy)
            #expect(fallback.command.args.contains("model-c"))
            #expect(fallback.command.args.contains(#"model_reasoning_effort="max""#))
            #expect(try CodexModelCatalog.parse(Data(contentsOf: catalog)).map(\.id) == profile.modelIDs)
            await core.shutdown()
        }
    }
}
