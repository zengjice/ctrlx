import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CodexPluginCore
#if os(macOS)
    import CtrlxVaultCore
    import CtrlxVaultProtocol
#endif

#if os(macOS)
    struct CodexVaultAndAccountTests {
        private func makeTempDir(_ prefix: String) throws -> URL {
            let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        private func makeSettingsJSON(_ settings: CodexSettings) throws -> Data {
            try JSONEncoder().encode(settings)
        }

        @Test
        func managedSubscriptionAccountWrapsCodexHomeScrubsAPIKeysAndSupportsLogout() async throws {
            let root = try makeTempDir("cx-codex")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            var c1 = try registry.allocateAccount(pluginID: "codex", alias: "Work Pro")
            c1.accountHint = "work@example.test"
            try registry.registerAccount(c1)
            let c1Path = c1.path

            let stateDir = root.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

            let settings = CodexSettings(commandPath: "/opt/homebrew/bin/codex", autoRun: true)
            let settingsData = try makeSettingsJSON(settings)
            let sessionID = UUID().uuidString

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentForkHistoryClient.self].root = { _, _, _ in c1Path }
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
            } operation: {
                let core = CodexPluginCore(distribution: .codex)
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: stateDir, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyPluginHost()
                )
                let options = await core.providerOptions()
                #expect(options.contains(where: { $0.id == "openai" }))
                #expect(options.contains(where: { $0.id == "openai:c1" && $0.name == "OpenAI · Work Pro" }))

                // Launch with managed subscription account sets isolated CODEX_HOME and scrubs API keys.
                let launch = try #require(await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "openai:c1"))
                #expect(launch.env["CODEX_HOME"] == c1Path)
                #expect(launch.env[AgentProviderEnvironment.markerKey] == "openai:c1")
                #expect(launch.unsetEnvironment.contains("OPENAI_API_KEY"))
                #expect(launch.unsetEnvironment.contains("OPENAI_BASE_URL"))
                #expect(launch.unsetEnvironment.contains("CODEX_API_KEY"))
                #expect(!launch.unsetEnvironment.contains("CODEX_HOME"))

                // Default official subscription scrubs CODEX_HOME too.
                let defaultLaunch = try #require(await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "openai"))
                #expect(defaultLaunch.env["CODEX_HOME"] == nil)
                #expect(defaultLaunch.unsetEnvironment.contains("CODEX_HOME"))
                #expect(defaultLaunch.unsetEnvironment.contains("OPENAI_API_KEY"))

                // Logout and resume succeeds for managed official subscription (`openai:c1`).
                let descriptor = AgentResumeDescriptor(
                    pluginID: "codex",
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    configurationRoot: c1Path,
                    usesDefaultConfiguration: false,
                    executable: "/opt/homebrew/bin/codex",
                    // swiftlint:disable:next custom_no_number_decimals - Keep all components of the version fixture.
                    cliVersion: "codex-cli 0.146.0",
                    arguments: [],
                    providerID: "openai:c1"
                )
                let logoutLaunch = try await core.commandForLogoutAndResume(descriptor)
                #expect(logoutLaunch.command.command == "/bin/sh")
                #expect(logoutLaunch.command.args.last?.contains("'/opt/homebrew/bin/codex' 'logout'") == true)
                #expect(logoutLaunch.command.env["CODEX_HOME"] == c1Path)
            }
        }

        @Test
        func vaultCustomProviderWrapsOuterVaultInnerNativeChatAndPreservesForkRoot() async throws {
            let root = try makeTempDir("cx-codex-v")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            try vaultStore.upsert(VaultProviderMetadata(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer
            ))
            let stateDir = root.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

            let profile = CodexProviderProfile(
                id: "openrouter",
                name: "OpenRouter",
                baseURL: "https://openrouter.ai/api/v1",
                model: "openai/gpt-5.4",
                models: ["openai/gpt-5.4", "anthropic/claude-sonnet-4-6"],
                environmentKey: "OPENROUTER_API_KEY",
                reasoningEffort: .high,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let settings = CodexSettings(commandPath: "/opt/homebrew/bin/codex", autoRun: true, providers: [profile])
            let settingsData = try makeSettingsJSON(settings)
            let fakeVault = root.appendingPathComponent("CtrlXVault")
            let sourceRolloutRoot = root.appendingPathComponent("source-home").path
            let sessionID = UUID().uuidString

            let syncedRoots = LockIsolated<[String]>([])

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self].resolveBinaryURL = { fakeVault }
                $0[CodexProviderConfigurationClient.self].synchronize = { _, roots, _ in
                    syncedRoots.withValue { $0.append(contentsOf: roots) }
                }
                $0[AgentForkHistoryClient.self].root = { _, _, _ in sourceRolloutRoot }
                let modelsJSON = Data(#"{"models":[{"slug":"gpt-5.4","display_name":"GPT-5.4","base_instructions":"You are a helpful coding assistant.","visibility":"list","supported_reasoning_levels":[{"effort":"high"}]}]}"#.utf8)
                $0[ProcessRunner.self].run = { _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: modelsJSON, stderr: Data())
                }
                $0[ProcessRunner.self].runBounded = { _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: modelsJSON, stderr: Data())
                }
            } operation: {
                let core = CodexPluginCore(distribution: .codex)
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: stateDir, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyPluginHost()
                )

                // 1. New launch uses clean c-api directory, outer CtrlXVault, inner native_chat.py, ZERO real key in env.
                let launch = try #require(await core.commandForLaunch(
                    projectPath: "/tmp/proj",
                    providerID: "openrouter",
                    overridingArguments: ["--no-daemon"]
                ))
                #expect(launch.command == fakeVault.path)
                #expect(launch.args.first == "proxy")
                #expect(launch.args.contains("--expect-url"))
                #expect(launch.args.contains("https://openrouter.ai/api/v1"))
                #expect(launch.args.contains("--env-key"))
                #expect(launch.args.contains("OPENROUTER_API_KEY"))
                #expect(launch.env["OPENROUTER_API_KEY"] == nil)
                #expect(launch.env[AgentProviderEnvironment.markerKey] == "openrouter")
                #expect(launch.env["CODEX_HOME"]?.hasSuffix("/a/c-api") == true)

                // Inner native_chat.py preserved & placeholder base_url injected.
                let unwrapped = try #require(VaultLaunchSpec.unwrapProxyInvocation(command: launch.command, arguments: launch.args))
                #expect(unwrapped.command == "/usr/bin/python3")
                #expect(unwrapped.arguments.contains("launch"))
                #expect(unwrapped.arguments.contains("/opt/homebrew/bin/codex"))
                #expect(unwrapped.arguments.contains(where: { $0.contains(VaultLaunchSpec.baseURLPlaceholder) }))
                #expect(CodexNativeChatLaunch.executable(launch) == "/opt/homebrew/bin/codex")

                // 2. Fork from official subscription to Vault custom API MUST preserve source CODEX_HOME!
                let fork = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    targetProviderID: "openrouter"
                )
                #expect(fork.command.command == fakeVault.path)
                #expect(fork.command.env["CODEX_HOME"] == sourceRolloutRoot)
                #expect(fork.command.env["OPENROUTER_API_KEY"] == nil)

                // 3. Static model options work without triggering Vault.
                let customModels = await core.customProviderModelOptions(providerID: "openrouter")
                #expect(customModels?.map(\.id) == ["openai/gpt-5.4", "anthropic/claude-sonnet-4-6"])
            }
        }

        @Test
        func traexNeverLoadsCodexManagedAccounts() async throws {
            let root = try makeTempDir("cx-traex")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "Work")
            try registry.registerAccount(c1)

            await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
            } operation: {
                let traex = CodexPluginCore(distribution: .traex)
                let options = await traex.providerOptions()
                #expect(!options.contains(where: { $0.id.hasPrefix("openai") }))
            }
        }

        @Test
        func codexAccountReporterUsesAliasLabelAndParsesRealTopLevelResetCreditsAndDetectsKeyringSwitch() async throws {
            let date = Date(timeIntervalSince1970: 1_792_232_400)
            let signedInA = Data(#"{"account":{"type":"chatgpt","email":"a@example.test","planType":"pro"}}"#.utf8)
            let signedInB = Data(#"{"account":{"type":"chatgpt","email":"b@example.test","planType":"pro"}}"#.utf8)
            // Real codex-cli v2 schema: top-level `rateLimitResetCredits.availableCount` (integer), even without `bucket.credits`.
            let limitsTopLevelOnly = Data(#"{"accountId":"ws-a","rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":25,"windowDurationMins":10080,"resetsAt":1792816153}}},"rateLimitResetCredits":{"availableCount":3}}"#.utf8)
            let limitsZero = Data(#"{"accountId":"ws-b","rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":10,"windowDurationMins":10080,"resetsAt":1792816153}}},"rateLimitResetCredits":{"availableCount":0}}"#.utf8)
            let rootPath = "/tmp/cx-alias-c1"

            let accounts = await withDependencies {
                $0.date.now = date
                $0[AccountConfigurationClient.self].read = { _ in nil }
                $0[CodexAccountClient.self].read = { _, _ in
                    .init(account: signedInA, limits: limitsTopLevelOnly, confirmedAccount: signedInA)
                }
            } operation: {
                let reporter = CodexAccountReporter()
                return await reporter.accounts(
                    command: "codex",
                    roots: [URL(fileURLWithPath: rootPath)],
                    aliasesByPath: [rootPath: "Work Pro"]
                )
            }
            let first = try #require(accounts.first)
            #expect(first.configurationLabel == "Work Pro")
            #expect(first.credits?.balance == nil)
            #expect(first.credits?.resetCreditsAvailableCount == 3)

            // R15: Keyring mode mid-request A -> B switch discards mixed reply and retries cleanly.
            let attemptCounter = LockIsolated(0)
            let switchedAccounts = await withDependencies {
                $0.date.now = date
                $0[AccountConfigurationClient.self].read = { _ in nil }
                $0[CodexAccountClient.self].read = { _, _ in
                    let attempt = attemptCounter.withValue { n -> Int in n += 1; return n }
                    if attempt == 1 {
                        // Mixed: initial account A, limits + confirmed account B!
                        return .init(account: signedInA, limits: limitsZero, confirmedAccount: signedInB)
                    }
                    // Second attempt consistent B/B.
                    return .init(account: signedInB, limits: limitsZero, confirmedAccount: signedInB)
                }
            } operation: {
                let reporter = CodexAccountReporter()
                return await reporter.accounts(
                    command: "codex",
                    roots: [URL(fileURLWithPath: rootPath)],
                    aliasesByPath: [rootPath: "Work Pro"]
                )
            }
            let retried = try #require(switchedAccounts.first)
            #expect(attemptCounter.value == 2)
            #expect(retried.label == "b@example.test")
            #expect(retried.credits?.resetCreditsAvailableCount == 0)
        }

        @Test
        func projectBindingOverridesGlobalDefaultAndBareCodexUnderVaultKeepsNativeChatAndCAPIRoots() async throws {
            let root = try makeTempDir("cx-r05-r09-r10")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "Primary")
            try registry.registerAccount(c1)
            let c2 = try registry.allocateAccount(pluginID: "codex", alias: "Secondary")
            try registry.registerAccount(c2)
            try registry.setDefaultAccount(pluginID: "codex", identifier: "Primary")
            let projectDir = root.appendingPathComponent("proj").path
            try registry.bindProject(pluginID: "codex", directory: projectDir, identifier: "Secondary")

            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            try vaultStore.upsert(VaultProviderMetadata(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer
            ))
            let profile = CodexProviderProfile(
                id: "openrouter",
                name: "OpenRouter",
                baseURL: "https://openrouter.ai/api/v1",
                model: "openai/gpt-5.4",
                environmentKey: "OPENROUTER_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            // Bare default `"codex"` command (R09) + custom API default (R05).
            let settings = CodexSettings(
                commandPath: "codex",
                autoRun: true,
                providers: [profile],
                defaultProviderID: "openrouter"
            )
            let settingsData = try makeSettingsJSON(settings)
            let fakeVault = root.appendingPathComponent("CtrlXVault")
            let stateDir = root.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            let seenForkRoots = LockIsolated<[String]>([])
            let sessionID = UUID().uuidString

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self].resolveBinaryURL = { fakeVault }
                $0[CodexProviderConfigurationClient.self].synchronize = { _, _, _ in }
                $0[AgentForkHistoryClient.self].root = { _, roots, _ in
                    seenForkRoots.setValue(roots)
                    return roots.last ?? c1.path
                }
                let modelsJSON = Data(#"{"models":[{"slug":"gpt-5.4","display_name":"GPT-5.4","base_instructions":"hi","visibility":"list","supported_reasoning_levels":[]}]}"#.utf8)
                $0[ProcessRunner.self].run = { _, _, _, _ in ProcessResult(exitCode: 0, stdout: modelsJSON, stderr: Data()) }
                $0[ProcessRunner.self].runBounded = { _, _, _, _, _ in ProcessResult(exitCode: 0, stdout: modelsJSON, stderr: Data()) }
            } operation: {
                let core = CodexPluginCore(distribution: .codex)
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: stateDir, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyPluginHost()
                )

                // R05: Project binding in `projectDir` overrides custom API global default even via commandForLaunch(projectPath:).
                let boundLaunch = try #require(await core.commandForLaunch(projectPath: projectDir))
                #expect(boundLaunch.env["CODEX_HOME"] == c2.path)
                #expect(boundLaunch.env[AgentProviderEnvironment.markerKey] == "openai:c2")
                // Non-Vault bare "codex" preserves shell wrapper (R09 preserved path).
                #expect(boundLaunch.command == "codex")

                // R09: Bare "codex" with Vault wraps inner native_chat.py!
                let vaultLaunch = try #require(await core.commandForLaunch(projectPath: "/tmp/other", providerID: "openrouter"))
                #expect(vaultLaunch.command == fakeVault.path)
                let unwrapped = try #require(VaultLaunchSpec.unwrapProxyInvocation(command: vaultLaunch.command, arguments: vaultLaunch.args))
                #expect(unwrapped.command == "/usr/bin/python3")
                #expect(unwrapped.arguments.contains("codex"))

                // R09: `--remote` skips native_chat.py even under Vault.
                let remoteVaultLaunch = try #require(await core.commandForLaunch(
                    projectPath: "/tmp/other",
                    providerID: "openrouter",
                    overridingArguments: ["--remote", "unix:///tmp/r.sock"]
                ))
                let unwrappedRemote = try #require(VaultLaunchSpec.unwrapProxyInvocation(command: remoteVaultLaunch.command, arguments: remoteVaultLaunch.args))
                #expect(unwrappedRemote.command == "codex")

                // R10: After c-api was created, codexHomeRoots includes it while codexSubscriptionRoots excludes it!
                let homeRoots = await core.codexHomeRoots().map(\.path)
                let subRoots = await core.codexSubscriptionRoots().map(\.path)
                #expect(homeRoots.contains(where: { $0.hasSuffix("/a/c-api") }))
                #expect(!subRoots.contains(where: { $0.hasSuffix("/a/c-api") }))

                // Cross-API Fork passes c-api in candidate roots.
                _ = try await core.commandForFork(sessionID: sessionID, projectPath: projectDir, targetProviderID: "openrouter")
                #expect(seenForkRoots.value.contains(where: { $0.hasSuffix("/a/c-api") }))
            }
        }

        @Test
        func nativeForkRejectsCrossOfficialSubscriptionSwitchAndAllowsSameAccount() async throws {
            let root = try makeTempDir("cx-r06")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "Work")
            try registry.registerAccount(c1)
            let c2 = try registry.allocateAccount(pluginID: "codex", alias: "Personal")
            try registry.registerAccount(c2)
            let sessionID = UUID().uuidString

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentForkHistoryClient.self].root = { _, _, _ in c1.path }
            } operation: {
                let core = CodexPluginCore(distribution: .codex)
                // Cross-subscription c1 -> c2 MUST fail before launch.
                await #expect(throws: AgentForkError.self) {
                    _ = try await core.commandForFork(sessionID: sessionID, projectPath: "/tmp/proj", targetProviderID: "openai:c2")
                }
                // Cross-subscription c1 -> default openai MUST fail before launch.
                await #expect(throws: AgentForkError.self) {
                    _ = try await core.commandForFork(sessionID: sessionID, projectPath: "/tmp/proj", targetProviderID: "openai")
                }
                // Same subscription account c1 -> c1 succeeds.
                let same = try await core.commandForFork(sessionID: sessionID, projectPath: "/tmp/proj", targetProviderID: "openai:c1")
                #expect(same.command.env["CODEX_HOME"] == c1.path)
                #expect(same.command.env[AgentProviderEnvironment.markerKey] == "openai:c1")

                // R06: Remove c1 from accounts.json WITHOUT purging directory -> Fork to built-in `openai` MUST STILL fail!
                _ = try registry.removeAccount(pluginID: "codex", id: c1.id, expectedPath: c1.path, purgeDirectory: false)
                await #expect(throws: AgentForkError.self) {
                    _ = try await core.commandForFork(
                        sessionID: sessionID,
                        projectPath: "/tmp/proj",
                        targetProviderID: "openai",
                        locatingWith: AgentResumeInvocation(
                            executable: "/opt/homebrew/bin/codex",
                            arguments: [],
                            configurationRoots: ["CODEX_HOME": c1.path],
                            providerID: "openai:c1"
                        )
                    )
                }
            }

            // R06: Unmanaged manual additionalConfigFolders switching back to built-in `openai` stays ALLOWED!
            let manualFolder = root.appendingPathComponent("manual-extra-codex", isDirectory: true)
            try FileManager.default.createDirectory(at: manualFolder, withIntermediateDirectories: true)
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentForkHistoryClient.self].root = { _, _, _ in manualFolder.path }
            } operation: {
                let core = CodexPluginCore(distribution: .codex)
                let manualFork = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    targetProviderID: "openai"
                )
                #expect(manualFork.command.env["CODEX_HOME"] == manualFolder.path)
            }
        }

        // MARK: - R15: Keyring Post-Limits Confirmation Failure & File-Mode Fallback

        @Test
        func codexAccountReporterRejectsMissingPostLimitsConfirmationInKeyringModeAndFallsBackInFileMode() async throws {
            let date = Date(timeIntervalSince1970: 1_792_232_400)
            let signedInA = Data(#"{"account":{"type":"chatgpt","email":"a@example.test","planType":"pro"}}"#.utf8)
            let limitsB = Data(#"{"accountId":"ws-a","rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":95,"windowDurationMins":10080,"resetsAt":1792816153}}}}"#.utf8)
            let rootPath = "/tmp/cx-r15-check"

            // Keyring mode (no auth.json) where 3rd account/read failed or timed out (confirmedAccount == nil) -> retries once then fails cleanly!
            let keyringAttempts = LockIsolated(0)
            let keyringAccounts = await withDependencies {
                $0.date.now = date
                $0[AccountConfigurationClient.self].read = { _ in nil }
                $0[CodexAccountClient.self].read = { _, _ in
                    keyringAttempts.withValue { $0 += 1 }
                    return .init(account: signedInA, limits: limitsB, confirmedAccount: nil)
                }
            } operation: {
                let reporter = CodexAccountReporter()
                return await reporter.accounts(command: "codex", roots: [URL(fileURLWithPath: rootPath)])
            }
            #expect(keyringAttempts.value == 2)
            #expect(keyringAccounts.first?.availability == .failed)
            #expect(keyringAccounts.first?.windows.isEmpty == true)

            // File mode (valid auth.json matching ws-a) where 3rd account/read failed (confirmedAccount == nil) -> falls back cleanly!
            let jwtPayload = try JSONSerialization.data(withJSONObject: [
                "email": "a@example.test",
                "https://api.openai.com/auth": ["chatgpt_account_id": "ws-a", "chatgpt_user_id": "u-a"],
            ]).base64EncodedString().replacingOccurrences(of: "=", with: "")
            let authJSON = try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt",
                "tokens": ["account_id": "ws-a", "id_token": "hdr.\(jwtPayload).sig"],
            ])
            let fileAccounts = await withDependencies {
                $0.date.now = date
                $0[AccountConfigurationClient.self].read = { _ in authJSON }
                $0[CodexAccountClient.self].read = { _, _ in
                    .init(account: signedInA, limits: limitsB, confirmedAccount: nil)
                }
            } operation: {
                let reporter = CodexAccountReporter()
                return await reporter.accounts(command: "codex", roots: [URL(fileURLWithPath: rootPath)])
            }
            #expect(fileAccounts.first?.availability == .available)
            #expect(fileAccounts.first?.windows.count == 1)
        }

        // MARK: - R10/R12: Externally Created c-api Syncs Watchers & Hooks Idempotently

        @Test
        func codexPluginSyncsExternallyCreatedCleanAPIDirectoryWithoutRestart() async throws {
            let root = try makeTempDir("cx-r10-ext")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let stateDir = root.appendingPathComponent("state", isDirectory: true)
            let marketplace = root.appendingPathComponent("marketplace", isDirectory: true)
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: marketplace, withIntermediateDirectories: true)

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[ProcessRunner.self].run = { _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let core = CodexPluginCore(distribution: .codex)
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: stateDir, appVersion: "1.0.0", settings: Data(), marketplaceSource: marketplace),
                    host: DummyPluginHost()
                )
                // Before external CLI creates c-api, it is not in codexHomeRoots.
                #expect(!(await core.codexHomeRoots().map(\.path).contains(where: { $0.hasSuffix("/a/c-api") })))

                // External offline CLI creates c-api (accounts.json untouched!).
                let cAPI = try registry.ensureCleanCodexAPIDirectory()
                await core.managedAccountRootsChanged()

                // c-api is now tracked by codexHomeRoots while excluded from subscription quota roots.
                #expect(await core.codexHomeRoots().map(\.path).contains(cAPI.path))
                #expect(!(await core.codexSubscriptionRoots().map(\.path).contains(cAPI.path)))
            }
        }

        // MARK: - R32: Legacy Non-Colon Cross-Plugin Provider IDs Remain Valid on Codex & Traex

        @Test
        func codexAndTraexAcceptLegacyAnthropicAndAccountProviderIDsWhileRejectingReserved() {
            #expect(CodexSettings.isValidProviderID("anthropic"))
            #expect(CodexSettings.isValidProviderID("account"))
            #expect(!CodexSettings.isValidProviderID("openai"))
            #expect(!CodexSettings.isValidProviderID("openai:c1"))
            #expect(!CodexSettings.isValidProviderID("anthropic:k1"))
            #expect(!CodexSettings.isValidProviderID("account:foo"))
            #expect(!ManagedSubscriptionProviderID.isReservedCustomProviderID("anthropic", pluginID: "codex"))
            #expect(!ManagedSubscriptionProviderID.isReservedCustomProviderID("account", pluginID: "codex"))
            #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("openai", pluginID: "codex"))
            #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("openai:c1", pluginID: "codex"))
        }

        // MARK: - R55: New Codex Custom API Sessions Always Use Clean c-api Root Across Legacy, Loopback & Vault

        @Test
        func codexNewCustomAPISessionsUseCleanCAPIRootAcrossAllStorageModesWhileForkPreservesSource() async throws {
            let root = try makeTempDir("cx-r55")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let stateDir = root.appendingPathComponent("state", isDirectory: true)
            let marketplace = root.appendingPathComponent("marketplace", isDirectory: true)
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: marketplace, withIntermediateDirectories: true)

            let legacyProfile = CodexProviderProfile(
                id: "legacy-ext",
                name: "LegacyExt",
                baseURL: "https://legacy.example/v1",
                model: "gpt-4.1",
                models: ["gpt-4.1"],
                environmentKey: "OPENAI_API_KEY",
                storageMode: VaultProviderStorageMode.legacyLoginKeychain.rawValue
            )
            let loopbackProfile = CodexProviderProfile(
                id: "local-ollama",
                name: "LocalOllama",
                baseURL: "http://127.0.0.1:11434/v1",
                model: "qwen",
                models: ["qwen"],
                environmentKey: "OPENAI_API_KEY",
                storageMode: VaultProviderStorageMode.directLoopback.rawValue
            )
            let settingsData = try JSONEncoder().encode(CodexSettings(providers: [legacyProfile, loopbackProfile]))
            let secrets = SecretsService.inMemory()
            try await secrets.storeSecret("sk-legacy", AgentProviderKeychainAccount.account(pluginID: "codex", providerID: "legacy-ext"))
            let syncedRoots = LockIsolated<[String]>([])
            let sourceRolloutRoot = root.appendingPathComponent("source-rollout", isDirectory: true).path
            try FileManager.default.createDirectory(atPath: sourceRolloutRoot, withIntermediateDirectories: true)
            let sessionID = UUID().uuidString

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[SecretsService.self] = secrets
                $0[CodexProviderConfigurationClient.self].synchronize = { _, roots, _ in
                    syncedRoots.withValue { $0.append(contentsOf: roots) }
                }
                $0[AgentForkHistoryClient.self].root = { _, _, _ in sourceRolloutRoot }
                let modelsJSON = Data(#"{"models":[{"slug":"gpt-5.4","display_name":"GPT-5.4","base_instructions":"You are a helpful coding assistant.","visibility":"list","supported_reasoning_levels":[{"effort":"high"}]}]}"#.utf8)
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args.contains("models") {
                        return ProcessResult(exitCode: 0, stdout: modelsJSON, stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[ProcessRunner.self].runBounded = { _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: modelsJSON, stderr: Data())
                }
            } operation: {
                let core = CodexPluginCore(distribution: .codex)
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: stateDir, appVersion: "1.0.0", settings: settingsData, marketplaceSource: marketplace),
                    host: DummyPluginHost()
                )
                let expectedCAPI = registry.codexCleanAPIDirectory.path

                // Legacy and Loopback new sessions BOTH use clean c-api!
                let legacyLaunch = try #require(try await core.commandForLaunch(projectPath: root.path, providerID: "legacy-ext"))
                #expect(legacyLaunch.env["CODEX_HOME"] == expectedCAPI)
                let loopbackLaunch = try #require(try await core.commandForLaunch(projectPath: root.path, providerID: "local-ollama"))
                #expect(loopbackLaunch.env["CODEX_HOME"] == expectedCAPI)
                #expect(syncedRoots.value.contains(expectedCAPI))

                // Fork into legacy/loopback MUST preserve the source rollout CODEX_HOME!
                let invocation = AgentResumeInvocation(
                    executable: "codex",
                    arguments: [],
                    configurationRoots: ["CODEX_HOME": sourceRolloutRoot],
                    // swiftlint:disable:next custom_no_number_decimals - Keep all components of the version fixture.
                    version: "0.179.0"
                )
                let fork = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: root.path,
                    targetProviderID: "local-ollama",
                    locatingWith: invocation
                )
                #expect(fork.command.env["CODEX_HOME"] == sourceRolloutRoot)
            }
        }

        // MARK: - R53 & R60: Host CodexPluginCore Deduplicates Raw Passthrough Overrides and Matches CLI Model Catalog

        @Test
        func codexHostLaunchDeduplicatesRawModelAndEffortOverridesAndMatchesCLICatalogOutput() async throws {
            let root = try makeTempDir("cx-r53-60")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            try vaultStore.upsert(.init(
                pluginID: "codex",
                providerID: "or",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer
            ))
            let stateDir = root.appendingPathComponent("state", isDirectory: true)
            let cliStateDir = root.appendingPathComponent("cli-state", isDirectory: true)
            let marketplace = root.appendingPathComponent("marketplace", isDirectory: true)
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: marketplace, withIntermediateDirectories: true)

            let profile = CodexProviderProfile(
                id: "or",
                name: "OpenRouter",
                baseURL: "https://openrouter.ai/api/v1",
                model: "default-m",
                models: ["default-m", "extra-m"],
                environmentKey: "OPENROUTER_API_KEY",
                reasoningEffort: .high,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let settingsData = try JSONEncoder().encode(CodexSettings(commandPath: "/opt/homebrew/bin/codex", autoRun: true, providers: [profile]))
            let modelsJSON = Data(#"{"models":[{"slug":"gpt-5.4","display_name":"GPT-5.4","base_instructions":"You are a helpful coding assistant.","visibility":"list","supported_reasoning_levels":[{"effort":"high"}]}]}"#.utf8)
            let fakeVault = root.appendingPathComponent("CtrlXVault")

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self].resolveBinaryURL = { fakeVault }
                $0[CodexProviderConfigurationClient.self].synchronize = { _, _, _ in }
                $0[ProcessRunner.self].run = { _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: modelsJSON, stderr: Data())
                }
                $0[ProcessRunner.self].runBounded = { _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: modelsJSON, stderr: Data())
                }
            } operation: {
                let core = CodexPluginCore(distribution: .codex)
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: stateDir, appVersion: "1.0.0", settings: settingsData, marketplaceSource: marketplace),
                    host: DummyPluginHost()
                )

                // R53: Raw passthrough `-m explicit`, `-mexplicit`, `--model=explicit`, `-c model=...` suppress default `--model`.
                for rawOverride in [
                    ["-m", "explicit-m"],
                    ["-mexplicit-m"],
                    ["--model=explicit-m"],
                    ["-c", #"model="explicit-m""#],
                ] {
                    let launch = try #require(try await core.commandForLaunch(
                        projectPath: root.path,
                        providerID: "or",
                        overridingArguments: rawOverride
                    ))
                    #expect(!launch.args.contains("default-m"))
                }

                // R53: `-c model_reasoning_effort="low"` suppresses default `high` effort.
                let effortOverride = try #require(try await core.commandForLaunch(
                    projectPath: root.path,
                    providerID: "or",
                    overridingArguments: ["-c", #"model_reasoning_effort="low""#]
                ))
                #expect(!effortOverride.args.contains(#"model_reasoning_effort="high""#))
                #expect(effortOverride.args.contains("default-m"))

                // R53: Positional `-mexplicit-m` AFTER `--` MUST NOT suppress default `--model`.
                let postDash = try #require(try await core.commandForLaunch(
                    projectPath: root.path,
                    providerID: "or",
                    overridingArguments: ["--", "-mexplicit-m"]
                ))
                #expect(postDash.args.contains("default-m"))

                // R60: Host catalog written under `stateDir/model-catalogs/or.json` matches CLI builder byte-for-byte!
                let hostCatalog = stateDir.appendingPathComponent("model-catalogs/or.json")
                let cliCatalog = try CodexProviderModelCatalogBuilder.writeCatalog(
                    fromBundledCatalog: modelsJSON,
                    providerID: profile.id,
                    providerName: profile.name,
                    modelIDs: profile.modelIDs,
                    defaultReasoningEffort: profile.reasoningEffort?.rawValue,
                    stateDirectory: cliStateDir
                )
                #expect(try Data(contentsOf: hostCatalog) == Data(contentsOf: cliCatalog))
            }
        }
    }

    private actor DummyPluginHost: PluginHost {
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
