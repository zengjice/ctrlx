import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import ClaudeCodePluginCore
#if os(macOS)
    import CtrlxVaultCore
    import CtrlxVaultProtocol
#endif

#if os(macOS)
    struct ClaudeVaultAndAccountTests {
        private func makeTempDir(_ prefix: String) throws -> URL {
            let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        @Test
        func managedSubscriptionAccountSetsClaudeConfigDirScrubsAPIKeysAndSupportsLogout() async throws {
            let root = try makeTempDir("cx-claude")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            var k1 = try registry.allocateAccount(pluginID: "claude-code", alias: "Studio Max")
            k1.accountHint = "studio@example.test"
            try registry.registerAccount(k1)
            let k1Path = k1.path

            let settingsData = try JSONEncoder().encode(ClaudeCodeSettings(commandPath: "/opt/homebrew/bin/claude", autoRun: true))
            let sessionID = UUID().uuidString

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentForkHistoryClient.self].root = { _, _, _ in k1Path }
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
            } operation: {
                let core = ClaudeCodePluginCore()
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyClaudeHost()
                )
                let options = await core.providerOptions()
                #expect(options.contains(where: { $0.id == "anthropic" }))
                #expect(options.contains(where: { $0.id == "anthropic:k1" && $0.name == "Anthropic · Studio Max" }))

                let launch = try #require(await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "anthropic:k1"))
                #expect(launch.env["CLAUDE_CONFIG_DIR"] == k1Path)
                #expect(launch.env[AgentProviderEnvironment.markerKey] == "anthropic:k1")
                #expect(launch.unsetEnvironment.contains("ANTHROPIC_API_KEY"))
                #expect(launch.unsetEnvironment.contains("ANTHROPIC_AUTH_TOKEN"))
                #expect(launch.unsetEnvironment.contains("ANTHROPIC_BASE_URL"))

                // Default official subscription scrubs CLAUDE_CONFIG_DIR on fresh launch.
                let defaultLaunch = try #require(await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "anthropic"))
                #expect(defaultLaunch.unsetEnvironment.contains("CLAUDE_CONFIG_DIR"))

                // Logout and resume succeeds for managed official subscription (`anthropic:k1`).
                let descriptor = AgentResumeDescriptor(
                    pluginID: "claude-code",
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    configurationRoot: k1Path,
                    usesDefaultConfiguration: false,
                    executable: "/opt/homebrew/bin/claude",
                    cliVersion: "2.1.100 (Claude Code)",
                    arguments: [],
                    providerID: "anthropic:k1"
                )
                let logoutLaunch = try await core.commandForLogoutAndResume(descriptor)
                #expect(logoutLaunch.command.command == "/bin/sh")
                #expect(logoutLaunch.command.args.last?.contains("'/opt/homebrew/bin/claude' 'auth' 'logout'") == true)
                #expect(logoutLaunch.command.env["CLAUDE_CONFIG_DIR"] == k1Path)
            }
        }

        @Test
        func vaultCustomProviderWrapsInCtrlXVaultWithZeroPlaintextKeyInEnv() async throws {
            let root = try makeTempDir("cx-claude-v")
            defer { try? FileManager.default.removeItem(at: root) }
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            try vaultStore.upsert(VaultProviderMetadata(
                pluginID: "claude-code",
                providerID: "deepseek",
                allowedBaseUrl: "https://api.deepseek.com/anthropic",
                authHeader: .anthropicAuthToken
            ))
            let profile = ClaudeProviderProfile(
                id: "deepseek",
                name: "DeepSeek",
                baseURL: "https://api.deepseek.com/anthropic",
                model: "deepseek-chat",
                models: ["deepseek-chat", "deepseek-reasoner"],
                authKind: .authToken,
                environmentKey: ClaudeProviderAuthKind.authToken.environmentKey,
                reasoningEffort: .high,
                contextWindowTokens: 128_000,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let settingsData = try JSONEncoder().encode(
                ClaudeCodeSettings(commandPath: "/opt/homebrew/bin/claude", autoRun: true, providers: [profile])
            )
            let fakeVault = root.appendingPathComponent("CtrlXVault")

            try await withDependencies {
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self].resolveBinaryURL = { fakeVault }
            } operation: {
                let core = ClaudeCodePluginCore()
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyClaudeHost()
                )

                let launch = try #require(await core.commandForLaunch(
                    projectPath: "/tmp/proj",
                    providerID: "deepseek",
                    overridingArguments: nil
                ))
                #expect(launch.command == fakeVault.path)
                #expect(launch.args.first == "proxy")
                #expect(launch.args.contains("--base-url-env"))
                #expect(launch.args.contains("ANTHROPIC_BASE_URL"))
                #expect(launch.args.contains("--env-key"))
                #expect(launch.args.contains("ANTHROPIC_AUTH_TOKEN"))
                #expect(launch.args.contains("--expect-url"))
                #expect(launch.args.contains("https://api.deepseek.com/anthropic"))
                #expect(launch.env["ANTHROPIC_AUTH_TOKEN"] == nil)
                #expect(launch.env["ANTHROPIC_API_KEY"] == nil)
                #expect(launch.env["ANTHROPIC_BASE_URL"] == nil)
                #expect(launch.env["ANTHROPIC_MODEL"] == "deepseek-chat")
                #expect(launch.env["CLAUDE_CODE_MAX_CONTEXT_TOKENS"] == "128000")
                #expect(launch.env[AgentProviderEnvironment.markerKey] == "deepseek")

                let models = await core.customProviderModelOptions(providerID: "deepseek")
                #expect(models?.map(\.id) == ["deepseek-chat", "deepseek-reasoner"])
            }
        }

        @Test
        func claudeProjectBindingOverridesGlobalDefaultAndCrossSubscriptionForkRejectedAndAuthMismatchBlocked() async throws {
            let root = try makeTempDir("cx-claude-r05-r06-r19")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let k1 = try registry.allocateAccount(pluginID: "claude-code", alias: "Studio")
            try registry.registerAccount(k1)
            let k2 = try registry.allocateAccount(pluginID: "claude-code", alias: "Backup")
            try registry.registerAccount(k2)
            try registry.setDefaultAccount(pluginID: "claude-code", identifier: "Studio")
            let proj = root.appendingPathComponent("bound-proj").path
            try registry.bindProject(pluginID: "claude-code", directory: proj, identifier: "Backup")

            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            // Mismatched Vault auth header (.anthropicAuthToken) vs profile (.apiKey) -> R19
            try vaultStore.upsert(VaultProviderMetadata(
                pluginID: "claude-code",
                providerID: "badauth",
                allowedBaseUrl: "https://api.example.com/anthropic",
                authHeader: .anthropicAuthToken
            ))
            let mismatchedProfile = ClaudeProviderProfile(
                id: "badauth",
                name: "BadAuth",
                baseURL: "https://api.example.com/anthropic",
                model: "claude-sonnet-4-6",
                authKind: .apiKey,
                environmentKey: ClaudeProviderAuthKind.apiKey.environmentKey,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let settingsData = try JSONEncoder().encode(
                ClaudeCodeSettings(
                    commandPath: "/opt/homebrew/bin/claude",
                    autoRun: true,
                    providers: [mismatchedProfile],
                    defaultProviderID: "badauth"
                )
            )
            let fakeVault = root.appendingPathComponent("CtrlXVault")
            let sessionID = UUID().uuidString

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self].resolveBinaryURL = { fakeVault }
                $0[AgentForkHistoryClient.self].root = { _, _, _ in k1.path }
            } operation: {
                let core = ClaudeCodePluginCore()
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyClaudeHost()
                )

                // R05: Project binding overrides global custom API default via commandForLaunch(projectPath:).
                let launch = try #require(await core.commandForLaunch(projectPath: proj))
                #expect(launch.env["CLAUDE_CONFIG_DIR"] == k2.path)
                #expect(launch.env[AgentProviderEnvironment.markerKey] == "anthropic:k2")

                // R06: Cross-subscription native Fork k1 -> k2 and k1 -> default rejected.
                await #expect(throws: AgentForkError.self) {
                    _ = try await core.commandForFork(sessionID: sessionID, projectPath: proj, targetProviderID: "anthropic:k2")
                }
                await #expect(throws: AgentForkError.self) {
                    _ = try await core.commandForFork(sessionID: sessionID, projectPath: proj, targetProviderID: "anthropic")
                }

                // R19: Mismatched authKind vs Vault metadata rejected before launch.
                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForLaunch(projectPath: "/tmp/other", providerID: "badauth")
                }

                // R06: Remove k1 from accounts.json WITHOUT purging dir -> Fork to built-in `anthropic` MUST STILL fail!
                _ = try registry.removeAccount(pluginID: "claude-code", id: k1.id, expectedPath: k1.path, purgeDirectory: false)
                await #expect(throws: AgentForkError.self) {
                    _ = try await core.commandForFork(
                        sessionID: sessionID,
                        projectPath: proj,
                        targetProviderID: "anthropic",
                        locatingWith: AgentResumeInvocation(
                            executable: "/opt/homebrew/bin/claude",
                            arguments: [],
                            configurationRoots: ["CLAUDE_CONFIG_DIR": k1.path],
                            providerID: "anthropic:k1"
                        )
                    )
                }
            }

            // R06: Unmanaged manual additionalConfigFolders switching back to built-in `anthropic` stays ALLOWED!
            let manualFolder = root.appendingPathComponent("manual-extra-claude", isDirectory: true)
            try FileManager.default.createDirectory(at: manualFolder, withIntermediateDirectories: true)
            let forkModelOutput = try ClaudeForkDefaultModelTests.response(model: "claude-sonnet-4-6")
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentForkHistoryClient.self].root = { _, _, _ in manualFolder.path }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: forkModelOutput, stderr: Data())
                }
            } operation: {
                let core = ClaudeCodePluginCore()
                let manualFork = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: proj,
                    targetProviderID: "anthropic"
                )
                #expect(manualFork.command.env["CLAUDE_CONFIG_DIR"] == manualFolder.path)
            }
        }

        // MARK: - R32: Legacy Non-Colon Provider IDs (`openai`, `account`) Remain Valid on Claude

        @Test
        func claudeAcceptsLegacyOpenAIAndAccountProviderIDsWhileRejectingReserved() {
            #expect(ClaudeCodeSettings.isValidProviderID("openai"))
            #expect(ClaudeCodeSettings.isValidProviderID("account"))
            #expect(!ClaudeCodeSettings.isValidProviderID("anthropic"))
            #expect(!ClaudeCodeSettings.isValidProviderID("anthropic:k1"))
            #expect(!ClaudeCodeSettings.isValidProviderID("openai:c1"))
            #expect(!ClaudeCodeSettings.isValidProviderID("account:foo"))
            #expect(!ManagedSubscriptionProviderID.isReservedCustomProviderID("openai", pluginID: "claude-code"))
            #expect(!ManagedSubscriptionProviderID.isReservedCustomProviderID("account", pluginID: "claude-code"))
            #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("anthropic", pluginID: "claude-code"))
        }
    }

    private actor DummyClaudeHost: PluginHost {
        func emit(_: PluginEvent) async { }
        func emit(_: PluginEvent, origin _: PluginEventOrigin?) async { }
        func setProjects(_: [AgentProject]) async { }
        func sendText(sessionID _: String, _: String) async { }
        func sendKeys(sessionID _: String, _: [TmuxKey]) async { }
        func log(_: LogLine) async { }
        func agentPanesIfAvailable() async -> [String]? { nil }
        func eventOrigin(paneID _: String) async -> PluginEventOrigin? { nil }
    }
#endif
