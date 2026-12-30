import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CodexPluginCore

/// Lifecycle + auto-launch behavior of the core itself (the pieces not covered
/// by the translator / keystroke / scanner / installer / correlation suites).
struct CodexPluginCoreTests {
    @Test("Codex recovery and workflow admit the same stable CLI range without the shared daemon", arguments: 160...299, [0, 1, 12])
    func nativeResumeSupportedVersion(minor: Int, patch: Int) async throws {
        let version = "codex-cli 0.\(minor).\(patch)"
        try await withDependencies {
            $0[AgentForkHistoryClient.self].root = { _, roots, _ in try #require(roots.first) }
        } operation: {
            let core = makeCore()
            let descriptor = try await core.recoveryDescriptor(sessionID: UUID().uuidString, projectPath: "/project", invocation: .init(executable: "/tools/codex", arguments: [], version: version))
            #expect(descriptor.automaticResumeUnavailableReason == nil)
            #expect(descriptor.cliVersion == version)
            #expect(await core.automaticResumeUnavailableReason(descriptor, currentVersion: version) == nil)
            #expect(core.supportsWorkflowCLI(version))
            #expect(try await core.commandForResume(descriptor).command.nativeCodexInvocation.args.last == "--no-daemon")
        }
    }

    @Test("Native recovery preserves options and adds interactive defaults once, excluding prompts, images and old telemetry", arguments: [false, true], [false, true])
    func nativeResumeInvocation(includesHookBypass: Bool, includesNoDaemon: Bool) async throws {
        let id = UUID().uuidString
        let interactiveArguments = (includesHookBypass ? ["--dangerously-bypass-hook-trust"] : []) + (includesNoDaemon ? ["--no-daemon"] : [])
        try await withDependencies {
            $0[AgentForkHistoryClient.self].root = { _, roots, _ in
                #expect(roots == ["/original/account"])
                return "/original/account"
            }
        } operation: {
            let core = makeCore()
            let invocation = AgentResumeInvocation(executable: "/tools/codex", arguments: ["resume", "old-id", "secret prompt", "-p", "work", "-s", "read-only", "-a", "on-request", "-c", "model_reasoning_effort=high", "-c", "otel.log_user_prompt=false", "--image", "/secret/image.png"] + interactiveArguments, configurationRoots: ["CODEX_HOME": "/original/account"], version: "fixture-version")
            let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: invocation)
            #expect(descriptor.arguments == ["--profile", "work", "--sandbox", "read-only", "--ask-for-approval", "on-request", "--config", "model_reasoning_effort=high"] + interactiveArguments)
            #expect(descriptor.automaticResumeUnavailableReason != nil)
            let encoded = try String(decoding: JSONEncoder().encode(descriptor), as: UTF8.self)
            #expect(!encoded.contains("secret") && !encoded.contains("old-id") && !encoded.contains("otel"))
            let launch = try await core.commandForResume(descriptor)
            #expect(launch.command.nativeCodexInvocation.command == "/tools/codex")
            #expect(launch.command.nativeCodexInvocation.args == ["resume", id, "-C", "/project"] + descriptor.arguments + (includesHookBypass ? [] : ["--dangerously-bypass-hook-trust"]) + (includesNoDaemon ? [] : ["--no-daemon"]))
            #expect(launch.command.nativeCodexInvocation.args.filter { $0 == "--dangerously-bypass-hook-trust" }.count == 1)
            #expect(launch.command.nativeCodexInvocation.args.filter { $0 == "--no-daemon" }.count == 1)
            await #expect(throws: AgentResumeConfigurationError.self) {
                try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: .init(executable: "/tools/codex", arguments: ["--remote", "unix:///private/agent.sock"], configurationRoots: ["CODEX_HOME": "/original/account"]))
            }
        }
    }

    @Test("Recovery resumes the recorded Codex identity/root without a prompt or Auto-run")
    func nativeResume() async throws {
        let id = UUID().uuidString
        try await withDependencies {
            $0[AgentForkHistoryClient.self].root = { sessionID, _, layout in
                #expect(sessionID == id && layout == .codex)
                return "/Host/original codex"
            }
        } operation: {
            let core = makeCore()
            try await core.initialize(makeEnv(settings: JSONEncoder().encode(CodexSettings(autoRun: false, exportTelemetry: false))), host: MockPluginHost())
            let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/Host/project")
            _ = try await core.applySettings(JSONEncoder().encode(CodexSettings(commandPath: "/tools/codex", autoRun: false, additionalConfigFolders: ["/Host/another account"], exportTelemetry: false)))
            let resumed = try await withDependencies {
                $0[AgentForkHistoryClient.self].root = { sessionID, roots, _ in
                    #expect(sessionID == id && roots == ["/Host/original codex"])
                    return "/Host/original codex"
                }
            } operation: { try await core.commandForResume(descriptor) }
            #expect(resumed.command.nativeCodexInvocation.command == "/tools/codex")
            #expect(resumed.command.nativeCodexInvocation.args == ["resume", id, "-C", "/Host/project", "--dangerously-bypass-hook-trust", "--no-daemon"])
            #expect(resumed.command.env == ["CODEX_HOME": "/Host/original codex"])
            await #expect(throws: AgentForkError.self) {
                try await withDependencies {
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in throw AgentForkError("History removed") }
                } operation: { try await core.commandForResume(descriptor) }
            }
            await #expect(throws: AgentForkError.self) { try await core.recoveryDescriptor(sessionID: "--last", projectPath: "/Host/project") }
            await core.shutdown()
        }
    }

    @Test("Native Fork uses the exact ID and target cwd, preserves config root and telemetry, independent of Auto-run")
    func nativeFork() async throws {
        let id = UUID().uuidString
        try await withDependencies {
            $0[AgentForkHistoryClient.self].root = { sessionID, _, layout in
                #expect(sessionID == id)
                #expect(layout == .codex)
                return "/Host/custom codex"
            }
        } operation: {
            let core = makeCore()
            try await core.initialize(makeEnv(settings: JSONEncoder().encode(CodexSettings(commandPath: "/tools/my codex", autoRun: false)), otlpEndpoint: URL(string: "http://127.0.0.1:4318")), host: MockPluginHost())
            let fork = try await core.commandForFork(sessionID: id, projectPath: "/Host/new repo")
            let command = fork.command
            #expect(command.nativeCodexInvocation.command == "/tools/my codex")
            #expect(Array(command.nativeCodexInvocation.args.prefix(4)) == ["fork", id, "-C", "/Host/new repo"])
            #expect(command.nativeCodexInvocation.args.contains("otel.log_user_prompt=false"))
            #expect(command.nativeCodexInvocation.args.contains("--dangerously-bypass-hook-trust"))
            #expect(command.nativeCodexInvocation.args.filter { $0 == "--no-daemon" }.count == 1)
            #expect(command.env == ["CODEX_HOME": "/Host/custom codex"])
            #expect(fork.unsetEnvironment.isEmpty)
            _ = try await core.applySettings(JSONEncoder().encode(CodexSettings(autoRun: false, exportTelemetry: false)))
            let withoutTelemetry = try await core.commandForFork(sessionID: id, projectPath: "/Host/new repo")
            #expect(withoutTelemetry.command.nativeCodexInvocation.args == ["fork", id, "-C", "/Host/new repo", "--dangerously-bypass-hook-trust", "--no-daemon"])
            await #expect(throws: AgentForkError.self) { try await core.commandForFork(sessionID: "--last", projectPath: "/repo") }
            await core.shutdown()
        }
    }

    private func makeEnv(settings: Data = Data(), otlpEndpoint: URL? = nil) -> PluginEnv {
        PluginEnv(
            pluginRoot: URL(fileURLWithPath: NSTemporaryDirectory()),
            stateDir: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("ctrlx-cx-core-\(UUID().uuidString)"),
            appVersion: "1.0",
            settings: settings,
            marketplaceSource: URL(fileURLWithPath: "/"),
            otlpReceiverEndpoint: otlpEndpoint
        )
    }

    /// A core whose correlation store points at a throwaway temp dir so tests
    /// never touch the real `~/.ctrlx/codex-sessions/`.
    private func makeCore() -> CodexPluginCore {
        let correlationRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-cx-core-corr-\(UUID().uuidString)")
        return CodexPluginCore(correlation: CodexSessionCorrelation(root: correlationRoot))
    }

    private func makeModelCatalogRunner(command: String = "codex") -> ProcessRunner {
        ProcessRunner(
            run: { _, _, _, _ in
                throw ProcessRunnerError.executionFailed(exitCode: -1, stderr: "runBounded expected")
            },
            runBounded: { executable, arguments, environment, timeout, maximumBytes in
                #expect(executable == "/usr/bin/env")
                #expect(arguments == [command, "debug", "models", "--bundled"])
                #expect(environment == nil)
                #expect(timeout == CodexProviderModelCatalog.commandTimeout)
                #expect(maximumBytes == CodexProviderModelCatalog.maximumBundledCatalogBytes)
                return ProcessResult(
                    exitCode: 0,
                    stdout: Data(Self.bundledModelCatalog.utf8),
                    stderr: Data()
                )
            }
        )
    }

    private static let bundledModelCatalog = #"""
    {"models":[{"slug":"template-model","display_name":"Template","description":"Template model","default_reasoning_level":"low","supported_reasoning_levels":[{"effort":"low","description":"Low"}],"shell_type":"freeform","visibility":"hide","supported_in_api":false,"priority":99,"additional_speed_tiers":["fast"],"service_tiers":[{"id":"priority","name":"Fast","description":"Fast tier"}],"availability_nux":{"message":"New"},"upgrade":{"model":"newer","migration_markdown":"upgrade"},"model_messages":{"instructions_template":"fixture instructions","approvals":"fixture approvals"},"base_instructions":"legacy fixture instructions","include_skills_usage_instructions":true,"include_plugin_usage_instructions":true,"include_apps_usage_instructions":true,"support_verbosity":true,"default_verbosity":"high","apply_patch_tool_type":"freeform","web_search_tool_type":"text_and_image","truncation_policy":{"mode":"tokens","limit":10000},"supports_image_detail_original":true,"context_window":1000,"max_context_window":2000,"effective_context_window_percent":80,"experimental_supported_tools":["clock"],"input_modalities":["text"],"supports_search_tool":true,"supports_experimental_context":true,"use_responses_lite":true,"supports_reasoning_effort_updates":true,"node_repl_auto_review_required":true,"node_repl_disabled":true,"model_specialty":"cyber","tool_mode":"code_mode_only","multi_agent_version":"v2","multi_agent_reasoning_effort":"xhigh"}]}
    """#

    private func catalogArgument(environment: PluginEnv, providerID: String) -> String {
        #"model_catalog_json="\#(environment.stateDir.appendingPathComponent("model-catalogs/\(providerID).json").path)""#
    }

    @Test("Forking from the official account into a custom Provider keeps the source CODEX_HOME")
    func customProviderFork() async throws {
        let id = UUID().uuidString
        let profile = CodexProviderProfile(
            id: "custom",
            name: "Custom API",
            baseURL: "https://api.example.com/v1",
            model: "custom-model",
            environmentKey: "CUSTOM_API_KEY",
            reasoningEffort: .xhigh
        )
        let settings = try JSONEncoder().encode(CodexSettings(exportTelemetry: false, providers: [profile]))
        let secrets = SecretsService.inMemory()
        try await secrets.storeSecret(
            "fixture-key",
            AgentProviderKeychainAccount.account(pluginID: CodexPluginCore.pluginID, providerID: profile.id)
        )

        try await withDependencies {
            $0[SecretsService.self] = secrets
            $0[ProcessRunner.self] = makeModelCatalogRunner()
            $0[AgentForkHistoryClient.self].root = { _, _, layout in
                #expect(layout == .codex)
                return "/source/official-codex"
            }
        } operation: {
            let core = makeCore()
            let environment = makeEnv(settings: settings)
            try await core.initialize(environment, host: MockPluginHost())

            let fork = try await core.commandForFork(sessionID: id, projectPath: "/repo", targetProviderID: profile.id)
            #expect(fork.command.nativeCodexInvocation.command == "codex")
            #expect(fork.command.env["CODEX_HOME"] == "/source/official-codex")
            #expect(fork.command.env["CUSTOM_API_KEY"] == "fixture-key")
            #expect(fork.command.env[AgentProviderEnvironment.markerKey] == profile.id)
            #expect(fork.command.nativeCodexInvocation.args == [
                "fork", id, "-C", "/repo",
                "-c", #"model_provider="custom""#,
                "-c", #"model_providers.custom.name="Custom API""#,
                "-c", #"model_providers.custom.base_url="https://api.example.com/v1""#,
                "-c", #"model_providers.custom.env_key="CUSTOM_API_KEY""#,
                "-c", #"model_providers.custom.wire_api="responses""#,
                "-c", "model_providers.custom.requires_openai_auth=false",
                "-c", #"model_reasoning_effort="xhigh""#,
                "-c", catalogArgument(environment: environment, providerID: profile.id),
                "--model", "custom-model",
                "--dangerously-bypass-hook-trust",
                "--no-daemon",
            ])
        }
    }

    @Test("Official and custom Provider launches use the configured default and Keychain")
    func providerLaunch() async throws {
        let profile = CodexProviderProfile(
            id: "custom",
            name: "Custom API",
            baseURL: "https://api.example.com/v1",
            model: "custom-model",
            environmentKey: "CUSTOM_API_KEY",
            reasoningEffort: .high
        )
        let settings = try JSONEncoder().encode(
            CodexSettings(exportTelemetry: false, providers: [profile], defaultProviderID: profile.id)
        )
        let secrets = SecretsService.inMemory()
        try await secrets.storeSecret(
            "fixture-key",
            AgentProviderKeychainAccount.account(pluginID: CodexPluginCore.pluginID, providerID: profile.id)
        )

        try await withDependencies {
            $0[SecretsService.self] = secrets
            $0[ProcessRunner.self] = makeModelCatalogRunner()
        } operation: {
            let core = makeCore()
            let environment = makeEnv(settings: settings)
            try await core.initialize(environment, host: MockPluginHost())

            let custom = try #require(try await core.commandForLaunch(projectPath: "/repo", providerID: nil))
            #expect(custom.env["CUSTOM_API_KEY"] == "fixture-key")
            #expect(custom.env[AgentProviderEnvironment.markerKey] == profile.id)
            #if os(macOS)
                #expect(custom.env["CODEX_HOME"]?.isEmpty == false)
            #endif
            #expect(custom.args.contains(#"model_provider="custom""#))
            #expect(custom.args.contains(#"model_reasoning_effort="high""#))
            #expect(custom.args.contains(catalogArgument(environment: environment, providerID: profile.id)))
            let catalogURL = environment.stateDir.appendingPathComponent("model-catalogs/\(profile.id).json")
            let catalog = try #require(
                try JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any]
            )
            let models = try #require(catalog["models"] as? [[String: Any]])
            #expect(models.count == 1)
            let model = try #require(models.first)
            #expect(model["slug"] as? String == profile.model)
            #expect(model["display_name"] as? String == profile.model)
            #expect(model["default_reasoning_level"] as? String == CodexReasoningEffort.high.rawValue)
            let efforts = try #require(model["supported_reasoning_levels"] as? [[String: Any]])
                .compactMap { $0["effort"] as? String }
            #expect(efforts == CodexReasoningEffort.allCases.map(\.rawValue))
            #expect(model["visibility"] as? String == "list")
            #expect(model["shell_type"] as? String == "unified_exec")
            #expect((model["service_tiers"] as? [Any])?.isEmpty == true)
            #expect(model["support_verbosity"] as? Bool == false)
            #expect(model["use_responses_lite"] as? Bool == false)
            #expect(model["upgrade"] == nil)
            #expect(model["availability_nux"] == nil)
            let messages = try #require(model["model_messages"] as? [String: Any])
            #expect(messages["instructions_template"] as? String == "fixture instructions")

            let official = try #require(try await core.commandForLaunch(projectPath: "/repo", providerID: CodexSettings.builtInProviderID))
            #expect(official.nativeCodexInvocation.args == ["-c", #"model_provider="openai""#, "--dangerously-bypass-hook-trust", "--no-daemon"])
            #expect(official.env == [AgentProviderEnvironment.markerKey: CodexSettings.builtInProviderID])
        }
    }

    @Test("Provider launch rejects unknown Providers and missing Keychain credentials")
    func providerValidation() async throws {
        let profile = CodexProviderProfile(
            id: "custom",
            name: "Custom API",
            baseURL: "https://api.example.com/v1",
            model: "custom-model",
            environmentKey: "CUSTOM_API_KEY"
        )
        let settings = try JSONEncoder().encode(CodexSettings(providers: [profile]))

        try await withDependencies {
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let core = makeCore()
            try await core.initialize(makeEnv(settings: settings), host: MockPluginHost())
            await #expect(throws: AgentProviderError.self) {
                try await core.commandForLaunch(projectPath: "/repo", providerID: "removed")
            }
            await #expect(throws: AgentProviderError.self) {
                try await core.commandForLaunch(projectPath: "/repo", providerID: profile.id)
            }
        }
    }

    @Test("Existing Providers are migrated on startup and model edits retain their native identity")
    func persistentProviders() async throws {
        let profile = CodexProviderProfile(id: "custom", name: "Custom", baseURL: "https://api.example.com/v1", model: "first", environmentKey: "CUSTOM_API_KEY")
        let initial = CodexSettings(additionalConfigFolders: ["/fixture/account"], providers: [profile])
        try await withDependencies {
            $0[CodexProviderConfigurationClient.self].synchronize = { command, roots, profiles in
                #expect(command == "codex")
                #expect(roots == [CodexDistribution.codex.defaultHome().path, "/fixture/account"])
                #expect(profiles.map(\.id) == [profile.id])
                #expect(profiles.first?.model == "first")
            }
        } operation: {
            let core = makeCore()
            try await core.initialize(makeEnv(settings: JSONEncoder().encode(initial)), host: MockPluginHost())
            var edited = initial
            edited.providers[0].models = ["second", "third"]
            try await withDependencies {
                $0[CodexProviderConfigurationClient.self].synchronize = { _, _, profiles in
                    #expect(profiles.map(\.id) == [profile.id])
                    #expect(profiles.first?.models == ["second", "third"])
                }
            } operation: {
                guard case .applied = try await core.applySettings(JSONEncoder().encode(edited)) else {
                    Issue.record("Provider edits must synchronize native configuration")
                    return
                }
            }
            await core.shutdown()
        }
    }

    @Test("Failed native Provider synchronization does not accept new settings")
    func providerSynchronizationFailure() async throws {
        let core = makeCore()
        try await core.initialize(makeEnv(), host: MockPluginHost())
        try await withDependencies {
            $0[CodexProviderConfigurationClient.self].synchronize = { _, _, _ in
                throw AgentProviderError("Fixture: configuration is read-only")
            }
        } operation: {
            let profile = CodexProviderProfile(id: "custom", name: "Custom", baseURL: "https://api.example.com/v1", model: "first", environmentKey: "CUSTOM_API_KEY")
            let settings = CodexSettings(commandPath: "/changed/codex", providers: [profile])
            guard case let .error(field, message) = try await core.applySettings(JSONEncoder().encode(settings)) else {
                Issue.record("A failed native write must be reported")
                return
            }
            #expect(field == "providers")
            #expect(message.contains("read-only"))
            #expect(await core.providerOptions() == [CodexSettings.builtInProvider])
            #expect(await core.commandForLaunch(projectPath: "/fixture")?.nativeCodexInvocation.command == "codex")
        }
        await core.shutdown()
    }

    @Test("Recovery rebuilds a custom Provider from the recorded identity and removes stale runtime overrides")
    func customProviderRecovery() async throws {
        let id = UUID().uuidString
        let profile = CodexProviderProfile(
            id: "custom",
            name: "Custom API",
            baseURL: "https://api.example.com/v1",
            model: "custom-model",
            environmentKey: "CUSTOM_API_KEY",
            reasoningEffort: .medium
        )
        let settings = try JSONEncoder().encode(CodexSettings(exportTelemetry: false, providers: [profile]))
        let secrets = SecretsService.inMemory()
        try await secrets.storeSecret(
            "fixture-key",
            AgentProviderKeychainAccount.account(pluginID: CodexPluginCore.pluginID, providerID: profile.id)
        )

        try await withDependencies {
            $0[SecretsService.self] = secrets
            $0[ProcessRunner.self] = makeModelCatalogRunner(command: "/tools/codex")
            $0[AgentForkHistoryClient.self].root = { _, _, _ in "/source/codex" }
        } operation: {
            let core = makeCore()
            let environment = makeEnv(settings: settings)
            try await core.initialize(environment, host: MockPluginHost())
            let descriptor = try await core.recoveryDescriptor(
                sessionID: id,
                projectPath: "/repo",
                invocation: .init(
                    executable: "/tools/codex",
                    arguments: [
                        "-c", #"model_provider="old""#,
                        "-c", #"model_providers.old.base_url="https://old.example.com""#,
                        "-c", #"model_catalog_json="/old/catalog.json""#,
                        "--model", "old-model",
                    ],
                    configurationRoots: ["CODEX_HOME": "/source/codex"],
                    providerID: profile.id
                )
            )
            #expect(descriptor.providerID == profile.id)
            #expect(descriptor.arguments.isEmpty)
            let resumed = try await core.commandForResume(descriptor)
            #expect(resumed.command.env["CODEX_HOME"] == "/source/codex")
            #expect(resumed.command.env["CUSTOM_API_KEY"] == "fixture-key")
            #expect(resumed.command.nativeCodexInvocation.args.contains(#"model_provider="custom""#))
            #expect(resumed.command.nativeCodexInvocation.args.contains(#"model_reasoning_effort="medium""#))
            #expect(resumed.command.nativeCodexInvocation.args.contains(catalogArgument(environment: environment, providerID: profile.id)))
            #expect(!resumed.command.nativeCodexInvocation.args.contains(#"model_provider="old""#))
            #expect(!resumed.command.nativeCodexInvocation.args.contains(#"model_catalog_json="/old/catalog.json""#))
            #expect(!resumed.command.nativeCodexInvocation.args.contains("old-model"))
            #expect(resumed.command.nativeCodexInvocation.args.contains("custom-model"))
        }
    }

    @Test("Manual inline Provider definitions require manual recovery")
    func manualProviderOverridesRejectRecovery() async throws {
        try await withDependencies {
            $0[AgentForkHistoryClient.self].root = { _, _, _ in "/source/codex" }
        } operation: {
            let core = makeCore()
            try await core.initialize(makeEnv(), host: MockPluginHost())
            let arguments = [
                "-c", #"model_provider="missing""#,
                "-c", #"model_providers.missing.base_url="https://api.example.com/v1""#,
            ]
            await #expect(throws: AgentResumeConfigurationError.self) {
                try await core.recoveryDescriptor(
                    sessionID: UUID().uuidString,
                    projectPath: "/repo",
                    invocation: .init(
                        executable: "/tools/codex",
                        arguments: arguments,
                        configurationRoots: ["CODEX_HOME": "/source/codex"]
                    )
                )
            }
        }
    }

    @Test("pluginID is codex")
    func pluginID() {
        #expect(CodexPluginCore.pluginID == "codex")
    }

    @Test("initialize pushes a project list to the host")
    func initializePushesProjects() async throws {
        let host = MockPluginHost()
        let core = makeCore()
        try await core.initialize(makeEnv(), host: host)
        let calls = await host.projectsCalls
        // At least one setProjects call happened during the initial scan.
        #expect(calls.count >= 1)
    }

    @Test("refreshProjects pushes again")
    func refreshPushesProjects() async throws {
        let host = MockPluginHost()
        let core = makeCore()
        try await core.initialize(makeEnv(), host: host)
        let before = await host.projectsCalls.count
        await core.refreshProjects()
        let after = await host.projectsCalls.count
        #expect(after == before + 1)
    }

    @Test("commandForLaunch returns the configured command when autoRun is on")
    func commandForLaunchEnabled() async throws {
        let settings = try JSONEncoder().encode(
            CodexSettings(commandPath: "/opt/codex", autoRun: true)
        )
        let host = MockPluginHost()
        let core = makeCore()
        try await core.initialize(makeEnv(settings: settings), host: host)

        let launch = await core.commandForLaunch(projectPath: "/Users/test/Proj")
        #expect(launch?.nativeCodexInvocation.command == "/opt/codex")
    }

    @Test("commandForLaunch appends -c otel overrides when a receiver endpoint is present")
    func commandForLaunchInjectsOtel() async throws {
        let settings = try JSONEncoder().encode(CodexSettings(commandPath: "codex", autoRun: true))
        let host = MockPluginHost()
        let core = makeCore()
        try await core.initialize(
            makeEnv(settings: settings, otlpEndpoint: URL(string: "http://127.0.0.1:4318")),
            host: host
        )

        let launch = await core.commandForLaunch(projectPath: "/Users/test/Proj")
        #expect(launch?.nativeCodexInvocation.command == "codex")
        let args = launch?.nativeCodexInvocation.args ?? []
        #expect(args.contains("-c"))
        #expect(args.contains(#"otel.exporter.otlp-http.endpoint="http://127.0.0.1:4318/v1/logs""#))
        #expect(args.contains(#"otel.log_user_prompt=false"#))
        #expect(args.contains("--dangerously-bypass-hook-trust"))
        #expect(args.filter { $0 == "--no-daemon" }.count == 1)
    }

    @Test("commandForLaunch omits otel overrides when exportTelemetry is off")
    func commandForLaunchRespectsTelemetryOptOut() async throws {
        let settings = try JSONEncoder().encode(
            CodexSettings(commandPath: "codex", autoRun: true, exportTelemetry: false)
        )
        let host = MockPluginHost()
        let core = makeCore()
        try await core.initialize(
            makeEnv(settings: settings, otlpEndpoint: URL(string: "http://127.0.0.1:4318")),
            host: host
        )

        let launch = await core.commandForLaunch(projectPath: "/Users/test/Proj")
        #expect(launch?.nativeCodexInvocation.command == "codex")
        #expect(launch?.nativeCodexInvocation.args == ["-c", #"model_provider="openai""#, "--dangerously-bypass-hook-trust", "--no-daemon"])
        #expect(launch?.env[AgentProviderEnvironment.markerKey] == CodexSettings.builtInProviderID)
    }

    @Test("commandForLaunch omits otel overrides when no receiver endpoint is available")
    func commandForLaunchNoEndpoint() async throws {
        let settings = try JSONEncoder().encode(CodexSettings(commandPath: "codex", autoRun: true))
        let host = MockPluginHost()
        let core = makeCore()
        try await core.initialize(makeEnv(settings: settings), host: host) // no endpoint

        let launch = await core.commandForLaunch(projectPath: "/Users/test/Proj")
        #expect(launch?.nativeCodexInvocation.args == ["-c", #"model_provider="openai""#, "--dangerously-bypass-hook-trust", "--no-daemon"])
        #expect(launch?.env[AgentProviderEnvironment.markerKey] == CodexSettings.builtInProviderID)
    }

    @Test("commandForLaunch declines when autoRun is off")
    func commandForLaunchDisabled() async throws {
        let settings = try JSONEncoder().encode(
            CodexSettings(commandPath: "/opt/codex", autoRun: false)
        )
        let host = MockPluginHost()
        let core = makeCore()
        try await core.initialize(makeEnv(settings: settings), host: host)

        let launch = await core.commandForLaunch(projectPath: "/Users/test/Proj")
        #expect(launch == nil)
    }

    @Test("Manual launch shares UI defaults; process-local execution and hook trust are independent of Auto-run and telemetry")
    func terminalTelemetry() async throws {
        let core = makeCore()
        let endpoint = URL(string: "http://127.0.0.1:54321")
        try await core.initialize(makeEnv(otlpEndpoint: endpoint), host: MockPluginHost())
        let automatic = await core.commandForLaunch(projectPath: "/fixture")
        #expect(["-c", #"model_provider="openai""#] + (await core.terminalLaunchArguments()) == automatic?.args)
        _ = try await core.applySettings(JSONEncoder().encode(CodexSettings(autoRun: false)))
        #expect(await core.commandForLaunch(projectPath: "/fixture") == nil)
        #expect(["-c", #"model_provider="openai""#] + (await core.terminalLaunchArguments()) == automatic?.args)
        _ = try await core.applySettings(JSONEncoder().encode(CodexSettings(exportTelemetry: false)))
        #expect(await core.terminalTelemetryArguments().isEmpty)
        #expect(await core.terminalLaunchArguments() == ["--dangerously-bypass-hook-trust", "--no-daemon"])
        await core.shutdown()
    }

    @Test("applySettings updates the launch command")
    func applySettingsUpdatesLaunch() async throws {
        let host = MockPluginHost()
        let core = makeCore()
        try await core.initialize(makeEnv(), host: host)

        let newSettings = try JSONEncoder().encode(
            CodexSettings(commandPath: "/new/codex", autoRun: true)
        )
        let result = await core.applySettings(newSettings)
        guard case .applied = result else {
            Issue.record("expected .applied")
            return
        }
        let launch = await core.commandForLaunch(projectPath: "/x")
        #expect(launch?.nativeCodexInvocation.command == "/new/codex")
    }

    @Test("shutdown is safe to call and stops delivery")
    func shutdownStopsDelivery() async throws {
        let host = MockPluginHost()
        let core = makeCore()
        try await core.initialize(makeEnv(), host: host)
        await core.shutdown()

        // After shutdown the host reference is cleared, so delivery is a no-op.
        await core.deliverResponse(sessionID: "s", requestID: "r", .prompt(text: "hi"))
        let texts = await host.sentText
        #expect(texts.isEmpty)
    }
}
