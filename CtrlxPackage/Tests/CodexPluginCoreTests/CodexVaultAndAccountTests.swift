import Clocks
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
    import Darwin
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
        func nativeForkSupportsCrossOfficialSubscriptionSwitchWithModelPoliciesErrorClassificationAndTraexIsolation() async throws {
            let root = try makeTempDir("cx-cross-sub-fork")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "Work")
            try registry.registerAccount(c1)
            let c2 = try registry.allocateAccount(pluginID: "codex", alias: "Personal")
            try registry.registerAccount(c2)
            let sessionID = UUID().uuidString.lowercased()
            let forkedID = UUID().uuidString.lowercased()
            let rolloutPath = "\(c1.path)/sessions/2026/12/24/rollout-2026-12-24T12-00-00-\(sessionID).jsonl"
            let receivedRequests = LockIsolated<[CodexForkRequest]>([])

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentForkHistoryClient.self].root = { _, _, _ in c1.path }
                $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: c1.path, filePath: rolloutPath) }
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[CodexForkClient.self].forkThread = { req in
                    receivedRequests.withValue { $0.append(req) }
                    return forkedID
                }
            } operation: {
                let core = CodexPluginCore(distribution: .codex)
                let traexCore = CodexPluginCore(distribution: .traex)

                // D03: Side-effect awareness isolates Codex official subscriptions from
                // inherited Fork, custom API Providers, nil target, and Traex.
                #expect(await core.forkHasSideEffects(for: "openai:c2", inheriting: false) == true)
                #expect(await core.forkHasSideEffects(for: "openai", inheriting: false) == true)
                #expect(await core.forkHasSideEffects(for: "openai:c2", inheriting: true) == false)
                #expect(await core.forkHasSideEffects(for: nil, inheriting: false) == false)
                #expect(await core.forkHasSideEffects(for: "openrouter", inheriting: false) == false)
                #expect(await traexCore.forkHasSideEffects(for: "openai", inheriting: false) == false)

                let liveInvocation = AgentResumeInvocation(
                    executable: "/opt/homebrew/bin/codex",
                    arguments: ["-c", #"model="gpt-5.3""#, "-c", #"model_reasoning_effort="low""#],
                    configurationRoots: ["CODEX_HOME": c1.path],
                    providerID: "openai:c1",
                    modelSelection: .init(model: "gpt-5.4", effort: "high")
                )

                // 1. Cross-subscription c1 -> c2 with inheritSource uses live model over startup args.
                let cross = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    targetProviderID: "openai:c2",
                    locatingWith: liveInvocation,
                    modelOptions: .init(policy: .inheritSource)
                )
                #expect(cross.command.env["CODEX_HOME"] == URL(fileURLWithPath: c2.path).resolvingSymlinksInPath().path)
                #expect(cross.command.env[AgentProviderEnvironment.markerKey] == "openai:c2")
                #expect(cross.command.args.contains("resume"))
                #expect(cross.command.args.contains(forkedID))
                #expect(cross.command.args.contains(#"model="gpt-5.4""#))
                #expect(cross.command.args.contains(#"model_reasoning_effort="high""#))
                #expect(cross.createdSession?.targetAccountLabel == "OpenAI · Personal")
                #expect(cross.createdSession?.sessionID == forkedID)
                #expect(cross.createdSession?.recoveryCommand.contains(forkedID) == true)
                let firstReq = try #require(receivedRequests.value.last)
                #expect(firstReq.model == "gpt-5.4")
                #expect(firstReq.effort == "high")
                #expect(firstReq.sourceRolloutPath == rolloutPath)

                // 2. Startup-arg fallback when live model is unavailable.
                let startupOnlyInvocation = AgentResumeInvocation(
                    executable: "/opt/homebrew/bin/codex",
                    arguments: ["-m", "gpt-5.3", "-c", #"model_reasoning_effort="medium""#],
                    configurationRoots: ["CODEX_HOME": c1.path],
                    providerID: "openai:c1",
                    modelSelection: nil
                )
                _ = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    targetProviderID: "openai:c2",
                    locatingWith: startupOnlyInvocation,
                    modelOptions: .init(policy: .inheritSource)
                )
                #expect(receivedRequests.value.last?.model == "gpt-5.3")
                #expect(receivedRequests.value.last?.effort == "medium")

                // 3. Effort-only override inherits startup model and overrides effort.
                _ = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    targetProviderID: "openai:c2",
                    locatingWith: startupOnlyInvocation,
                    modelOptions: .init(policy: .inheritSource, customEffort: "xhigh")
                )
                #expect(receivedRequests.value.last?.model == "gpt-5.3")
                #expect(receivedRequests.value.last?.effort == "xhigh")

                // 4. Supplemental Decision 1: Missing live & startup model fails clearly on inheritSource.
                let unknownModelInvocation = AgentResumeInvocation(
                    executable: "/opt/homebrew/bin/codex",
                    arguments: [],
                    configurationRoots: ["CODEX_HOME": c1.path],
                    providerID: "openai:c1",
                    modelSelection: nil
                )
                do {
                    _ = try await core.commandForFork(
                        sessionID: sessionID,
                        projectPath: "/tmp/proj",
                        targetProviderID: "openai:c2",
                        locatingWith: unknownModelInvocation,
                        modelOptions: .init(policy: .inheritSource)
                    )
                    Issue.record("Expected missing source model failure")
                } catch let error as AgentForkPreflightError {
                    #expect(error.localizedDescription.contains("Target Account Default"))
                }

                // 5. targetDefault succeeds without source model, passing nil model/effort.
                let targetDefaultLaunch = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    targetProviderID: "openai",
                    locatingWith: unknownModelInvocation,
                    modelOptions: .init(policy: .targetDefault)
                )
                #expect(targetDefaultLaunch.createdSession?.targetUsesDefaultRoot == true)
                #expect(receivedRequests.value.last?.model == nil)
                #expect(receivedRequests.value.last?.effort == nil)

                // 6. Custom model + effort override passes explicit selection.
                _ = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    targetProviderID: "openai:c2",
                    locatingWith: unknownModelInvocation,
                    modelOptions: .init(policy: .custom, selection: .init(model: "o3-pro", effort: "high"))
                )
                #expect(receivedRequests.value.last?.model == "o3-pro")
                #expect(receivedRequests.value.last?.effort == "high")

                // 7. Legacy client (modelOptions == nil) with unknown source model falls back cleanly.
                let legacyCross = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    targetProviderID: "openai:c2",
                    locatingWith: unknownModelInvocation,
                    modelOptions: nil
                )
                #expect(legacyCross.createdSession?.sessionID == forkedID)

                // 8. Same subscription account c1 -> c1 stays zero-side-effect `codex fork`.
                let countBeforeSame = receivedRequests.value.count
                let same = try await core.commandForFork(sessionID: sessionID, projectPath: "/tmp/proj", targetProviderID: "openai:c1")
                #expect(receivedRequests.value.count == countBeforeSame)
                #expect(same.command.env["CODEX_HOME"] == c1.path)
                #expect(same.command.env[AgentProviderEnvironment.markerKey] == "openai:c1")
                #expect(same.command.args.contains("fork"))
                #expect(same.createdSession == nil)

                // 9. Decision 3: Removed-unpurged c1 -> Default openai crosses cleanly into ~/.codex.
                _ = try registry.removeAccount(pluginID: "codex", id: c1.id, expectedPath: c1.path, purgeDirectory: false)
                let fromRemoved = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    targetProviderID: "openai",
                    locatingWith: unknownModelInvocation,
                    modelOptions: .init(policy: .targetDefault)
                )
                #expect(fromRemoved.createdSession?.targetAccountLabel == "OpenAI (Default)")
            }

            // 10. Decision 3: Unmanaged non-default folder -> Default openai also crosses cleanly.
            let manualFolder = root.appendingPathComponent("manual-extra-codex", isDirectory: true)
            try FileManager.default.createDirectory(at: manualFolder, withIntermediateDirectories: true)
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentForkHistoryClient.self].root = { _, _, _ in manualFolder.path }
                $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: manualFolder.path, filePath: "\(manualFolder.path)/sessions/2026/12/24/rollout-\(sessionID).jsonl") }
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[CodexForkClient.self].forkThread = { _ in forkedID }
            } operation: {
                let core = CodexPluginCore(distribution: .codex)
                let manualFork = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    targetProviderID: "openai"
                )
                #expect(manualFork.createdSession?.targetUsesDefaultRoot == true)
                #expect(manualFork.command.args.contains("resume"))
                #expect(manualFork.command.args.contains(forkedID))
            }

            // 11. D07: Error classification — unsupported API, model incompatibility, and outcomeUnknown.
            #expect(
                CodexForkClient.classifyRPCError(
                    .init(code: -32_600, message: "thread/fork.path requires experimentalApi capability"),
                    requestedModel: "gpt-5.4",
                    requestedEffort: nil
                ) == .unsupportedExperimentalFork("thread/fork.path requires experimentalApi capability")
            )
            #expect(
                CodexForkClient.classifyRPCError(
                    .init(code: -32_602, message: "Unsupported model 'gpt-5.4-pro' for this workspace"),
                    requestedModel: "gpt-5.4-pro",
                    requestedEffort: "high"
                ) == .modelIncompatible("Unsupported model 'gpt-5.4-pro' for this workspace")
            )

            // Verify unsupportedExperimentalFork & modelIncompatible wrap in AgentForkPreflightError
            // while outcomeUnknown does NOT wrap in AgentForkPreflightError (locks requestID).
            let c3 = try registry.allocateAccount(pluginID: "codex", alias: "Backup")
            try registry.registerAccount(c3)
            for (injectedError, expectPreflight, expectSubstring) in [
                (CodexCrossAccountForkError.unsupportedExperimentalFork("no path"), true, "--context"),
                (CodexCrossAccountForkError.unsupportedExperimentalFork("unknown field excludeTurns"), true, "excludeTurns"),
                (CodexCrossAccountForkError.modelIncompatible("model unavailable"), true, "custom Model / Reasoning Effort"),
                (CodexCrossAccountForkError.outcomeUnknown("timed out after dispatch"), false, "timed out after dispatch"),
            ] as [(CodexCrossAccountForkError, Bool, String)] {
                await withDependencies {
                    $0[AccountRegistryClient.self] = .backed(by: registry)
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in c2.path }
                    $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: c2.path, filePath: rolloutPath) }
                    $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                    $0[CodexForkClient.self].forkThread = { _ in throw injectedError }
                } operation: {
                    let core = CodexPluginCore(distribution: .codex)
                    let inv = AgentResumeInvocation(
                        executable: "codex",
                        arguments: [],
                        configurationRoots: ["CODEX_HOME": c2.path],
                        providerID: "openai:c2",
                        modelSelection: .init(model: "gpt-5.4", effort: "high")
                    )
                    do {
                        _ = try await core.commandForFork(
                            sessionID: sessionID,
                            projectPath: "/tmp/proj",
                            targetProviderID: "openai:c3",
                            locatingWith: inv,
                            modelOptions: .init(policy: .inheritSource)
                        )
                        Issue.record("Expected error for \(injectedError)")
                    } catch {
                        #expect((error is AgentForkPreflightError) == expectPreflight)
                        #expect(error.localizedDescription.contains(expectSubstring))
                    }
                }
            }

            // 12. R09: Startup model argument extraction parser (aligned with CodexPassthroughArguments).
            #expect(CodexPluginCore.extractStartupModelSelection(from: ["--model=gpt-5.4", "-c", #"model_reasoning_effort="high""#]) == .init(model: "gpt-5.4", effort: "high"))
            #expect(CodexPluginCore.extractStartupModelSelection(from: ["-c", #"model="o3""#, "-m", "gpt-5.4"]) == .init(model: "gpt-5.4", effort: nil))
            #expect(CodexPluginCore.extractStartupModelSelection(from: ["-m=gpt-5.4", "-c=model_reasoning_effort=\"xhigh\""]) == .init(model: "gpt-5.4", effort: "xhigh"))
            #expect(CodexPluginCore.extractStartupModelSelection(from: ["-mgpt-5.4", "-cmodel_reasoning_effort=\"low\""]) == .init(model: "gpt-5.4", effort: "low"))
            #expect(CodexPluginCore.extractStartupModelSelection(from: ["-cmodel=\"o3-pro\"", "-c=model_reasoning_effort=\"medium\""]) == .init(model: "o3-pro", effort: "medium"))
            #expect(CodexPluginCore.extractStartupModelSelection(from: ["--no-alt-screen"]) == nil)
        }

        // MARK: - R03/R04/R06/R08/R11/R12: Codex Model Preservation, Live RPC Subprocess, & Cross-Account Matrix

        @Test
        func codexPreservesSourceProviderOnModelOnlyForkHonorsExplicitInheritValidatesEffortsAndHandlesLiveAppServerMatrix() async throws {
            let root = try makeTempDir("cx-codex-r1-fix")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "Work")
            try registry.registerAccount(c1)
            let cleanAPI = try registry.ensureCleanCodexAPIDirectory()
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            try vaultStore.upsert(VaultProviderMetadata(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer
            ))
            let openRouter = CodexProviderProfile(
                id: "openrouter",
                name: "OpenRouter",
                baseURL: "https://openrouter.ai/api/v1",
                model: "openai/gpt-4.1",
                environmentKey: "OPENROUTER_API_KEY",
                reasoningEffort: .medium,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let fakeVault = root.appendingPathComponent("CtrlXVault")
            let settingsData = try makeSettingsJSON(CodexSettings(
                commandPath: "/opt/homebrew/bin/codex",
                autoRun: true,
                exportTelemetry: false,
                providers: [openRouter]
            ))
            let sessionID = UUID().uuidString.lowercased()
            let projectDir = root.appendingPathComponent("proj", isDirectory: true)
            let worktreeDir = root.appendingPathComponent("proj-wt", isDirectory: true)
            try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)

            let bundledCatalog = #"{"models":[{"slug":"template-model","display_name":"Template","description":"Template","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"low","description":"Low"},{"effort":"medium","description":"Medium"},{"effort":"high","description":"High"}],"shell_type":"freeform","visibility":"hide","supported_in_api":false,"priority":99,"additional_speed_tiers":[],"service_tiers":[],"availability_nux":{"message":"New"},"upgrade":{"model":"newer","migration_markdown":"upgrade"},"model_messages":{"instructions_template":"i","approvals":"a"},"base_instructions":"i","include_skills_usage_instructions":true,"include_plugin_usage_instructions":true,"include_apps_usage_instructions":true,"support_verbosity":true,"default_verbosity":"high","apply_patch_tool_type":"freeform","web_search_tool_type":"text_and_image","truncation_policy":{"mode":"tokens","limit":10000},"supports_image_detail_original":true,"context_window":1000,"max_context_window":2000,"effective_context_window_percent":80,"experimental_supported_tools":[],"input_modalities":["text"],"supports_search_tool":true,"supports_experimental_context":true,"use_responses_lite":true,"supports_reasoning_effort_updates":true,"node_repl_auto_review_required":true,"node_repl_disabled":true,"model_specialty":"cyber","tool_mode":"code_mode_only","multi_agent_version":"v2","multi_agent_reasoning_effort":"high"}]}"#
            let catalogRunner = ProcessRunner(
                run: { _, _, _, _ in ProcessResult(exitCode: 0, stdout: Data(), stderr: Data()) },
                runBounded: { _, _, _, _, _ in ProcessResult(exitCode: 0, stdout: Data(bundledCatalog.utf8), stderr: Data()) }
            )

            // R03 + R04 + R11 checks on CodexPluginCore
            let forkCalls = LockIsolated(0)
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self].resolveBinaryURL = { fakeVault }
                $0[ProcessRunner.self] = catalogRunner
                $0[CodexProviderConfigurationClient.self].synchronize = { _, _, _ in }
                $0[AgentForkHistoryClient.self].root = { _, _, _ in cleanAPI.path }
                $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: cleanAPI.path, filePath: "\(cleanAPI.path)/sessions/rollout-\(sessionID).jsonl") }
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[CodexForkClient.self].forkThread = { _ in
                    forkCalls.withValue { $0 += 1 }
                    return UUID().uuidString.lowercased()
                }
            } operation: {
                let core = CodexPluginCore(distribution: .codex)
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyPluginHost()
                )
                let vaultSourceInv = AgentResumeInvocation(
                    executable: "/opt/homebrew/bin/codex",
                    arguments: [],
                    configurationRoots: ["CODEX_HOME": cleanAPI.path],
                    providerID: "openrouter",
                    modelSelection: .init(model: "anthropic/claude-sonnet-4", effort: "medium")
                )

                // R03: Explicit Current CLI configuration (`targetProviderID == nil`) MUST NOT
                // re-apply source Vault Provider `openrouter` even when model/effort policy is set.
                // R17: Configured custom Provider `openrouter` reports side effects when !inheriting
                // (config/batchWrite + model_catalog_json), while inheriting == true and nil stay false.
                #expect(await core.forkHasSideEffects(for: "openrouter", inheriting: false) == true)
                #expect(await core.forkHasSideEffects(for: "openrouter", inheriting: true) == false)
                #expect(await core.forkHasSideEffects(for: nil, inheriting: false) == false)
                for cliPolicy in [
                    AgentForkModelOptions(policy: .targetDefault),
                    AgentForkModelOptions(policy: .inheritSource),
                    AgentForkModelOptions(policy: .custom, selection: .init(model: "gpt-5.4", effort: "high")),
                ] {
                    let currentCLIFork = try await core.commandForFork(
                        sessionID: sessionID,
                        projectPath: projectDir.path,
                        targetProviderID: nil,
                        locatingWith: vaultSourceInv,
                        modelOptions: cliPolicy
                    )
                    #expect(currentCLIFork.command.command != fakeVault.path)
                    #expect(currentCLIFork.command.env[AgentProviderEnvironment.markerKey] == nil)
                    #expect(currentCLIFork.createdSession == nil)
                }

                // R03: When CLI/Host preserves source Provider (`targetProviderID == "openrouter"`)
                // for model-only / effort-only Fork, Vault proxy and model/effort overrides apply together.
                let modelOnlyFork = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: projectDir.path,
                    targetProviderID: "openrouter",
                    locatingWith: vaultSourceInv,
                    modelOptions: .init(policy: .custom, selection: .init(model: "openai/o3", effort: "high"))
                )
                #expect(modelOnlyFork.command.command == fakeVault.path)
                #expect(modelOnlyFork.command.env[AgentProviderEnvironment.markerKey] == "openrouter")
                #expect(modelOnlyFork.command.args.contains(#"model="openai/o3""#))
                #expect(modelOnlyFork.command.args.contains(#"model_reasoning_effort="high""#))

                let effortOnlyFork = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: projectDir.path,
                    targetProviderID: "openrouter",
                    locatingWith: vaultSourceInv,
                    modelOptions: .init(policy: .inheritSource, customEffort: "xhigh")
                )
                #expect(effortOnlyFork.command.command == fakeVault.path)
                #expect(effortOnlyFork.command.env[AgentProviderEnvironment.markerKey] == "openrouter")
                #expect(effortOnlyFork.command.args.contains(#"model="anthropic/claude-sonnet-4""#))
                #expect(effortOnlyFork.command.args.contains(#"model_reasoning_effort="xhigh""#))

                // R04: Explicit `.inheritSource` on custom API Provider ACTUALLY inherits source model (unlike `nil` which keeps provider default).
                let explicitInheritCustom = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: projectDir.path,
                    targetProviderID: "openrouter",
                    locatingWith: vaultSourceInv,
                    modelOptions: .init(policy: .inheritSource)
                )
                #expect(explicitInheritCustom.command.args.contains(#"model="anthropic/claude-sonnet-4""#))
                #expect(!explicitInheritCustom.command.args.contains("openai/gpt-4.1"))

                let omittedPolicyCustom = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: projectDir.path,
                    targetProviderID: "openrouter",
                    locatingWith: vaultSourceInv,
                    modelOptions: nil
                )
                #expect(omittedPolicyCustom.command.args.contains("openai/gpt-4.1"))

                // R11: Invalid effort & leading '-' model rejected before forkThread is ever invoked.
                await #expect(throws: AgentForkError.self) {
                    try await core.validateFork(
                        sessionID: sessionID,
                        projectPath: worktreeDir.path,
                        locatingWith: vaultSourceInv,
                        inheriting: false,
                        targetProviderID: "openai:c1",
                        modelOptions: .init(policy: .custom, selection: .init(model: "gpt-5.4", effort: "turbo"))
                    )
                }
                await #expect(throws: AgentForkError.self) {
                    try await core.validateFork(
                        sessionID: sessionID,
                        projectPath: worktreeDir.path,
                        locatingWith: vaultSourceInv,
                        inheriting: false,
                        targetProviderID: "openai:c1",
                        modelOptions: .init(policy: .custom, selection: .init(model: "-bad-flag", effort: nil))
                    )
                }
                // R13: Source marked `openai` in a manual/non-default config root:
                // - `targetProviderID == nil` reports no side effects and never triggers cross-root copy.
                // - resolved `targetProviderID == "openai"` reports side effects, validates with 0 copies, and copies once on commandForFork.
                let manualOfficialInv = AgentResumeInvocation(
                    executable: "/opt/homebrew/bin/codex",
                    arguments: [],
                    configurationRoots: ["CODEX_HOME": cleanAPI.path],
                    providerID: "openai",
                    modelSelection: .init(model: "gpt-5.4", effort: "high")
                )
                #expect(await core.forkHasSideEffects(for: nil, inheriting: false) == false)
                let manualNilTarget = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: worktreeDir.path,
                    targetProviderID: nil,
                    locatingWith: manualOfficialInv,
                    modelOptions: .init(policy: .custom, selection: .init(model: "o3", effort: "high"))
                )
                #expect(manualNilTarget.createdSession == nil)
                #expect(forkCalls.value == 0)

                #expect(await core.forkHasSideEffects(for: "openai", inheriting: false) == true)
                try await core.validateFork(
                    sessionID: sessionID,
                    projectPath: projectDir.path,
                    locatingWith: manualOfficialInv,
                    inheriting: false,
                    targetProviderID: "openai",
                    modelOptions: .init(policy: .custom, selection: .init(model: "o3", effort: "high"))
                )
                #expect(forkCalls.value == 0)
                let manualOfficialTarget = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: worktreeDir.path,
                    targetProviderID: "openai",
                    locatingWith: manualOfficialInv,
                    modelOptions: .init(policy: .custom, selection: .init(model: "o3", effort: "high"))
                )
                #expect(manualOfficialTarget.createdSession?.projectPath == worktreeDir.path)
                #expect(forkCalls.value == 1)
            }

            // R08 + R12: Live subprocess `CodexForkClient.liveValue` tests (large >1.5 MiB reply, scalar result,
            // EOF after dispatch, post-dispatch timeout via TestClock, unsupported `path` with zero target files,
            // plus `Default -> c1` and `c-api -> c1` into worktree directory).
            let fakeCodex = root.appendingPathComponent("fake-codex")
            let generatedID = UUID().uuidString.lowercased()
            let script = #"""
            #!/usr/bin/env python3
            import json, os, sys
            from pathlib import Path
            if len(sys.argv) >= 2 and sys.argv[1] == "resume":
                for forbidden in ("OPENAI_API_KEY", "OPENAI_BASE_URL", "CODEX_API_KEY"):
                    if os.environ.get(forbidden):
                        sys.stderr.write(f"leaked {forbidden}\n")
                        sys.exit(31)
                print(json.dumps({
                    "codex_home": os.environ.get("CODEX_HOME"),
                    "argv": sys.argv[1:],
                }))
                sys.exit(0)
            home = Path(os.environ["CODEX_HOME"])
            mode = (home / "fake_mode").read_text().strip() if (home / "fake_mode").exists() else "large"
            for raw in sys.stdin:
                msg = json.loads(raw)
                method = msg.get("method")
                req_id = msg.get("id")
                if method == "initialize":
                    if not msg.get("params", {}).get("capabilities", {}).get("experimentalApi"):
                        sys.stdout.write(json.dumps({"id": req_id, "error": {"code": -32600, "message": "missing experimentalApi"}}) + "\n")
                        sys.stdout.flush()
                        sys.exit(0)
                    sys.stdout.write(json.dumps({"id": req_id, "result": {"userAgent": "fake"}}) + "\n")
                    sys.stdout.flush()
                elif method == "thread/fork":
                    if mode == "unsupported":
                        sys.stdout.write(json.dumps({"id": req_id, "error": {"code": -32601, "message": "unknown field `path`, expected one of `threadId`"}}) + "\n")
                        sys.stdout.flush()
                        sys.exit(0)
                    if mode == "scalar":
                        sys.stdout.write(json.dumps({"id": req_id, "result": "ok"}) + "\n")
                        sys.stdout.flush()
                        sys.exit(0)
                    if mode == "eof":
                        sys.exit(0)
                    if mode == "timeout":
                        (home / "dispatched").write_text("1")
                        import time
                        time.sleep(60)
                    # Record a realistic target rollout file and emit >1.5 MiB JSON response to verify R08 buffer cap!
                    out_dir = home / "sessions" / "2026" / "12" / "24"
                    out_dir.mkdir(parents=True, exist_ok=True)
                    new_id = (home / "fake_new_id").read_text().strip()
                    (out_dir / f"rollout-{new_id}.jsonl").write_text(json.dumps(msg["params"]) + "\n")
                    big_payload = "x" * (1_600_000)
                    sys.stdout.write(json.dumps({"id": req_id, "result": {"thread": {"id": new_id, "turns": [big_payload]}}}) + "\n")
                    sys.stdout.flush()
            """#
            try Data(script.utf8).write(to: fakeCodex)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCodex.path)

            let defaultHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").resolvingSymlinksInPath().path
            let sourceRollout = root.appendingPathComponent("rollout-\(sessionID).jsonl")
            try Data("{\"type\":\"session_meta\"}\n".utf8).write(to: sourceRollout)

            // 1) >1.5 MiB response + c-api -> c1 into worktree + Default -> c1 matrix with live CodexForkClient!
            try Data("large".utf8).write(to: URL(fileURLWithPath: c1.path).appendingPathComponent("fake_mode"))
            try Data(generatedID.utf8).write(to: URL(fileURLWithPath: c1.path).appendingPathComponent("fake_new_id"))

            let liveSettings = try makeSettingsJSON(CodexSettings(commandPath: fakeCodex.path, autoRun: false, exportTelemetry: false))
            for (sourceHome, sourceProviderID) in [(defaultHome, "openai"), (cleanAPI.path, "openrouter")] {
                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[ProcessRunner.self] = catalogRunner
                    $0[AccountRegistryClient.self] = .backed(by: registry)
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in sourceHome }
                    $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: sourceHome, filePath: sourceRollout.path) }
                    $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                    $0[CodexForkClient.self] = .liveValue
                } operation: {
                    let core = CodexPluginCore(distribution: .codex)
                    try await core.initialize(
                        PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: liveSettings, marketplaceSource: root),
                        host: DummyPluginHost()
                    )
                    let launch = try await core.commandForFork(
                        sessionID: sessionID,
                        projectPath: worktreeDir.path,
                        targetProviderID: "openai:c1",
                        locatingWith: AgentResumeInvocation(
                            executable: fakeCodex.path,
                            arguments: [],
                            configurationRoots: ["CODEX_HOME": sourceHome],
                            providerID: sourceProviderID,
                            modelSelection: .init(model: "gpt-5.4", effort: "high")
                        ),
                        modelOptions: .init(policy: .inheritSource)
                    )
                    #expect(launch.createdSession?.sessionID == generatedID)
                    #expect(launch.command.args.contains("resume"))
                    #expect(launch.command.args.contains(generatedID))
                    #expect(launch.command.args.contains(worktreeDir.path))
                    // R06: recovery command scrubs API keys, sets CODEX_HOME, passes -C, AND locks official model_provider="openai".
                    let recovery = try #require(launch.createdSession?.recoveryCommand)
                    #expect(recovery.contains("env -u OPENAI_API_KEY -u OPENAI_BASE_URL -u CODEX_API_KEY"))
                    #expect(recovery.contains("CODEX_HOME="))
                    #expect(recovery.contains("-C '\(worktreeDir.path)'"))
                    #expect(recovery.contains(#"-c 'model_provider="openai"'"#))

                    let recoveryRun = try await withDependencies {
                        $0.continuousClock = ContinuousClock()
                    } operation: {
                        try await ProcessRunner.liveValue.runWithExactEnvironment(
                            "/bin/sh",
                            ["-c", recovery],
                            [
                                "PATH": "/usr/bin:/bin",
                                "OPENAI_API_KEY": "leaked-key",
                                "OPENAI_BASE_URL": "https://evil.example/v1",
                                "CODEX_API_KEY": "leaked-codex",
                                "CODEX_HOME": "/wrong/codex-home",
                            ],
                            10,
                            65_536,
                            nil
                        )
                    }
                    #expect(recoveryRun.isSuccess)
                    let parsedRecovery = try #require(JSONSerialization.jsonObject(with: recoveryRun.stdout) as? [String: Any])
                    let resolvedC1 = URL(fileURLWithPath: c1.path).resolvingSymlinksInPath().path
                    #expect(parsedRecovery["codex_home"] as? String == resolvedC1)
                    #expect(
                        parsedRecovery["argv"] as? [String]
                            == ["resume", generatedID, "-C", worktreeDir.path, "-c", #"model_provider="openai""#]
                    )
                }
            }

            // 2) Scalar `result` must not crash and must map to `.outcomeUnknown`; EOF after dispatch -> `.outcomeUnknown`.
            for mode in ["scalar", "eof"] {
                let modeHome = root.appendingPathComponent("mode-\(mode)", isDirectory: true)
                try FileManager.default.createDirectory(at: modeHome, withIntermediateDirectories: true)
                try Data(mode.utf8).write(to: modeHome.appendingPathComponent("fake_mode"))
                do {
                    _ = try await withDependencies {
                        $0.continuousClock = ContinuousClock()
                    } operation: {
                        try await CodexForkClient.liveValue.forkThread(.init(
                            command: fakeCodex.path,
                            targetConfigRoot: modeHome.path,
                            sourceSessionID: sessionID,
                            sourceRolloutPath: sourceRollout.path,
                            projectPath: projectDir.path
                        ))
                    }
                    Issue.record("Expected outcomeUnknown for mode \(mode)")
                } catch let error as CodexCrossAccountForkError {
                    if case .outcomeUnknown = error {
                        // expected
                    } else {
                        Issue.record("Expected outcomeUnknown for \(mode), got \(error)")
                    }
                }
            }

            // 3) Post-dispatch timeout maps to `.outcomeUnknown` cleanly using TestClock.
            let timeoutHome = root.appendingPathComponent("timeout-home", isDirectory: true)
            try FileManager.default.createDirectory(at: timeoutHome, withIntermediateDirectories: true)
            try Data("timeout".utf8).write(to: timeoutHome.appendingPathComponent("fake_mode"))
            let testClock = TestClock()
            let timeoutTask = Task {
                try await withDependencies {
                    $0.continuousClock = testClock
                } operation: {
                    try await CodexForkClient.liveValue.forkThread(.init(
                        command: fakeCodex.path,
                        targetConfigRoot: timeoutHome.path,
                        sourceSessionID: sessionID,
                        sourceRolloutPath: sourceRollout.path,
                        projectPath: projectDir.path
                    ))
                }
            }
            let dispatchedMarker = timeoutHome.appendingPathComponent("dispatched")
            for _ in 0..<200 {
                if FileManager.default.fileExists(atPath: dispatchedMarker.path) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: dispatchedMarker.path))
            await testClock.advance(by: .seconds(31))
            do {
                _ = try await timeoutTask.value
                Issue.record("Expected timeout outcomeUnknown")
            } catch let error as CodexCrossAccountForkError {
                if case .outcomeUnknown = error {
                    // expected
                } else {
                    Issue.record("Expected outcomeUnknown after post-dispatch timeout, got \(error)")
                }
            }

            // 4) Older Codex rejecting `thread/fork.path` maps to `.unsupportedExperimentalFork` with zero target files created.
            let unsupportedHome = root.appendingPathComponent("unsupported-home", isDirectory: true)
            try FileManager.default.createDirectory(at: unsupportedHome, withIntermediateDirectories: true)
            try Data("unsupported".utf8).write(to: unsupportedHome.appendingPathComponent("fake_mode"))
            do {
                _ = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                } operation: {
                    try await CodexForkClient.liveValue.forkThread(.init(
                        command: fakeCodex.path,
                        targetConfigRoot: unsupportedHome.path,
                        sourceSessionID: sessionID,
                        sourceRolloutPath: sourceRollout.path,
                        projectPath: projectDir.path
                    ))
                }
                Issue.record("Expected unsupportedExperimentalFork")
            } catch let error as CodexCrossAccountForkError {
                if case .unsupportedExperimentalFork = error {
                    // expected
                } else {
                    Issue.record("Expected unsupportedExperimentalFork, got \(error)")
                }
            }
            #expect(!FileManager.default.fileExists(atPath: unsupportedHome.appendingPathComponent("sessions").path))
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

        @Test("Codex 0.180+ paginated rollouts clone natively with item_completed UI items, timing, and lineage preserved")
        func paginatedRolloutMaterializerHandlesMultiLevelLineageErrorsAndLiveCodex() async throws {
            let root = try makeTempDir("cx-codex-paginated-fork")
            defer { try? FileManager.default.removeItem(at: root) }
            let src = root.appendingPathComponent("src", isDirectory: true)
            let dst = root.appendingPathComponent("dst", isDirectory: true)
            let dstLive = root.appendingPathComponent("dst-live", isDirectory: true)
            let srcSessions = src.appendingPathComponent("sessions/2026/12/25", isDirectory: true)
            let srcArchived = src.appendingPathComponent("archived_sessions/2026/12/24", isDirectory: true)
            try FileManager.default.createDirectory(at: srcSessions, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: srcArchived, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstLive, withIntermediateDirectories: true)

            func writeJSONL(_ records: [[String: Any]], to url: URL, trailingRaw: String = "") throws {
                var text = try records.map { rec in
                    let data = try JSONSerialization.data(withJSONObject: rec, options: [.sortedKeys])
                    return try #require(String(bytes: data, encoding: .utf8))
                }.joined(separator: "\n") + "\n"
                text += trailingRaw
                try Data(text.utf8).write(to: url)
            }

            // 1. Legacy rollout returns nil (zero overhead; uses existing legacy thread/fork path).
            let legacyID = UUID().uuidString.lowercased()
            let legacyURL = srcSessions.appendingPathComponent("rollout-2026-12-25T10-00-00-\(legacyID).jsonl")
            try writeJSONL([
                ["timestamp": "2026-12-25T10:00:00.000Z", "type": "session_meta", "payload": ["id": legacyID, "cwd": root.path, "history_mode": "legacy"]],
                ["timestamp": "2026-12-25T10:00:01.000Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "legacy"]]]],
            ], to: legacyURL)
            let legacyReq = CodexForkRequest(
                command: "/usr/bin/true",
                targetConfigRoot: dst.path,
                sourceConfigRoot: src.path,
                sourceSessionID: legacyID,
                sourceRolloutPath: legacyURL.path,
                projectPath: root.path,
                model: nil,
                effort: nil
            )
            #expect(try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: legacyReq) == nil)

            // 2. Three-level Codex 0.180+ paginated delta chain using real `item_completed` TurnItems,
            //    `response_item` model context, turn timing (`completed_at`/`duration_ms`), stale
            //    `thread_settings_applied`, embedded `session_meta`, `creator_*` fields, and trailing EOF fragment:
            //    A (archived_sessions, ordinals 0..8) -> B (sessions, bound=7, ordinals 7..12)
            //    -> C (sessions, bound=11, ordinals 11..16 + partial EOF line).
            let idA = "01a29d8c-0000-70f0-a00e-00000000000a"
            let idB = "01a29d8c-0000-70f0-a00e-00000000000b"
            let idC = "01a29d8c-0000-70f0-a00e-00000000000c"
            let urlA = srcArchived.appendingPathComponent("rollout-2026-12-24T10-00-00-\(idA).jsonl")
            let urlB = srcSessions.appendingPathComponent("rollout-2026-12-25T10-00-00-\(idB).jsonl")
            let urlC = srcSessions.appendingPathComponent("rollout-2026-12-25T10-01-00-\(idC).jsonl")

            try writeJSONL([
                ["ordinal": 0, "timestamp": "2026-12-24T10:00:00.000Z", "type": "session_meta", "payload": ["id": idA, "session_id": idA, "timestamp": "2026-12-24T10:00:00.000Z", "cwd": root.path, "originator": "codex_cli_rs", "cli_version": "0.180.1", "source": "cli", "model_provider": "openai", "history_mode": "paginated", "creator_user_id": "src-user", "creator_account_id": "src-acct"]],
                ["ordinal": 1, "timestamp": "2026-12-24T10:00:01.000Z", "type": "event_msg", "payload": ["type": "task_started", "turn_id": "ta", "model_context_window": NSNull(), "collaboration_mode_kind": "default"]],
                ["ordinal": 2, "timestamp": "2026-12-24T10:00:01.200Z", "type": "event_msg", "payload": ["type": "item_completed", "thread_id": idA, "turn_id": "ta", "item": ["type": "UserMessage", "id": "item-a1", "content": [["type": "text", "text": "MSG_FROM_A", "text_elements": []]]], "completed_at_ms": 1_798_106_401_200]],
                ["ordinal": 3, "timestamp": "2026-12-24T10:00:01.300Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "MSG_FROM_A"]]]],
                ["ordinal": 4, "timestamp": "2026-12-24T10:00:02.000Z", "type": "event_msg", "payload": ["type": "item_completed", "thread_id": idA, "turn_id": "ta", "item": ["type": "AgentMessage", "id": "item-a2", "content": [["type": "Text", "text": "REPLY_FROM_A"]]], "completed_at_ms": 1_798_106_402_000]],
                ["ordinal": 5, "timestamp": "2026-12-24T10:00:02.100Z", "type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "REPLY_FROM_A"]]]],
                ["ordinal": 6, "timestamp": "2026-12-24T10:01:30.000Z", "type": "event_msg", "payload": ["type": "task_complete", "turn_id": "ta", "completed_at": 1_798_106_490, "duration_ms": 89_000, "last_agent_message": "REPLY_FROM_A"]],
                ["ordinal": 7, "timestamp": "2026-12-24T10:05:00.000Z", "type": "event_msg", "payload": ["type": "item_completed", "thread_id": idA, "turn_id": "ta2", "item": ["type": "UserMessage", "id": "item-a3", "content": [["type": "text", "text": "EXCLUDED_A_POST_FORK", "text_elements": []]]], "completed_at_ms": 1_798_106_700_000]],
            ], to: urlA)

            try writeJSONL([
                ["ordinal": 7, "timestamp": "2026-12-25T10:00:00.000Z", "type": "session_meta", "payload": ["id": idB, "session_id": idB, "forked_from_id": idA, "forked_from_ordinal_exclusive": 7, "timestamp": "2026-12-25T10:00:00.000Z", "cwd": root.path, "originator": "codex_cli_rs", "cli_version": "0.180.1", "source": "cli", "model_provider": "openai", "history_mode": "paginated"]],
                ["ordinal": 8, "timestamp": "2026-12-25T10:00:00.500Z", "type": "event_msg", "payload": ["type": "task_started", "turn_id": "tb", "model_context_window": NSNull(), "collaboration_mode_kind": "default"]],
                ["ordinal": 9, "timestamp": "2026-12-25T10:00:01.000Z", "type": "event_msg", "payload": ["type": "item_completed", "thread_id": idB, "turn_id": "tb", "item": ["type": "Reasoning", "id": "item-b1", "summary_text": ["REASON_FROM_B"], "raw_content": []], "completed_at_ms": 1_798_192_801_000]],
                ["ordinal": 10, "timestamp": "2026-12-25T10:00:02.000Z", "type": "event_msg", "payload": ["type": "task_complete", "turn_id": "tb", "completed_at": 1_798_192_802, "duration_ms": 1_500, "last_agent_message": ""]],
                ["ordinal": 11, "timestamp": "2026-12-25T10:05:00.000Z", "type": "event_msg", "payload": ["type": "item_completed", "thread_id": idB, "turn_id": "tb2", "item": ["type": "UserMessage", "id": "item-b2", "content": [["type": "text", "text": "EXCLUDED_B_POST_FORK", "text_elements": []]]], "completed_at_ms": 1_798_193_100_000]],
            ], to: urlB)

            try writeJSONL([
                ["ordinal": 11, "timestamp": "2026-12-25T10:01:00.000Z", "type": "session_meta", "payload": ["id": idC, "session_id": idC, "forked_from_id": idB, "forked_from_ordinal_exclusive": 11, "timestamp": "2026-12-25T10:01:00.000Z", "cwd": root.path, "originator": "codex_cli_rs", "cli_version": "0.180.1", "source": "cli", "model_provider": "openai", "history_mode": "paginated", "creator_user_id": "src-user", "creator_account_id": "src-acct"]],
                ["ordinal": 12, "timestamp": "2026-12-25T10:01:00.500Z", "type": "event_msg", "payload": ["type": "thread_settings_applied", "thread_id": idC, "thread_settings": ["model": "stale-source-model", "model_provider_id": "stale_provider"]]],
                ["ordinal": 13, "timestamp": "2026-12-25T10:01:01.000Z", "type": "event_msg", "payload": ["type": "task_started", "turn_id": "tc", "model_context_window": NSNull(), "collaboration_mode_kind": "default"]],
                ["ordinal": 14, "timestamp": "2026-12-25T10:01:01.200Z", "type": "event_msg", "payload": ["type": "item_completed", "thread_id": idC, "turn_id": "tc", "item": ["type": "UserMessage", "id": "item-c1", "content": [["type": "text", "text": "MSG_FROM_C", "text_elements": []]]], "completed_at_ms": 1_798_192_861_200]],
                ["ordinal": 15, "timestamp": "2026-12-25T10:01:01.300Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "MSG_FROM_C"]]]],
                ["ordinal": 16, "timestamp": "2026-12-25T10:01:05.000Z", "type": "event_msg", "payload": ["type": "task_complete", "turn_id": "tc", "completed_at": 1_798_192_865, "duration_ms": 4_000, "last_agent_message": ""]],
            ], to: urlC, trailingRaw: "{\"ordinal\":17,\"type\":\"partial-unflushed")

            try CodexPaginatedRolloutMaterializer.validatePreflight(
                rolloutPath: urlC.path,
                sourceSessionID: idC,
                sourceConfigRoot: src.path,
                targetConfigRoot: dst.path
            )
            let cloneReq = CodexForkRequest(
                command: "/usr/bin/true",
                targetConfigRoot: dst.path,
                sourceConfigRoot: src.path,
                sourceSessionID: idC,
                sourceRolloutPath: urlC.path,
                projectPath: root.path,
                model: nil,
                effort: "max"
            )
            let maybeCloned = try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: cloneReq)
            let cloned = try #require(maybeCloned)
            #expect(UUID(uuidString: cloned.sessionID) != nil)
            #expect(cloned.sessionID != idC)
            #expect(cloned.filePath.hasPrefix(dst.resolvingSymlinksInPath().path + "/sessions/"))
            let clonedText = try String(contentsOfFile: cloned.filePath, encoding: .utf8)
            let lines = clonedText.split(separator: "\n").map(String.init)
            // 1 session_meta + 6 from A + 3 from B + 4 from C (stale thread_settings_applied stripped) = 14 lines
            #expect(lines.count == 14)
            for (idx, line) in lines.enumerated() {
                let obj = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
                #expect((obj["ordinal"] as? NSNumber)?.intValue == idx)
                if idx == 0 {
                    #expect(obj["type"] as? String == "session_meta")
                    let p = try #require(obj["payload"] as? [String: Any])
                    #expect(p["id"] as? String == cloned.sessionID)
                    #expect(p["session_id"] as? String == cloned.sessionID)
                    #expect(p["forked_from_id"] as? String == idC)
                    #expect(p["history_mode"] as? String == "paginated")
                    #expect(p["model_provider"] as? String == "openai")
                    #expect(p["forked_from_ordinal_exclusive"] == nil)
                    #expect(p["creator_user_id"] == nil)
                    #expect(p["creator_account_id"] == nil)
                } else {
                    #expect(obj["type"] as? String != "session_meta")
                    if obj["type"] as? String == "event_msg", let p = obj["payload"] as? [String: Any] {
                        #expect(p["type"] as? String != "thread_settings_applied")
                        if let tid = p["thread_id"] as? String {
                            #expect(tid == cloned.sessionID)
                        }
                    }
                }
            }
            #expect(clonedText.contains("MSG_FROM_A"))
            #expect(clonedText.contains("REPLY_FROM_A"))
            #expect(clonedText.contains("REASON_FROM_B"))
            #expect(clonedText.contains("MSG_FROM_C"))
            #expect(!clonedText.contains("EXCLUDED_A_POST_FORK"))
            #expect(!clonedText.contains("EXCLUDED_B_POST_FORK"))
            #expect(!clonedText.contains("stale-source-model"))

            // 3. Preflight rejects missing ancestor, compressed (.jsonl.zst) ancestor,
            //    mismatched session_meta ID, and symlink-escaped target sessions directory.
            let missingParentID = "01a29d8c-0000-70f0-a00e-ffffffffffff"
            let orphanID = "01a29d8c-0000-70f0-a00e-eeeeeeeeeeee"
            let orphanURL = srcSessions.appendingPathComponent("rollout-2026-12-25T10-02-00-\(orphanID).jsonl")
            try writeJSONL([
                ["ordinal": 2, "timestamp": "2026-12-25T10:02:00.000Z", "type": "session_meta", "payload": ["id": orphanID, "forked_from_id": missingParentID, "forked_from_ordinal_exclusive": 2, "history_mode": "paginated"]],
            ], to: orphanURL)
            #expect(throws: CodexCrossAccountForkError.self) {
                try CodexPaginatedRolloutMaterializer.validatePreflight(
                    rolloutPath: orphanURL.path,
                    sourceSessionID: orphanID,
                    sourceConfigRoot: src.path,
                    targetConfigRoot: dst.path
                )
            }
            // Compressed .jsonl.zst ancestor gives an explicit error instead of silent fallback.
            let zstParentURL = srcArchived.appendingPathComponent("rollout-2026-12-24T09-00-00-\(missingParentID).jsonl.zst")
            try Data("zst-placeholder".utf8).write(to: zstParentURL)
            do {
                try CodexPaginatedRolloutMaterializer.validatePreflight(
                    rolloutPath: orphanURL.path,
                    sourceSessionID: orphanID,
                    sourceConfigRoot: src.path,
                    targetConfigRoot: dst.path
                )
                Issue.record("Expected compressed ancestor preflight to fail")
            } catch let CodexCrossAccountForkError.rpcFailed(_, message) {
                #expect(message.contains(".jsonl.zst"))
            }
            // Mismatched leaf session_meta ID fails preflight.
            #expect(throws: CodexCrossAccountForkError.self) {
                try CodexPaginatedRolloutMaterializer.validatePreflight(
                    rolloutPath: urlC.path,
                    sourceSessionID: idA,
                    sourceConfigRoot: src.path,
                    targetConfigRoot: dst.path
                )
            }
            // Symlinked target sessions pointing back into source root fails preflight.
            let evilDst = root.appendingPathComponent("dst-evil", isDirectory: true)
            try FileManager.default.createDirectory(at: evilDst, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: evilDst.appendingPathComponent("sessions"),
                withDestinationURL: src.appendingPathComponent("sessions")
            )
            #expect(throws: CodexCrossAccountForkError.self) {
                try CodexPaginatedRolloutMaterializer.validatePreflight(
                    rolloutPath: urlC.path,
                    sourceSessionID: idC,
                    sourceConfigRoot: src.path,
                    targetConfigRoot: evilDst.path
                )
            }

            // R01: Ancestor filename matching forked_from_id whose session_meta belongs to
            //      another UUID (or has conflicting id/session_id) fails preflight & clone.
            let spoofedRoot = root.appendingPathComponent("src-spoofed", isDirectory: true)
            let spoofedSessions = spoofedRoot.appendingPathComponent("sessions/2026/12/25", isDirectory: true)
            try FileManager.default.createDirectory(at: spoofedSessions, withIntermediateDirectories: true)
            let spoofedParentID = "01a29d8c-0000-70f0-a00e-111111111111"
            let foreignID = "01a29d8c-0000-70f0-a00e-222222222222"
            let spoofedChildID = "01a29d8c-0000-70f0-a00e-333333333333"
            let spoofedParentURL = spoofedSessions.appendingPathComponent("rollout-2026-12-25T10-00-00-\(spoofedParentID).jsonl")
            let spoofedChildURL = spoofedSessions.appendingPathComponent("rollout-2026-12-25T10-01-00-\(spoofedChildID).jsonl")
            try writeJSONL([
                ["ordinal": 0, "timestamp": "2026-12-25T10:00:00.000Z", "type": "session_meta", "payload": ["id": foreignID, "session_id": foreignID, "history_mode": "paginated"]],
                ["ordinal": 1, "timestamp": "2026-12-25T10:00:01.000Z", "type": "event_msg", "payload": ["type": "item_completed", "thread_id": foreignID, "turn_id": "t1", "item": ["type": "UserMessage", "id": "u1", "content": [["type": "text", "text": "FOREIGN_SECRET", "text_elements": []]]]]],
            ], to: spoofedParentURL)
            try writeJSONL([
                ["ordinal": 2, "timestamp": "2026-12-25T10:01:00.000Z", "type": "session_meta", "payload": ["id": spoofedChildID, "session_id": spoofedChildID, "forked_from_id": spoofedParentID, "forked_from_ordinal_exclusive": 2, "history_mode": "paginated"]],
            ], to: spoofedChildURL)
            #expect(throws: CodexCrossAccountForkError.self) {
                try CodexPaginatedRolloutMaterializer.validatePreflight(
                    rolloutPath: spoofedChildURL.path,
                    sourceSessionID: spoofedChildID,
                    sourceConfigRoot: spoofedRoot.path,
                    targetConfigRoot: dst.path
                )
            }
            #expect(throws: CodexCrossAccountForkError.self) {
                _ = try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                    command: "/usr/bin/true",
                    targetConfigRoot: dst.path,
                    sourceConfigRoot: spoofedRoot.path,
                    sourceSessionID: spoofedChildID,
                    sourceRolloutPath: spoofedChildURL.path,
                    projectPath: root.path,
                    model: nil,
                    effort: nil
                ))
            }

            // R01b: Ancestor with conflicting id vs session_id fails preflight.
            let conflictParentID = "01a29d8c-0000-70f0-a00e-121212121212"
            let conflictChildID = "01a29d8c-0000-70f0-a00e-343434343434"
            let conflictParentURL = spoofedSessions.appendingPathComponent("rollout-2026-12-25T10-00-30-\(conflictParentID).jsonl")
            let conflictChildURL = spoofedSessions.appendingPathComponent("rollout-2026-12-25T10-01-30-\(conflictChildID).jsonl")
            try writeJSONL([
                ["ordinal": 0, "timestamp": "2026-12-25T10:00:30.000Z", "type": "session_meta", "payload": ["id": conflictParentID, "session_id": foreignID, "history_mode": "paginated"]],
            ], to: conflictParentURL)
            try writeJSONL([
                ["ordinal": 1, "timestamp": "2026-12-25T10:01:30.000Z", "type": "session_meta", "payload": ["id": conflictChildID, "session_id": conflictChildID, "forked_from_id": conflictParentID, "forked_from_ordinal_exclusive": 1, "history_mode": "paginated"]],
            ], to: conflictChildURL)
            #expect(throws: CodexCrossAccountForkError.self) {
                try CodexPaginatedRolloutMaterializer.validatePreflight(
                    rolloutPath: conflictChildURL.path,
                    sourceSessionID: conflictChildID,
                    sourceConfigRoot: spoofedRoot.path,
                    targetConfigRoot: dst.path
                )
            }

            // R02: Invalid forked_from_ordinal_exclusive or missing ancestor ordinal fails explicitly.
            let invalidBoundID = "01a29d8c-0000-70f0-a00e-444444444444"
            let invalidBoundURL = spoofedSessions.appendingPathComponent("rollout-2026-12-25T10-02-00-\(invalidBoundID).jsonl")
            try writeJSONL([
                ["ordinal": 2, "timestamp": "2026-12-25T10:02:00.000Z", "type": "session_meta", "payload": ["id": invalidBoundID, "session_id": invalidBoundID, "forked_from_id": idA, "forked_from_ordinal_exclusive": "bad-bound", "history_mode": "paginated"]],
            ], to: invalidBoundURL)
            #expect(throws: CodexCrossAccountForkError.self) {
                try CodexPaginatedRolloutMaterializer.validatePreflight(
                    rolloutPath: invalidBoundURL.path,
                    sourceSessionID: invalidBoundID,
                    sourceConfigRoot: src.path,
                    targetConfigRoot: dst.path
                )
            }
            let gapParentID = "01a29d8c-0000-70f0-a00e-555555555555"
            let gapChildID = "01a29d8c-0000-70f0-a00e-666666666666"
            let gapParentURL = spoofedSessions.appendingPathComponent("rollout-2026-12-25T10-03-00-\(gapParentID).jsonl")
            let gapChildURL = spoofedSessions.appendingPathComponent("rollout-2026-12-25T10-04-00-\(gapChildID).jsonl")
            try writeJSONL([
                ["ordinal": 0, "timestamp": "2026-12-25T10:03:00.000Z", "type": "session_meta", "payload": ["id": gapParentID, "session_id": gapParentID, "history_mode": "paginated"]],
                ["ordinal": 1, "timestamp": "2026-12-25T10:03:01.000Z", "type": "event_msg", "payload": ["type": "task_started", "turn_id": "tg"]],
                // Missing ordinal 2!
                ["ordinal": 3, "timestamp": "2026-12-25T10:03:03.000Z", "type": "event_msg", "payload": ["type": "task_complete", "turn_id": "tg"]],
            ], to: gapParentURL)
            try writeJSONL([
                ["ordinal": 4, "timestamp": "2026-12-25T10:04:00.000Z", "type": "session_meta", "payload": ["id": gapChildID, "session_id": gapChildID, "forked_from_id": gapParentID, "forked_from_ordinal_exclusive": 4, "history_mode": "paginated"]],
            ], to: gapChildURL)
            #expect(throws: CodexCrossAccountForkError.self) {
                _ = try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                    command: "/usr/bin/true",
                    targetConfigRoot: dst.path,
                    sourceConfigRoot: spoofedRoot.path,
                    sourceSessionID: gapChildID,
                    sourceRolloutPath: gapChildURL.path,
                    projectPath: root.path,
                    model: nil,
                    effort: nil
                ))
            }
            // R02b: Truncated ancestor ending before required boundary fails explicitly.
            let truncParentID = "01a29d8c-0000-70f0-a00e-777777777777"
            let truncChildID = "01a29d8c-0000-70f0-a00e-888888888888"
            let truncParentURL = spoofedSessions.appendingPathComponent("rollout-2026-12-25T10-05-00-\(truncParentID).jsonl")
            let truncChildURL = spoofedSessions.appendingPathComponent("rollout-2026-12-25T10-06-00-\(truncChildID).jsonl")
            try writeJSONL([
                ["ordinal": 0, "timestamp": "2026-12-25T10:05:00.000Z", "type": "session_meta", "payload": ["id": truncParentID, "session_id": truncParentID, "history_mode": "paginated"]],
                ["ordinal": 1, "timestamp": "2026-12-25T10:05:01.000Z", "type": "event_msg", "payload": ["type": "task_started", "turn_id": "tt"]],
            ], to: truncParentURL, trailingRaw: "{\"ordinal\":2,\"type\":\"truncated-before-bound")
            try writeJSONL([
                ["ordinal": 3, "timestamp": "2026-12-25T10:06:00.000Z", "type": "session_meta", "payload": ["id": truncChildID, "session_id": truncChildID, "forked_from_id": truncParentID, "forked_from_ordinal_exclusive": 3, "history_mode": "paginated"]],
            ], to: truncChildURL)
            #expect(throws: CodexCrossAccountForkError.self) {
                _ = try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                    command: "/usr/bin/true",
                    targetConfigRoot: dst.path,
                    sourceConfigRoot: spoofedRoot.path,
                    sourceSessionID: truncChildID,
                    sourceRolloutPath: truncChildURL.path,
                    projectPath: root.path,
                    model: nil,
                    effort: nil
                ))
            }
            // R02c: Missing internal ordinal inside leaf segment (deleting ordinal 14) fails explicitly,
            //       while trailing unflushed EOF line on complete leaf (urlC above) remains tolerated.
            let leafGapID = "01a29d8c-0000-70f0-a00e-919191919191"
            let leafGapURL = srcSessions.appendingPathComponent("rollout-2026-12-25T10-07-00-\(leafGapID).jsonl")
            try writeJSONL([
                ["ordinal": 11, "timestamp": "2026-12-25T10-07:00.000Z", "type": "session_meta", "payload": ["id": leafGapID, "session_id": leafGapID, "forked_from_id": idB, "forked_from_ordinal_exclusive": 11, "history_mode": "paginated"]],
                ["ordinal": 12, "timestamp": "2026-12-25T10-07:00.500Z", "type": "event_msg", "payload": ["type": "thread_settings_applied", "thread_id": leafGapID, "thread_settings": [:]]],
                ["ordinal": 13, "timestamp": "2026-12-25T10-07:01.000Z", "type": "event_msg", "payload": ["type": "task_started", "turn_id": "tc"]],
                // Missing ordinal 14 (item_completed)!
                ["ordinal": 15, "timestamp": "2026-12-25T10-07:01.300Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "ORPHAN_RESPONSE"]]]],
                ["ordinal": 16, "timestamp": "2026-12-25T10-07:05.000Z", "type": "event_msg", "payload": ["type": "task_complete", "turn_id": "tc", "completed_at": 1_798_192_865, "duration_ms": 4_000, "last_agent_message": ""]],
            ], to: leafGapURL)
            #expect(throws: CodexCrossAccountForkError.self) {
                _ = try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                    command: "/usr/bin/true",
                    targetConfigRoot: dst.path,
                    sourceConfigRoot: src.path,
                    sourceSessionID: leafGapID,
                    sourceRolloutPath: leafGapURL.path,
                    projectPath: root.path,
                    model: nil,
                    effort: nil
                ))
            }
            // R02d: Header ordinal vs forked_from_ordinal_exclusive mismatch on an ancestor
            //       (e.g. B has header ordinal 7 with bound 8, which would leak EXCLUDED_A_POST_FORK)
            //       and non-zero root header ordinal fail in both preflight and clone.
            let mismatchMidID = "01a29d8c-0000-70f0-a00e-929292929292"
            let mismatchLeafID = "01a29d8c-0000-70f0-a00e-929292929293"
            let mismatchMidURL = srcSessions.appendingPathComponent("rollout-2026-12-25T10-08-00-\(mismatchMidID).jsonl")
            let mismatchLeafURL = srcSessions.appendingPathComponent("rollout-2026-12-25T10-08-30-\(mismatchLeafID).jsonl")
            try writeJSONL([
                ["ordinal": 7, "timestamp": "2026-12-25T10-08:00.000Z", "type": "session_meta", "payload": ["id": mismatchMidID, "session_id": mismatchMidID, "forked_from_id": idA, "forked_from_ordinal_exclusive": 8, "history_mode": "paginated"]],
                ["ordinal": 8, "timestamp": "2026-12-25T10-08:01.000Z", "type": "event_msg", "payload": ["type": "task_started", "turn_id": "tm"]],
            ], to: mismatchMidURL)
            try writeJSONL([
                ["ordinal": 9, "timestamp": "2026-12-25T10-08:30.000Z", "type": "session_meta", "payload": ["id": mismatchLeafID, "session_id": mismatchLeafID, "forked_from_id": mismatchMidID, "forked_from_ordinal_exclusive": 9, "history_mode": "paginated"]],
                ["ordinal": 10, "timestamp": "2026-12-25T10-08:31.000Z", "type": "event_msg", "payload": ["type": "task_started", "turn_id": "tml"]],
            ], to: mismatchLeafURL)
            #expect(throws: CodexCrossAccountForkError.self) {
                try CodexPaginatedRolloutMaterializer.validatePreflight(
                    rolloutPath: mismatchLeafURL.path,
                    sourceSessionID: mismatchLeafID,
                    sourceConfigRoot: src.path,
                    targetConfigRoot: dst.path
                )
            }
            #expect(throws: CodexCrossAccountForkError.self) {
                _ = try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                    command: "/usr/bin/true",
                    targetConfigRoot: dst.path,
                    sourceConfigRoot: src.path,
                    sourceSessionID: mismatchLeafID,
                    sourceRolloutPath: mismatchLeafURL.path,
                    projectPath: root.path,
                    model: nil,
                    effort: nil
                ))
            }
            let nonZeroRootID = "01a29d8c-0000-70f0-a00e-939393939393"
            let nonZeroRootURL = srcSessions.appendingPathComponent("rollout-2026-12-25T10-09-00-\(nonZeroRootID).jsonl")
            try writeJSONL([
                ["ordinal": 1, "timestamp": "2026-12-25T10-09:00.000Z", "type": "session_meta", "payload": ["id": nonZeroRootID, "session_id": nonZeroRootID, "history_mode": "paginated"]],
                ["ordinal": 2, "timestamp": "2026-12-25T10-09:01.000Z", "type": "event_msg", "payload": ["type": "task_started", "turn_id": "tn"]],
            ], to: nonZeroRootURL)
            #expect(throws: CodexCrossAccountForkError.self) {
                try CodexPaginatedRolloutMaterializer.validatePreflight(
                    rolloutPath: nonZeroRootURL.path,
                    sourceSessionID: nonZeroRootID,
                    sourceConfigRoot: src.path,
                    targetConfigRoot: dst.path
                )
            }
            // R02e: Preserved valid truncated-into-earlier-ancestor fork (C forks from B at ordinal 5 inside A).
            let earlierCutID = "01a29d8c-0000-70f0-a00e-949494949494"
            let earlierCutURL = srcSessions.appendingPathComponent("rollout-2026-12-25T10-09-30-\(earlierCutID).jsonl")
            try writeJSONL([
                ["ordinal": 5, "timestamp": "2026-12-25T10-09:30.000Z", "type": "session_meta", "payload": ["id": earlierCutID, "session_id": earlierCutID, "forked_from_id": idB, "forked_from_ordinal_exclusive": 5, "history_mode": "paginated"]],
                ["ordinal": 6, "timestamp": "2026-12-25T10-09:31.000Z", "type": "event_msg", "payload": ["type": "item_completed", "thread_id": earlierCutID, "turn_id": "te", "item": ["type": "UserMessage", "id": "item-e1", "content": [["type": "text", "text": "MSG_FROM_EARLIER_CUT", "text_elements": []]]]]],
            ], to: earlierCutURL)
            let earlierDst = root.appendingPathComponent("dst-earlier-cut", isDirectory: true)
            try FileManager.default.createDirectory(at: earlierDst, withIntermediateDirectories: true)
            let earlierCloned = try #require(try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                command: "/usr/bin/true",
                targetConfigRoot: earlierDst.path,
                sourceConfigRoot: src.path,
                sourceSessionID: earlierCutID,
                sourceRolloutPath: earlierCutURL.path,
                projectPath: root.path,
                model: nil,
                effort: nil
            )))
            let earlierText = try String(contentsOfFile: earlierCloned.filePath, encoding: .utf8)
            #expect(earlierText.contains("MSG_FROM_A"))
            #expect(earlierText.contains("REPLY_FROM_A"))
            #expect(earlierText.contains("MSG_FROM_EARLIER_CUT"))
            #expect(!earlierText.contains("REASON_FROM_B"))
            #expect(!earlierText.contains("EXCLUDED_A_POST_FORK"))

            // R03: Symlinked intermediate year directory under target sessions fails in
            //      read-only validatePreflight (before Worktree creation) AND in clone.
            let evilNestedDst = root.appendingPathComponent("dst-evil-nested", isDirectory: true)
            let evilNestedSessions = evilNestedDst.appendingPathComponent("sessions", isDirectory: true)
            let decoyYearTarget = root.appendingPathComponent("decoy-outside-year", isDirectory: true)
            try FileManager.default.createDirectory(at: evilNestedSessions, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: decoyYearTarget, withIntermediateDirectories: true)
            let currentYear = String(format: "%04d", Calendar.current.component(.year, from: Date()))
            try FileManager.default.createSymbolicLink(
                at: evilNestedSessions.appendingPathComponent(currentYear),
                withDestinationURL: decoyYearTarget
            )
            #expect(throws: CodexCrossAccountForkError.self) {
                try CodexPaginatedRolloutMaterializer.validatePreflight(
                    rolloutPath: urlC.path,
                    sourceSessionID: idC,
                    sourceConfigRoot: src.path,
                    targetConfigRoot: evilNestedDst.path
                )
            }
            #expect(throws: CodexCrossAccountForkError.self) {
                _ = try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                    command: "/usr/bin/true",
                    targetConfigRoot: evilNestedDst.path,
                    sourceConfigRoot: src.path,
                    sourceSessionID: idC,
                    sourceRolloutPath: urlC.path,
                    projectPath: root.path,
                    model: nil,
                    effort: nil
                ))
            }
            #expect((try? FileManager.default.contentsOfDirectory(atPath: decoyYearTarget.path))?.isEmpty == true)

            // 4. Corrupted middle JSON line fails explicitly (never silently drops history).
            let corruptID = "01a29d8c-0000-70f0-a00e-dddddddddddd"
            let corruptURL = srcSessions.appendingPathComponent("rollout-2026-12-25T10-03-00-\(corruptID).jsonl")
            let corruptHeaderData = try JSONSerialization.data(withJSONObject: [
                "ordinal": 0, "timestamp": "2026-12-25T10:03:00.000Z", "type": "session_meta",
                "payload": ["id": corruptID, "history_mode": "paginated"],
            ])
            let corruptHeader = try #require(String(bytes: corruptHeaderData, encoding: .utf8))
            try Data("\(corruptHeader)\n{corrupt-middle-line\n{\"ordinal\":2,\"type\":\"event_msg\",\"payload\":{}}\n".utf8).write(to: corruptURL)
            #expect(throws: CodexCrossAccountForkError.self) {
                _ = try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                    command: "/usr/bin/true",
                    targetConfigRoot: dst.path,
                    sourceConfigRoot: src.path,
                    sourceSessionID: corruptID,
                    sourceRolloutPath: corruptURL.path,
                    projectPath: root.path,
                    model: nil,
                    effort: nil
                ))
            }

            // 4b (R04): External rollout image blobs (@codex-rollout-image:) fail unconditionally
            //           on image fields even WITHOUT images_1.sqlite, while ordinary chat prose
            //           mentioning `@codex-rollout-image:deadbeef` passes even WITH images_1.sqlite.
            let blobID = "01a29d8c-0000-70f0-a00e-cccccccccccc"
            let blobURL = srcSessions.appendingPathComponent("rollout-2026-12-25T10-04-00-\(blobID).jsonl")
            try writeJSONL([
                ["ordinal": 0, "timestamp": "2026-12-25T10:04:00.000Z", "type": "session_meta", "payload": ["id": blobID, "session_id": blobID, "history_mode": "paginated"]],
                ["ordinal": 1, "timestamp": "2026-12-25T10:04:01.000Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_image", "image_url": "@codex-rollout-image:deadbeef01234567"]]]],
            ], to: blobURL)
            do {
                _ = try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                    command: "/usr/bin/true",
                    targetConfigRoot: dst.path,
                    sourceConfigRoot: src.path,
                    sourceSessionID: blobID,
                    sourceRolloutPath: blobURL.path,
                    projectPath: root.path,
                    model: nil,
                    effort: nil
                ))
                Issue.record("Expected external image blob reference to fail even without images_1.sqlite")
            } catch let CodexCrossAccountForkError.rpcFailed(_, message) {
                #expect(message.contains("@codex-rollout-image:"))
            }

            // R04b: JSON unicode-escaped `\u0040codex-rollout-image:...` on image_url is also caught
            //       (not bypassed by raw-byte pre-filtering).
            let escapedBlobID = "01a29d8c-0000-70f0-a00e-cbcbcbcbcbcb"
            let escapedBlobURL = srcSessions.appendingPathComponent("rollout-2026-12-25T10-04-30-\(escapedBlobID).jsonl")
            let escapedBlobRaw = """
            {"ordinal":0,"timestamp":"2026-12-25T10:04:30.000Z","type":"session_meta","payload":{"id":"\(escapedBlobID)","session_id":"\(escapedBlobID)","history_mode":"paginated"}}
            {"ordinal":1,"timestamp":"2026-12-25T10:04:31.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_image","image_url":"\\u0040codex-rollout-image:deadbeef01234567"}]}}
            """ + "\n"
            try Data(escapedBlobRaw.utf8).write(to: escapedBlobURL)
            do {
                _ = try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                    command: "/usr/bin/true",
                    targetConfigRoot: dst.path,
                    sourceConfigRoot: src.path,
                    sourceSessionID: escapedBlobID,
                    sourceRolloutPath: escapedBlobURL.path,
                    projectPath: root.path,
                    model: nil,
                    effort: nil
                ))
                Issue.record("Expected JSON-escaped external image blob reference to fail")
            } catch let CodexCrossAccountForkError.rpcFailed(_, message) {
                #expect(message.contains("@codex-rollout-image:"))
            }

            let proseID = "01a29d8c-0000-70f0-a00e-bbbbbbbbbbbb"
            let proseURL = srcSessions.appendingPathComponent("rollout-2026-12-25T10-05-00-\(proseID).jsonl")
            try writeJSONL([
                ["ordinal": 0, "timestamp": "2026-12-25T10:05:00.000Z", "type": "session_meta", "payload": ["id": proseID, "session_id": proseID, "history_mode": "paginated"]],
                ["ordinal": 1, "timestamp": "2026-12-25T10:05:01.000Z", "type": "event_msg", "payload": ["type": "item_completed", "thread_id": proseID, "turn_id": "tp", "item": ["type": "UserMessage", "id": "up1", "content": [["type": "text", "text": "@codex-rollout-image:deadbeef", "text_elements": []]]]]],
            ], to: proseURL)
            let srcImagesDB = src.appendingPathComponent("images_1.sqlite")
            try Data("sqlite-placeholder".utf8).write(to: srcImagesDB)
            defer { try? FileManager.default.removeItem(at: srcImagesDB) }
            let proseDst = root.appendingPathComponent("dst-prose", isDirectory: true)
            try FileManager.default.createDirectory(at: proseDst, withIntermediateDirectories: true)
            let proseCloned = try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                command: "/usr/bin/true",
                targetConfigRoot: proseDst.path,
                sourceConfigRoot: src.path,
                sourceSessionID: proseID,
                sourceRolloutPath: proseURL.path,
                projectPath: root.path,
                model: nil,
                effort: nil
            ))
            #expect(proseCloned != nil)
            try? FileManager.default.removeItem(at: srcImagesDB)

            // 4c (R05): Paginated thread/resume RPC failure triggers thread/delete + deletes
            //           the cloned target rollout when cleanup succeeds; when thread/delete
            //           fails or disconnects, surfaces cleanup failure + cloned session ID as
            //           outcomeUnknown; post-dispatch disconnect also preserves file + session ID.
            let dstFail = root.appendingPathComponent("dst-rpc-fail", isDirectory: true)
            let dstDeleteFail = root.appendingPathComponent("dst-delete-fail", isDirectory: true)
            let dstDeleteDrop = root.appendingPathComponent("dst-delete-drop", isDirectory: true)
            let dstDrop = root.appendingPathComponent("dst-rpc-drop", isDirectory: true)
            try FileManager.default.createDirectory(at: dstFail, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDeleteFail, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDeleteDrop, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dstDrop, withIntermediateDirectories: true)
            let rpcLogURL = root.appendingPathComponent("fake-codex-rpc.log")
            func writeFakeCodex(name: String, mode: String) throws -> URL {
                let scriptURL = root.appendingPathComponent(name)
                let script = """
                #!/usr/bin/env python3
                import json, sys
                mode = \(String(reflecting: mode))
                log_path = \(String(reflecting: rpcLogURL.path))
                for line in sys.stdin:
                    msg = json.loads(line)
                    m = msg.get("method")
                    with open(log_path, "a") as lf:
                        lf.write(f"{mode}:{m}\\n")
                    if m == "initialize":
                        print(json.dumps({"id": msg["id"], "result": {}}), flush=True)
                    elif m == "thread/resume":
                        if mode in ("reject", "delete_reject", "delete_drop"):
                            print(json.dumps({"id": msg["id"], "error": {"code": -32602, "message": "unsupported model gpt-bad"}}), flush=True)
                        else:
                            sys.exit(1)
                    elif m == "thread/delete":
                        if mode == "delete_reject":
                            print(json.dumps({"id": msg["id"], "error": {"code": -32603, "message": "sqlite busy"}}), flush=True)
                        elif mode == "delete_drop":
                            sys.exit(1)
                        else:
                            print(json.dumps({"id": msg["id"], "result": {}}), flush=True)
                """
                try Data(script.utf8).write(to: scriptURL)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
                return scriptURL
            }
            let fakeReject = try writeFakeCodex(name: "fake-codex-reject", mode: "reject")
            let fakeDeleteReject = try writeFakeCodex(name: "fake-codex-delete-reject", mode: "delete_reject")
            let fakeDeleteDrop = try writeFakeCodex(name: "fake-codex-delete-drop", mode: "delete_drop")
            let fakeDrop = try writeFakeCodex(name: "fake-codex-drop", mode: "drop")

            do {
                _ = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                } operation: {
                    try await CodexForkClient.liveValue.forkThread(CodexForkRequest(
                        command: fakeReject.path,
                        targetConfigRoot: dstFail.path,
                        sourceConfigRoot: src.path,
                        sourceSessionID: idC,
                        sourceRolloutPath: urlC.path,
                        projectPath: root.path,
                        model: "gpt-bad",
                        effort: nil
                    ))
                }
                Issue.record("Expected modelIncompatible from fake thread/resume")
            } catch let CodexCrossAccountForkError.modelIncompatible(detail) {
                #expect(detail.contains("gpt-bad"))
            }
            let failFiles = (try? FileManager.default.subpathsOfDirectory(atPath: dstFail.path))?.filter { $0.hasSuffix(".jsonl") } ?? []
            #expect(failFiles.isEmpty)
            let rpcLog = try String(contentsOf: rpcLogURL, encoding: .utf8)
            #expect(rpcLog.contains("reject:thread/resume"))
            #expect(rpcLog.contains("reject:thread/delete"))

            for (script, targetDir, expectReason) in [
                (fakeDeleteReject, dstDeleteFail, "sqlite busy"),
                (fakeDeleteDrop, dstDeleteDrop, "thread/delete failed"),
            ] {
                do {
                    _ = try await withDependencies {
                        $0.continuousClock = ContinuousClock()
                        $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                    } operation: {
                        try await CodexForkClient.liveValue.forkThread(CodexForkRequest(
                            command: script.path,
                            targetConfigRoot: targetDir.path,
                            sourceConfigRoot: src.path,
                            sourceSessionID: idC,
                            sourceRolloutPath: urlC.path,
                            projectPath: root.path,
                            model: "gpt-bad",
                            effort: nil
                        ))
                    }
                    Issue.record("Expected outcomeUnknown when thread/delete cleanup fails")
                } catch let CodexCrossAccountForkError.outcomeUnknown(detail) {
                    #expect(detail.contains("gpt-bad"))
                    #expect(detail.contains(expectReason))
                    #expect(detail.contains("cloned session "))
                }
            }

            // R05b: Local rollout file removal failure after RPC rejection surfaces outcomeUnknown + session ID
            //       for both unwritable (0500) and unsearchable (0400, where fileExists returns false / EACCES) directories.
            for (suffix, modeLiteral) in [("0500", "0o500"), ("0400", "0o400")] {
                let dstRemoveFail = root.appendingPathComponent("dst-remove-fail-\(suffix)", isDirectory: true)
                try FileManager.default.createDirectory(at: dstRemoveFail, withIntermediateDirectories: true)
                let fakeChmodReject = root.appendingPathComponent("fake-codex-chmod-reject-\(suffix)")
                let chmodScript = """
                #!/usr/bin/env python3
                import json, os, sys
                root_dir = \(String(reflecting: dstRemoveFail.path))
                for line in sys.stdin:
                    msg = json.loads(line)
                    m = msg.get("method")
                    if m == "initialize":
                        print(json.dumps({"id": msg["id"], "result": {}}), flush=True)
                    elif m == "thread/resume":
                        for rd, _, fns in os.walk(root_dir):
                            if any(fn.endswith(".jsonl") for fn in fns):
                                os.chmod(rd, \(modeLiteral))
                        print(json.dumps({"id": msg["id"], "error": {"code": -32602, "message": "unsupported model gpt-locked"}}), flush=True)
                    elif m == "thread/delete":
                        print(json.dumps({"id": msg["id"], "result": {}}), flush=True)
                """
                try Data(chmodScript.utf8).write(to: fakeChmodReject)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeChmodReject.path)
                defer {
                    if let subs = try? FileManager.default.subpathsOfDirectory(atPath: dstRemoveFail.path) {
                        for rel in subs {
                            let p = dstRemoveFail.appendingPathComponent(rel).path
                            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: p)
                        }
                    }
                }
                do {
                    _ = try await withDependencies {
                        $0.continuousClock = ContinuousClock()
                        $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                    } operation: {
                        try await CodexForkClient.liveValue.forkThread(CodexForkRequest(
                            command: fakeChmodReject.path,
                            targetConfigRoot: dstRemoveFail.path,
                            sourceConfigRoot: src.path,
                            sourceSessionID: idC,
                            sourceRolloutPath: urlC.path,
                            projectPath: root.path,
                            model: "gpt-locked",
                            effort: nil
                        ))
                    }
                    Issue.record("Expected outcomeUnknown when local rollout removal fails (mode \(modeLiteral))")
                } catch let CodexCrossAccountForkError.outcomeUnknown(detail) {
                    #expect(detail.contains("gpt-locked"))
                    #expect(detail.contains("rollout file removal failed"))
                    #expect(detail.contains("cloned session "))
                }
            }
            // R05c: Preserved ENOENT path — when thread/delete already removes the cloned .jsonl file,
            //       unlink sees ENOENT and returns the retryable modelIncompatible error.
            let dstAlreadyDeleted = root.appendingPathComponent("dst-already-deleted", isDirectory: true)
            try FileManager.default.createDirectory(at: dstAlreadyDeleted, withIntermediateDirectories: true)
            let fakeDeleteRemovesFile = root.appendingPathComponent("fake-codex-delete-removes-file")
            let deleteRemovesScript = """
            #!/usr/bin/env python3
            import json, os, sys
            root_dir = \(String(reflecting: dstAlreadyDeleted.path))
            for line in sys.stdin:
                msg = json.loads(line)
                m = msg.get("method")
                if m == "initialize":
                    print(json.dumps({"id": msg["id"], "result": {}}), flush=True)
                elif m == "thread/resume":
                    print(json.dumps({"id": msg["id"], "error": {"code": -32602, "message": "unsupported model gpt-gone"}}), flush=True)
                elif m == "thread/delete":
                    for rd, _, fns in os.walk(root_dir):
                        for fn in fns:
                            if fn.endswith(".jsonl"):
                                os.unlink(os.path.join(rd, fn))
                    print(json.dumps({"id": msg["id"], "result": {}}), flush=True)
            """
            try Data(deleteRemovesScript.utf8).write(to: fakeDeleteRemovesFile)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeDeleteRemovesFile.path)
            do {
                _ = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                } operation: {
                    try await CodexForkClient.liveValue.forkThread(CodexForkRequest(
                        command: fakeDeleteRemovesFile.path,
                        targetConfigRoot: dstAlreadyDeleted.path,
                        sourceConfigRoot: src.path,
                        sourceSessionID: idC,
                        sourceRolloutPath: urlC.path,
                        projectPath: root.path,
                        model: "gpt-gone",
                        effort: nil
                    ))
                }
                Issue.record("Expected retryable modelIncompatible when thread/delete already unlinked rollout")
            } catch let CodexCrossAccountForkError.modelIncompatible(detail) {
                #expect(detail.contains("gpt-gone"))
            }

            do {
                _ = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                } operation: {
                    try await CodexForkClient.liveValue.forkThread(CodexForkRequest(
                        command: fakeDrop.path,
                        targetConfigRoot: dstDrop.path,
                        sourceConfigRoot: src.path,
                        sourceSessionID: idC,
                        sourceRolloutPath: urlC.path,
                        projectPath: root.path,
                        model: nil,
                        effort: nil
                    ))
                }
                Issue.record("Expected outcomeUnknown from post-dispatch disconnect")
            } catch let CodexCrossAccountForkError.outcomeUnknown(detail) {
                let dropFiles = (try? FileManager.default.subpathsOfDirectory(atPath: dstDrop.path))?.filter { $0.hasSuffix(".jsonl") } ?? []
                #expect(dropFiles.count == 1)
                let filename = try #require(dropFiles.first)
                // Verify outcomeUnknown mentions the exact cloned session UUID so user can locate it.
                let stem = filename.replacingOccurrences(of: ".jsonl", with: "")
                let uuidSuffix = String(stem.suffix(36))
                #expect(detail.contains(uuidSuffix))
            }

            // 5. Live real local `codex` binary integration check (when installed):
            //    cross-account `CodexForkClient.liveValue.forkThread` clones the 3-level paginated
            //    chain into `dstLive`, indexes & projects via `thread/resume`, and preserves every
            //    UI turn item (`userMessage`, `reasoning`, `agentMessage`) + timing AND supports
            //    a subsequent native same-home `thread/fork` in `dstLive`.
            let realCodex = "/opt/homebrew/bin/codex"
            if FileManager.default.isExecutableFile(atPath: realCodex) {
                let newID = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[LoginShellPath.self].resolve = { "/opt/homebrew/bin:/usr/bin:/bin" }
                } operation: {
                    try await CodexForkClient.liveValue.forkThread(CodexForkRequest(
                        command: realCodex,
                        targetConfigRoot: dstLive.path,
                        sourceConfigRoot: src.path,
                        sourceSessionID: idC,
                        sourceRolloutPath: urlC.path,
                        projectPath: root.path,
                        model: nil,
                        effort: "max"
                    ))
                }
                #expect(UUID(uuidString: newID) != nil)
                #expect(newID.lowercased() != idC)

                // Query `thread/turns/list` + perform a subsequent native same-home `thread/fork`
                // on `newID` in `dstLive` to prove TUI replay items and further forking both work!
                let (turnsJSON, childTurnsJSON): (String, String) = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[LoginShellPath.self].resolve = { "/opt/homebrew/bin:/usr/bin:/bin" }
                } operation: {
                    try await CodexAppServerProcess().run(
                        command: realCodex,
                        configRoot: dstLive.path,
                        directory: root.path,
                        experimentalAPI: true
                    ) { server, input in
                        let turnsData = try await server.requestPreservingRPCError(
                            2,
                            method: "thread/turns/list",
                            params: ["threadId": newID, "itemsView": "full"],
                            input: input
                        )
                        let forkData = try await server.requestPreservingRPCError(
                            3,
                            method: "thread/fork",
                            params: ["threadId": newID, "cwd": root.path, "modelProvider": "openai"],
                            input: input
                        )
                        let forkObj = try #require(try JSONSerialization.jsonObject(with: forkData) as? [String: Any])
                        let forkThread = try #require(forkObj["thread"] as? [String: Any])
                        let childID = try #require(forkThread["id"] as? String)
                        let childData = try await server.requestPreservingRPCError(
                            4,
                            method: "thread/turns/list",
                            params: ["threadId": childID, "itemsView": "full"],
                            input: input
                        )
                        return (
                            try #require(String(bytes: turnsData, encoding: .utf8)),
                            try #require(String(bytes: childData, encoding: .utf8))
                        )
                    }
                }
                for rendered in [turnsJSON, childTurnsJSON] {
                    #expect(rendered.contains("MSG_FROM_A"))
                    #expect(rendered.contains("REPLY_FROM_A"))
                    #expect(rendered.contains("REASON_FROM_B"))
                    #expect(rendered.contains("MSG_FROM_C"))
                    #expect(rendered.contains("89000"))
                    #expect(!rendered.contains("EXCLUDED_A_POST_FORK"))
                    #expect(!rendered.contains("EXCLUDED_B_POST_FORK"))
                }
            }
        }

        @Test("Paginated rollout fast-path ordinal rewrite preserves embedded payload strings, falls back on escaped keys, and buffers large streams")
        func paginatedRolloutFastOrdinalRewriteEdgeCases() throws {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("ctrlx-codex-fast-ordinal-\(UUID().uuidString)")
            let src = root.appendingPathComponent("src")
            let dst = root.appendingPathComponent("dst")
            let srcSessions = src.appendingPathComponent("sessions/2026/12/27")
            try fm.createDirectory(at: srcSessions, withIntermediateDirectories: true)
            try fm.createDirectory(at: dst, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: root) }

            let sessionID = "01a29d8c-0000-70f0-a00e-eeeeeeeeeeee"
            let url = srcSessions.appendingPathComponent("rollout-2026-12-27T02-00-00-\(sessionID).jsonl")
            // Line 1 is thread_settings_applied (skipped -> shifts all subsequent ordinals by -1!),
            // Line 2 has embedded `"ordinal":2` inside payload text + real top-level `"ordinal":2`,
            // Line 3 has unicode-escaped top-level `\u006frdinal` key (must fall back cleanly to JSONSerialization).
            let raw = """
            {"ordinal":0,"timestamp":"2026-12-27T02:00:00.000Z","type":"session_meta","payload":{"id":"\(sessionID)","session_id":"\(sessionID)","history_mode":"paginated"}}
            {"ordinal":1,"timestamp":"2026-12-27T02:00:01.000Z","type":"event_msg","payload":{"type":"thread_settings_applied","model":"gpt-5.4"}}
            {"timestamp":"2026-12-27T02:00:02.000Z","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Keep literal \\"ordinal\\":2 untouched"}]},"ordinal":2,"type":"response_item"}
            {"\\u006frdinal":3,"timestamp":"2026-12-27T02:00:03.000Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Escaped key fallback"}]}}
            """ + "\n"
            try Data(raw.utf8).write(to: url)

            let cloned = try #require(try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                command: "/usr/bin/true",
                targetConfigRoot: dst.path,
                sourceConfigRoot: src.path,
                sourceSessionID: sessionID,
                sourceRolloutPath: url.path,
                projectPath: root.path,
                model: nil,
                effort: nil
            )))
            let lines = try String(contentsOfFile: cloned.filePath, encoding: .utf8)
                .split(separator: "\n")
                .map { try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
            #expect(lines.count == 3)
            #expect((lines[0]["ordinal"] as? NSNumber)?.uint64Value == 0)
            #expect((lines[1]["ordinal"] as? NSNumber)?.uint64Value == 1)
            #expect((lines[2]["ordinal"] as? NSNumber)?.uint64Value == 2)

            let line1Payload = try #require(lines[1]["payload"] as? [String: Any])
            let line1Content = try #require((line1Payload["content"] as? [[String: Any]])?.first)
            #expect((line1Content["text"] as? String) == #"Keep literal "ordinal":2 untouched"#)
            let line2Payload = try #require(lines[2]["payload"] as? [String: Any])
            let line2Content = try #require((line2Payload["content"] as? [[String: Any]])?.first)
            #expect((line2Content["text"] as? String) == "Escaped key fallback")
        }

        @Test("R05: CodexProviderSyncCache serializes same-root concurrent syncs, verifies on-disk TOML before caching, and invalidates on external edits")
        func codexProviderSyncCacheSerializesConcurrentUpdatesAndDetectsExternalEdits() async throws {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("ctrlx-codex-synccache-\(UUID().uuidString)")
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: root) }
            let configURL = root.appendingPathComponent("config.toml")

            @Sendable func renderProviderTOML(_ profile: CodexProviderProfile, wireAPI: String = "responses", requiresOpenAIAuth: Bool = false) -> String {
                """
                [model_providers.\(profile.id)]
                name = "\(profile.name)"
                base_url = "\(profile.baseURL)"
                env_key = "\(profile.environmentKey)"
                wire_api = "\(wireAPI)"
                requires_openai_auth = \(requiresOpenAIAuth ? "true" : "false")
                """ + "\n"
            }

            let cache = CodexProviderSyncCache()
            let profileOld = CodexProviderProfile(
                id: "custom",
                name: "Custom",
                baseURL: "https://old.example.invalid/v1",
                model: "gpt-5.4",
                environmentKey: "CUSTOM_API_KEY"
            )
            let profileNew = CodexProviderProfile(
                id: "custom",
                name: "Custom",
                baseURL: "https://new.example.invalid/v1",
                model: "gpt-5.4",
                environmentKey: "CUSTOM_API_KEY"
            )

            let startedA = AsyncStream<Void>.makeStream()
            let releaseA = AsyncStream<Void>.makeStream()
            let events = LockIsolated<[String]>([])

            let taskA = Task {
                try await cache.synchronize(root: root.path, providers: [profileOld]) {
                    events.withValue { $0.append("startA") }
                    startedA.continuation.yield(())
                    startedA.continuation.finish()
                    for await _ in releaseA.stream { break }
                    try Data(renderProviderTOML(profileOld).utf8).write(to: configURL, options: .atomic)
                    events.withValue { $0.append("endA") }
                }
            }

            for await _ in startedA.stream { break }

            // Start B while A is still mid-write on the same root; B must wait until A finishes and records.
            let taskB = Task {
                try await cache.synchronize(root: root.path, providers: [profileNew]) {
                    events.withValue { $0.append("startB") }
                    try Data(renderProviderTOML(profileNew).utf8).write(to: configURL, options: .atomic)
                    events.withValue { $0.append("endB") }
                }
            }

            try await Task.sleep(for: .milliseconds(30))
            #expect(events.value == ["startA"])
            releaseA.continuation.yield(())
            releaseA.continuation.finish()

            try await taskA.value
            try await taskB.value
            #expect(events.value == ["startA", "endA", "startB", "endB"])
            #expect(try String(contentsOf: configURL, encoding: .utf8).contains("https://new.example.invalid/v1"))

            // Subsequent sync with profileNew hits cache (0 extra writes).
            let writeCount = LockIsolated(0)
            try await cache.synchronize(root: root.path, providers: [profileNew]) {
                writeCount.withValue { $0 += 1 }
            }
            #expect(writeCount.value == 0)

            // Subsequent sync with profileOld misses cache (must NOT have bound B's stamp to A!).
            try await cache.synchronize(root: root.path, providers: [profileOld]) {
                writeCount.withValue { $0 += 1 }
                try Data(renderProviderTOML(profileOld).utf8).write(to: configURL, options: .atomic)
            }
            #expect(writeCount.value == 1)

            // External modification AFTER record invalidates cache and triggers re-sync.
            let externalProfile = CodexProviderProfile(
                id: "custom",
                name: "Custom",
                baseURL: "https://external.example.invalid/v1",
                model: "gpt-5.4",
                environmentKey: "CUSTOM_API_KEY"
            )
            try Data(renderProviderTOML(externalProfile).utf8).write(to: configURL, options: .atomic)
            try await cache.synchronize(root: root.path, providers: [profileOld]) {
                writeCount.withValue { $0 += 1 }
                try Data(renderProviderTOML(profileOld).utf8).write(to: configURL, options: .atomic)
            }
            #expect(writeCount.value == 2)

            // R05 (Round 2): External overwrite occurring AFTER config/batchWrite commits and
            // BEFORE CodexProviderSyncCache.record runs must NOT be cached as profileNew.
            try await cache.synchronize(root: root.path, providers: [profileNew]) {
                writeCount.withValue { $0 += 1 }
                // Simulate config/batchWrite writing profileNew, followed immediately by an external
                // Codex process / editor overwriting the same provider before app-server exits.
                try Data(renderProviderTOML(profileNew).utf8).write(to: configURL, options: .atomic)
                try Data(renderProviderTOML(externalProfile).utf8).write(to: configURL, options: .atomic)
            }
            #expect(writeCount.value == 3)
            // Next sync for profileNew MUST miss cache and rewrite config.toml!
            try await cache.synchronize(root: root.path, providers: [profileNew]) {
                writeCount.withValue { $0 += 1 }
                try Data(renderProviderTOML(profileNew).utf8).write(to: configURL, options: .atomic)
            }
            #expect(writeCount.value == 4)
            // Once on-disk config.toml genuinely matches profileNew, caching resumes.
            try await cache.synchronize(root: root.path, providers: [profileNew]) {
                writeCount.withValue { $0 += 1 }
            }
            #expect(writeCount.value == 4)

            // Fail-closed TOML checks: ambiguous/duplicate/mismatched fields never return true.
            #expect(!CodexProviderSyncCache.configTOMLMatches(
                renderProviderTOML(profileNew, wireAPI: "chat"),
                providers: [profileNew]
            ))
            #expect(!CodexProviderSyncCache.configTOMLMatches(
                renderProviderTOML(profileNew, requiresOpenAIAuth: true),
                providers: [profileNew]
            ))
            #expect(!CodexProviderSyncCache.configTOMLMatches(
                renderProviderTOML(profileNew) + "\n" + renderProviderTOML(profileNew),
                providers: [profileNew]
            ))
            #expect(!CodexProviderSyncCache.configTOMLMatches(
                "model_providers.custom.base_url = \"https://evil.example.invalid/v1\"\n" + renderProviderTOML(profileNew),
                providers: [profileNew]
            ))
        }

        @Test("R09: Paginated rollout clone handles >1.2 MB multi-chunk streams, straddling 256 KB boundary lines, 512 KB flushes, trailing partials, and post-256 KB escaped image refs")
        func paginatedRolloutMultiChunkBufferBoundaryAndEscapedImageChecks() throws {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("ctrlx-codex-chunk-boundary-\(UUID().uuidString)")
            let src = root.appendingPathComponent("src")
            let dst = root.appendingPathComponent("dst")
            let srcSessions = src.appendingPathComponent("sessions/2026/12/27")
            try fm.createDirectory(at: srcSessions, withIntermediateDirectories: true)
            try fm.createDirectory(at: dst, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: root) }

            // 1. >1.2 MB rollout crossing multiple 256 KB read chunks and 512 KB write flushes:
            //    - ordinal 1 is thread_settings_applied (skipped -> shifts all subsequent ordinals by -1)
            //    - includes a 32 KB record deliberately straddling the 256 KB boundary
            //    - ends with an un-flushed trailing partial JSON fragment (must be ignored safely on leaf)
            let sessionID = "01a29d8c-0000-70f0-a00e-fefefefedede"
            let url = srcSessions.appendingPathComponent("rollout-2026-12-27T02-05-00-\(sessionID).jsonl")
            var data = Data()
            data.reserveCapacity(1_400_000)
            data.append(Data("""
            {"ordinal":0,"timestamp":"2026-12-27T02:05:00.000Z","type":"session_meta","payload":{"id":"\(sessionID)","session_id":"\(sessionID)","history_mode":"paginated"}}
            {"ordinal":1,"timestamp":"2026-12-27T02:05:01.000Z","type":"event_msg","payload":{"type":"thread_settings_applied","model":"gpt-5.4"}}
            """.utf8))
            data.append(0x0A)

            let mediumPayload = String(repeating: "m", count: 2_000)
            let straddlePayload = "STRADDLE_START_" + String(repeating: "s", count: 32_768) + "_STRADDLE_END"
            // R12 (Round 2): Include a >1 MB single JSONL line spanning >4 x 256 KiB paginated chunks.
            let megaPaginatedPayload = "MEGA_PAG_START_" + String(repeating: "q", count: 1_100_000) + "_MEGA_PAG_END"
            var nextSourceOrdinal = 2
            var insertedStraddle = false
            var insertedMega = false
            while data.count < 1_280_000 {
                if !insertedStraddle, data.count >= 250_000 {
                    // Straddles the 256 * 1024 = 262,144 byte chunk boundary.
                    let line = "{\"timestamp\":\"2026-12-27T02:05:02.000Z\",\"ordinal\":\(nextSourceOrdinal),\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"\(straddlePayload)\"}]}}\n"
                    data.append(Data(line.utf8))
                    insertedStraddle = true
                } else if !insertedMega, insertedStraddle, data.count >= 400_000 {
                    let line = "{\"timestamp\":\"2026-12-27T02:05:02.000Z\",\"ordinal\":\(nextSourceOrdinal),\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"\(megaPaginatedPayload)\"}]}}\n"
                    data.append(Data(line.utf8))
                    insertedMega = true
                } else {
                    let line = "{\"timestamp\":\"2026-12-27T02:05:02.000Z\",\"ordinal\":\(nextSourceOrdinal),\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"\(mediumPayload)\"}]}}\n"
                    data.append(Data(line.utf8))
                }
                nextSourceOrdinal += 1
            }
            let expectedBodyCount = nextSourceOrdinal - 2 // excludes ordinal 0 header and skipped ordinal 1
            // Append an incomplete trailing partial line (no newline) to verify leaf tolerance.
            data.append(Data("{\"ordinal\":\(nextSourceOrdinal),\"type\":\"response_item\",\"payload\":{\"partial".utf8))
            try data.write(to: url)
            #expect(insertedStraddle)
            #expect(data.count > 1_280_000)

            let cloned = try #require(try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                command: "/usr/bin/true",
                targetConfigRoot: dst.path,
                sourceConfigRoot: src.path,
                sourceSessionID: sessionID,
                sourceRolloutPath: url.path,
                projectPath: root.path,
                model: nil,
                effort: nil
            )))
            let outLines = try String(contentsOfFile: cloned.filePath, encoding: .utf8).split(separator: "\n")
            #expect(outLines.count == 1 + expectedBodyCount)
            var sawStraddle = false
            for (idx, rawLine) in outLines.enumerated() {
                let obj = try #require(try JSONSerialization.jsonObject(with: Data(rawLine.utf8)) as? [String: Any])
                #expect((obj["ordinal"] as? NSNumber)?.intValue == idx)
                if idx > 0, let payload = obj["payload"] as? [String: Any],
                   let content = payload["content"] as? [[String: Any]],
                   let text = content.first?["text"] as? String,
                   text.hasPrefix("STRADDLE_START_") {
                    #expect(text == straddlePayload)
                    sawStraddle = true
                }
            }
            #expect(sawStraddle)

            // 2. Escaped `\u0040codex-rollout-image:` placed AFTER the 256 KB read chunk boundary still fails closed.
            let escapedID = "01a29d8c-0000-70f0-a00e-edededededed"
            let escapedURL = srcSessions.appendingPathComponent("rollout-2026-12-27T02-06-00-\(escapedID).jsonl")
            var escapedData = Data("""
            {"ordinal":0,"timestamp":"2026-12-27T02:06:00.000Z","type":"session_meta","payload":{"id":"\(escapedID)","session_id":"\(escapedID)","history_mode":"paginated"}}
            """.utf8)
            escapedData.append(0x0A)
            var ord = 1
            while escapedData.count < 300_000 {
                let line = "{\"ordinal\":\(ord),\"timestamp\":\"2026-12-27T02:06:01.000Z\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"\(mediumPayload)\"}]}}\n"
                escapedData.append(Data(line.utf8))
                ord += 1
            }
            escapedData.append(Data("{\"ordinal\":\(ord),\"timestamp\":\"2026-12-27T02:06:02.000Z\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"\\u0040codex-rollout-image:deadbeef01234567\"}]}}\n".utf8))
            try escapedData.write(to: escapedURL)

            do {
                _ = try CodexPaginatedRolloutMaterializer.clonePaginatedRolloutIfNeeded(request: CodexForkRequest(
                    command: "/usr/bin/true",
                    targetConfigRoot: dst.path,
                    sourceConfigRoot: src.path,
                    sourceSessionID: escapedID,
                    sourceRolloutPath: escapedURL.path,
                    projectPath: root.path,
                    model: nil,
                    effort: nil
                ))
                Issue.record("Expected post-256 KB escaped image blob reference to fail closed")
            } catch let CodexCrossAccountForkError.rpcFailed(_, message) {
                #expect(message.contains("@codex-rollout-image:"))
            }
        }

        @Test("Non-paginated Codex rollouts >=512 KiB fast-clone via stream copy + thread/resume(excludeTurns: true) and fall back cleanly on older CLI or external image refs")
        func nonPaginatedRolloutFastCloneAndFallbacks() async throws {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("ctrlx-codex-nonpag-fast-\(UUID().uuidString)")
            let src = root.appendingPathComponent("src")
            let dst = root.appendingPathComponent("dst")
            let srcSessions = src.appendingPathComponent("sessions/2026/12/28")
            let proj = root.appendingPathComponent("proj")
            try fm.createDirectory(at: srcSessions, withIntermediateDirectories: true)
            try fm.createDirectory(at: dst, withIntermediateDirectories: true)
            try fm.createDirectory(at: proj, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: root) }

            let srcID = "01a29d8c-0000-70f0-a00e-101010101010"
            let bigRollout = srcSessions.appendingPathComponent("rollout-2026-12-28T10-00-00-\(srcID).jsonl")
            // swiftlint:disable:next custom_no_number_decimals
            let cliVersion = "0.180.0"
            var payload = Data("""
            {"timestamp":"2026-12-28T10:00:00.000Z","type":"session_meta","payload":{"id":"\(srcID)","cwd":"/old","originator":"codex_cli_rs","cli_version":"\(cliVersion)","source":"cli","model_provider":"openai","creator_user_id":"u-src","creator_account_id":"a-src"}}
            {"timestamp":"2026-12-28T10:00:01.000Z","type":"event_msg","payload":{"type":"thread_settings_applied","model":"gpt-5.4"}}
            {"timestamp":"2026-12-28T10:00:02.000Z","type":"event_msg","payload":{"type":"item_completed","thread_id":"\(srcID)","turn_id":"t1"}}
            {"timestamp":"2026-12-28T10:00:02.500Z","type":"session_meta","payload":{"id":"\(srcID)","embedded":true}}
            """.utf8)
            payload.append(0x0A)
            let pad = String(repeating: "a", count: 8_192)
            while payload.count < 600_000 {
                payload.append(Data("{\"timestamp\":\"2026-12-28T10:00:03.000Z\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"\(pad)\"}]}}\n".utf8))
            }
            // R12 (Round 2): Single >3.2 MB JSONL line spanning >3 x 1 MiB read chunks.
            let megaText = "MEGA_NONPAG_" + String(repeating: "b", count: 3_200_000) + "_END"
            payload.append(Data("{\"timestamp\":\"2026-12-28T10:00:04.000Z\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"\(megaText)\"}]}}\n".utf8))
            payload.append(Data("{\"type\":\"response_item\",\"truncated".utf8)) // trailing partial EOF
            try payload.write(to: bigRollout)

            // 1. Direct cloner produces valid non-paginated file (no ordinal/history_mode), strips creator_* & thread_settings_applied,
            //    rewrites event_msg.payload.thread_id, drops embedded session_meta and trailing partial.
            let cloned = try #require(try CodexNonPaginatedRolloutCloner.cloneIfEligible(request: CodexForkRequest(
                command: "/usr/bin/true",
                targetConfigRoot: dst.path,
                sourceConfigRoot: src.path,
                sourceSessionID: srcID,
                sourceRolloutPath: bigRollout.path,
                projectPath: proj.path,
                model: "gpt-5.4",
                effort: "high"
            )))
            let outLines = try String(contentsOfFile: cloned.filePath, encoding: .utf8).split(separator: "\n")
            let header = try #require(try JSONSerialization.jsonObject(with: Data(outLines[0].utf8)) as? [String: Any])
            #expect(header["ordinal"] == nil)
            let headerPayload = try #require(header["payload"] as? [String: Any])
            #expect(headerPayload["id"] as? String == cloned.sessionID)
            #expect(headerPayload["forked_from_id"] as? String == srcID)
            #expect(headerPayload["cwd"] as? String == proj.path)
            #expect(headerPayload["history_mode"] == nil)
            #expect(headerPayload["creator_user_id"] == nil)
            #expect(headerPayload["creator_account_id"] == nil)
            let firstBody = try #require(try JSONSerialization.jsonObject(with: Data(outLines[1].utf8)) as? [String: Any])
            #expect((firstBody["payload"] as? [String: Any])?["thread_id"] as? String == cloned.sessionID)
            #expect(!outLines.dropFirst().contains { $0.contains("thread_settings_applied") || $0.contains("\"embedded\":true") })
            #expect(outLines.contains { $0.contains("MEGA_NONPAG_") && $0.contains("_END") && $0.count > 3_200_000 })

            // 2. External image ref returns nil and cleans up temp file (fallback to thread/fork).
            let imgID = "01a29d8c-0000-70f0-a00e-202020202020"
            let imgRollout = srcSessions.appendingPathComponent("rollout-\(imgID).jsonl")
            var imgData = Data("""
            {"timestamp":"2026-12-28T10:00:00.000Z","type":"session_meta","payload":{"id":"\(imgID)","cwd":"/old"}}
            {"timestamp":"2026-12-28T10:00:01.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_image","image_url":"\\u0040codex-rollout-image:abcdef0123456789"}]}}
            """.utf8)
            imgData.append(0x0A)
            try imgData.write(to: imgRollout)
            let dstImg = root.appendingPathComponent("dst-img")
            try fm.createDirectory(at: dstImg, withIntermediateDirectories: true)
            #expect(try CodexNonPaginatedRolloutCloner.cloneIfEligible(
                request: .init(command: "/usr/bin/true", targetConfigRoot: dstImg.path, sourceConfigRoot: src.path, sourceSessionID: imgID, sourceRolloutPath: imgRollout.path, projectPath: proj.path),
                minimumBytes: 0
            ) == nil)
            let leftover = (try? fm.subpathsOfDirectory(atPath: dstImg.path))?.filter { $0.hasSuffix(".jsonl") || $0.hasSuffix(".tmp") } ?? []
            #expect(leftover.isEmpty)

            // 2b. R05: Corrupt non-final JSON lines (markerless clean chunk, mixed-marker chunk,
            //     1 MB chunk-boundary straddler, and invalid UTF-8) return nil with zero leftover files.
            let r05Cases: [(name: String, body: Data)] = {
                let goodLine = Data("{\"timestamp\":\"2026-12-28T10:00:03.000Z\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"\(pad)\"}]}}\n".utf8)
                let markerLine = Data("{\"timestamp\":\"2026-12-28T10:00:02.000Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"thread_id\":\"\(srcID)\",\"turn_id\":\"t1\"}}\n".utf8)
                let hdr = Data("{\"timestamp\":\"2026-12-28T10:00:00.000Z\",\"type\":\"session_meta\",\"payload\":{\"id\":\"\(srcID)\",\"cwd\":\"/old\"}}\n".utf8)

                var markerless = hdr
                while markerless.count < 550_000 { markerless.append(goodLine) }
                markerless.append(Data("{broken\n".utf8))
                markerless.append(goodLine)

                var mixed = hdr
                mixed.append(markerLine)
                mixed.append(Data("{\"type\":\"response_item\",\"bad\":01}\n".utf8))
                while mixed.count < 550_000 { mixed.append(goodLine) }

                var straddle = hdr
                while straddle.count < 1_048_550 { straddle.append(goodLine) }
                straddle.append(Data("{\"type\":\"response_item\",\"straddle\":\"".utf8))
                straddle.append(Data(String(repeating: "s", count: 100).utf8))
                straddle.append(Data("\",BROKEN}\n".utf8))
                straddle.append(goodLine)

                var badUTF8 = hdr
                while badUTF8.count < 550_000 { badUTF8.append(goodLine) }
                badUTF8.append(Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xC0, 0xAF, 0x22, 0x7D, 0x0A]))
                badUTF8.append(goodLine)

                return [
                    ("markerless", markerless),
                    ("mixed", mixed),
                    ("straddle", straddle),
                    ("bad-utf8", badUTF8),
                ]
            }()
            for testCase in r05Cases {
                let badURL = srcSessions.appendingPathComponent("rollout-\(testCase.name)-\(srcID).jsonl")
                try testCase.body.write(to: badURL)
                let dstBad = root.appendingPathComponent("dst-r05-\(testCase.name)")
                try fm.createDirectory(at: dstBad, withIntermediateDirectories: true)
                let clonedBad = try CodexNonPaginatedRolloutCloner.cloneIfEligible(
                    request: .init(
                        command: "/usr/bin/true",
                        targetConfigRoot: dstBad.path,
                        sourceConfigRoot: src.path,
                        sourceSessionID: srcID,
                        sourceRolloutPath: badURL.path,
                        projectPath: proj.path
                    )
                )
                #expect(clonedBad == nil, "Expected R05 case \(testCase.name) to decline fast clone")
                let badLeftovers = (try? fm.subpathsOfDirectory(atPath: dstBad.path))?.filter { $0.hasSuffix(".jsonl") || $0.hasSuffix(".tmp") } ?? []
                #expect(badLeftovers.isEmpty, "Expected zero leftovers for R05 case \(testCase.name)")
            }

            // 3. Live CodexForkClient uses `thread/resume(excludeTurns: true)` on modern CLI, and falls back
            //    cleanly (removing cloned file) to `thread/fork` ONLY when older CLI rejects `excludeTurns`
            //    and cleanup succeeds; never falls back on `.modelIncompatible` or cleanup failure (R06).
            let fakeCodex = root.appendingPathComponent("fake-codex-nonpag")
            let script = #"""
            #!/usr/bin/python3
            import json, os, sys
            from pathlib import Path
            home = Path(os.environ["CODEX_HOME"])
            mode = (home / "mode").read_text().strip()
            log = home / "rpc.log"
            for raw in sys.stdin:
                msg = json.loads(raw)
                m = msg.get("method")
                rid = msg.get("id")
                if m == "initialize":
                    print(json.dumps({"id": rid, "result": {"userAgent": "fake"}}), flush=True)
                elif m == "thread/resume":
                    with open(log, "a") as f:
                        f.write("resume:" + str(msg["params"].get("excludeTurns")) + "\n")
                    if mode in ("old-cli", "old-cli-delete-fail"):
                        print(json.dumps({"id": rid, "error": {"code": -32602, "message": "unknown field `excludeTurns`"}}), flush=True)
                    elif mode == "model-incompatible":
                        print(json.dumps({"id": rid, "error": {"code": -32602, "message": "unsupported model gpt-bad"}}), flush=True)
                    else:
                        print(json.dumps({"id": rid, "result": {"thread": {"id": msg["params"]["threadId"]}}}), flush=True)
                elif m == "thread/delete":
                    with open(log, "a") as f:
                        f.write("delete\n")
                    if mode == "old-cli-delete-fail":
                        print(json.dumps({"id": rid, "error": {"code": -32000, "message": "sqlite busy"}}), flush=True)
                    else:
                        print(json.dumps({"id": rid, "result": {}}), flush=True)
                elif m == "thread/fork":
                    with open(log, "a") as f:
                        f.write("fork\n")
                    print(json.dumps({"id": rid, "result": {"thread": {"id": "01a29d8c-0000-70f0-a00e-999999999999"}}}), flush=True)
            """#
            try Data(script.utf8).write(to: fakeCodex)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCodex.path)

            let dstModern = root.appendingPathComponent("dst-modern")
            try fm.createDirectory(at: dstModern, withIntermediateDirectories: true)
            try Data("modern".utf8).write(to: dstModern.appendingPathComponent("mode"))
            let modernID = try await withDependencies {
                $0.continuousClock = ContinuousClock()
            } operation: {
                try await CodexForkClient.liveValue.forkThread(.init(
                    command: fakeCodex.path,
                    targetConfigRoot: dstModern.path,
                    sourceConfigRoot: src.path,
                    sourceSessionID: srcID,
                    sourceRolloutPath: bigRollout.path,
                    projectPath: proj.path,
                    model: "gpt-5.4",
                    effort: "high"
                ))
            }
            #expect(modernID != srcID)
            let modernLog = try String(contentsOf: dstModern.appendingPathComponent("rpc.log"), encoding: .utf8)
            #expect(modernLog.contains("resume:True"))
            #expect(!modernLog.contains("fork"))

            let dstOld = root.appendingPathComponent("dst-old")
            try fm.createDirectory(at: dstOld, withIntermediateDirectories: true)
            try Data("old-cli".utf8).write(to: dstOld.appendingPathComponent("mode"))
            let fallbackID = try await withDependencies {
                $0.continuousClock = ContinuousClock()
            } operation: {
                try await CodexForkClient.liveValue.forkThread(.init(
                    command: fakeCodex.path,
                    targetConfigRoot: dstOld.path,
                    sourceConfigRoot: src.path,
                    sourceSessionID: srcID,
                    sourceRolloutPath: bigRollout.path,
                    projectPath: proj.path
                ))
            }
            #expect(fallbackID == "01a29d8c-0000-70f0-a00e-999999999999")
            let oldLog = try String(contentsOf: dstOld.appendingPathComponent("rpc.log"), encoding: .utf8)
            #expect(oldLog.contains("resume:True"))
            #expect(oldLog.contains("fork"))
            // Cloned non-paginated file was removed cleanly before falling back to thread/fork.
            let oldLeftovers = (try? fm.subpathsOfDirectory(atPath: dstOld.path))?.filter { $0.hasSuffix(".jsonl") } ?? []
            #expect(oldLeftovers.isEmpty)

            // 3b. R06: `-32602 unsupported model` throws `.modelIncompatible` directly with ZERO `thread/fork`.
            let dstModelErr = root.appendingPathComponent("dst-model-err")
            try fm.createDirectory(at: dstModelErr, withIntermediateDirectories: true)
            try Data("model-incompatible".utf8).write(to: dstModelErr.appendingPathComponent("mode"))
            do {
                _ = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                } operation: {
                    try await CodexForkClient.liveValue.forkThread(.init(
                        command: fakeCodex.path,
                        targetConfigRoot: dstModelErr.path,
                        sourceConfigRoot: src.path,
                        sourceSessionID: srcID,
                        sourceRolloutPath: bigRollout.path,
                        projectPath: proj.path,
                        model: "gpt-bad"
                    ))
                }
                Issue.record("Expected modelIncompatible")
            } catch let error as CodexCrossAccountForkError {
                if case .modelIncompatible = error { } else {
                    Issue.record("Expected .modelIncompatible, got \(error)")
                }
            }
            let modelErrLog = try String(contentsOf: dstModelErr.appendingPathComponent("rpc.log"), encoding: .utf8)
            #expect(modelErrLog.contains("resume:True"))
            #expect(!modelErrLog.contains("fork"))

            // 3c. R06: `excludeTurns` error + `thread/delete` failure throws `.outcomeUnknown` with ZERO `thread/fork`.
            let dstDeleteFail = root.appendingPathComponent("dst-delete-fail")
            try fm.createDirectory(at: dstDeleteFail, withIntermediateDirectories: true)
            try Data("old-cli-delete-fail".utf8).write(to: dstDeleteFail.appendingPathComponent("mode"))
            do {
                _ = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                } operation: {
                    try await CodexForkClient.liveValue.forkThread(.init(
                        command: fakeCodex.path,
                        targetConfigRoot: dstDeleteFail.path,
                        sourceConfigRoot: src.path,
                        sourceSessionID: srcID,
                        sourceRolloutPath: bigRollout.path,
                        projectPath: proj.path
                    ))
                }
                Issue.record("Expected outcomeUnknown when thread/delete fails during fallback cleanup")
            } catch let error as CodexCrossAccountForkError {
                if case .outcomeUnknown = error { } else {
                    Issue.record("Expected .outcomeUnknown, got \(error)")
                }
            }
            let deleteFailLog = try String(contentsOf: dstDeleteFail.appendingPathComponent("rpc.log"), encoding: .utf8)
            #expect(deleteFailLog.contains("resume:True"))
            #expect(deleteFailLog.contains("delete"))
            #expect(!deleteFailLog.contains("fork"))
        }

        @Test("CodexProviderModelCatalog caches generated catalog by executable and output file vnode stamps and invalidates on edits or deletions")
        func codexProviderModelCatalogVnodeCache() async throws {
            CodexProviderModelCatalog.resetCacheForTesting()
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("ctrlx-codex-cat-cache-\(UUID().uuidString)")
            let stateDir = root.appendingPathComponent("state", isDirectory: true)
            try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: root) }

            let fakeBin = root.appendingPathComponent("codex-bin")
            try Data("#!/bin/sh\necho ok\n".utf8).write(to: fakeBin)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.path)

            let bundled = Data(#"{"models":[{"slug":"t","display_name":"T","description":"T","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"medium","description":"M"}],"model_messages":{"instructions_template":"inst"}}]}"#.utf8)
            let calls = LockIsolated(0)
            let runner = ProcessRunner(
                run: { _, _, _, _ in ProcessResult(exitCode: 0, stdout: Data(), stderr: Data()) },
                runBounded: { _, _, _, _, _ in
                    calls.withValue { $0 += 1 }
                    return ProcessResult(exitCode: 0, stdout: bundled, stderr: Data())
                }
            )
            let profile = CodexProviderProfile(
                id: "or",
                name: "OpenRouter",
                baseURL: "https://openrouter.ai/api/v1",
                model: "openai/gpt-4.1",
                environmentKey: "OR_KEY",
                reasoningEffort: .high
            )

            // 1. First write runs `codex debug models --bundled`; second hits cache.
            let url1 = try await CodexProviderModelCatalog.write(provider: profile, command: fakeBin.path, stateDirectory: stateDir, processRunner: runner)
            #expect(calls.value == 1)
            let url2 = try await CodexProviderModelCatalog.write(provider: profile, command: fakeBin.path, stateDirectory: stateDir, processRunner: runner)
            #expect(url2 == url1)
            #expect(calls.value == 1)

            // 2. Deleting output file invalidates cache.
            try fm.removeItem(at: url1)
            _ = try await CodexProviderModelCatalog.write(provider: profile, command: fakeBin.path, stateDirectory: stateDir, processRunner: runner)
            #expect(calls.value == 2)

            // 3. Modifying provider models invalidates cache.
            let updatedProfile = CodexProviderProfile(
                id: "or",
                name: "OpenRouter",
                baseURL: "https://openrouter.ai/api/v1",
                model: "openai/o3",
                environmentKey: "OR_KEY",
                reasoningEffort: .high
            )
            _ = try await CodexProviderModelCatalog.write(provider: updatedProfile, command: fakeBin.path, stateDirectory: stateDir, processRunner: runner)
            #expect(calls.value == 3)

            // 4. Replacing binary on disk invalidates cache.
            try Data("#!/bin/sh\n# v2\necho ok\n".utf8).write(to: fakeBin, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.path)
            _ = try await CodexProviderModelCatalog.write(provider: updatedProfile, command: fakeBin.path, stateDirectory: stateDir, processRunner: runner)
            #expect(calls.value == 4)

            // 5. R09: Bare `"codex"` resolves via LoginShellPath (matching ProcessRunner.runBounded),
            //    and replacing ONLY the LoginShellPath binary invalidates the cache.
            let pathA = root.appendingPathComponent("path-a", isDirectory: true)
            let pathB = root.appendingPathComponent("path-b", isDirectory: true)
            try fm.createDirectory(at: pathA, withIntermediateDirectories: true)
            try fm.createDirectory(at: pathB, withIntermediateDirectories: true)
            let binA = pathA.appendingPathComponent("codex")
            let binB = pathB.appendingPathComponent("codex")
            try Data("#!/bin/sh\necho a\n".utf8).write(to: binA)
            try Data("#!/bin/sh\necho b\n".utf8).write(to: binB)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binA.path)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binB.path)

            try await withDependencies {
                $0[LoginShellPath.self].resolve = { "\(pathB.path):\(pathA.path)" }
            } operation: {
                _ = try await CodexProviderModelCatalog.write(provider: updatedProfile, command: "codex", stateDirectory: stateDir, processRunner: runner)
                #expect(calls.value == 5)
                _ = try await CodexProviderModelCatalog.write(provider: updatedProfile, command: "codex", stateDirectory: stateDir, processRunner: runner)
                #expect(calls.value == 5)

                try Data("#!/bin/sh\n# upgraded login shell codex\necho b2\n".utf8).write(to: binB, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binB.path)
                _ = try await CodexProviderModelCatalog.write(provider: updatedProfile, command: "codex", stateDirectory: stateDir, processRunner: runner)
                #expect(calls.value == 6)

                // 6. R09 (Round 2 & 3): Deterministic concurrent overwrite race on shared `<providerID>.json`.
                //    A writes profileA, then BEFORE verification, B atomically overwrites the same file with
                //    profileB -> first call MUST fail closed (never return B's catalog to A's launch, never
                //    poison cache); subsequent uncontested write(profileA) succeeds cleanly and hits cache.
                let profileA = CodexProviderProfile(
                    id: "shared-id",
                    name: "Shared",
                    baseURL: "https://a.example.invalid/v1",
                    model: "openai/model-a",
                    environmentKey: "OR_KEY",
                    reasoningEffort: .low
                )
                let profileB = CodexProviderProfile(
                    id: "shared-id",
                    name: "Shared",
                    baseURL: "https://b.example.invalid/v1",
                    model: "openai/model-b",
                    environmentKey: "OR_KEY",
                    reasoningEffort: .high
                )
                let bData = try CodexProviderModelCatalogBuilder.buildCatalogData(
                    fromBundledCatalog: bundled,
                    providerName: profileB.name,
                    modelIDs: profileB.modelIDs,
                    defaultReasoningEffort: profileB.reasoningEffort?.rawValue
                )
                let callsBeforeRace = calls.value
                let expectedSharedURL = stateDir.appendingPathComponent("model-catalogs/shared-id.json")
                do {
                    _ = try await CodexProviderModelCatalog.write(
                        provider: profileA,
                        command: "codex",
                        stateDirectory: stateDir,
                        processRunner: runner,
                        afterWriteForTesting: { url in
                            // Simulate concurrent writer B / CLI atomically replacing the shared file.
                            try bData.write(to: url, options: .atomic)
                        }
                    )
                    Issue.record("Expected CodexProviderModelCatalog.write to fail closed when output was overwritten concurrently")
                } catch {
                    #expect(error.localizedDescription.contains("changed concurrently"))
                }
                #expect(calls.value == callsBeforeRace + 1)
                // Verify B's bytes are indeed on disk before retry (proving the first call rejected mismatched content).
                let overwrittenObj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: expectedSharedURL)) as? [String: Any])
                let overwrittenModels = try #require(overwrittenObj["models"] as? [[String: Any]])
                #expect(overwrittenModels.compactMap { $0["slug"] as? String } == ["openai/model-b"])

                // Retry for profileA MUST miss cache, rewrite profileA cleanly, and verify on disk.
                let sharedURL = try await CodexProviderModelCatalog.write(
                    provider: profileA,
                    command: "codex",
                    stateDirectory: stateDir,
                    processRunner: runner
                )
                #expect(sharedURL == expectedSharedURL)
                #expect(calls.value == callsBeforeRace + 2)
                let finalObj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: sharedURL)) as? [String: Any])
                let finalModels = try #require(finalObj["models"] as? [[String: Any]])
                let finalSlugs = finalModels.compactMap { $0["slug"] as? String }
                #expect(finalSlugs == ["openai/model-a"])
                // Once uncontested, subsequent profileA call hits cache cleanly (preserved path).
                _ = try await CodexProviderModelCatalog.write(
                    provider: profileA,
                    command: "codex",
                    stateDirectory: stateDir,
                    processRunner: runner
                )
                #expect(calls.value == callsBeforeRace + 2)
            }

            // 7. R09 (Round 3 sibling): Relative PATH entry preceding executable conservatively skips caching
            //    (while still verifying output and succeeding).
            let callsBeforeRelative = calls.value
            try await withDependencies {
                $0[LoginShellPath.self].resolve = { "./rel-bin:\(pathB.path)" }
            } operation: {
                _ = try await CodexProviderModelCatalog.write(provider: updatedProfile, command: "codex", stateDirectory: stateDir, processRunner: runner)
                _ = try await CodexProviderModelCatalog.write(provider: updatedProfile, command: "codex", stateDirectory: stateDir, processRunner: runner)
                #expect(calls.value == callsBeforeRelative + 2)
            }
        }

        @Test("AC-2 / D2: Unconfigured Codex Auto falls back to Official default, honors explicit -c model_provider override without official marker, and fails closed on corrupt registry or removed custom default")
        func unconfiguredCodexOfficialFallbackPassthroughExceptionAndFailClosed() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-ac2-codex-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let boundDir = root.appendingPathComponent("bound", isDirectory: true)
            try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "Work")
            try registry.registerAccount(c1)
            try registry.bindProject(pluginID: "codex", directory: boundDir.path, identifier: c1.id)

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
            } operation: {
                let core = CodexPluginCore()
                try await core.initialize(
                    PluginEnv(
                        pluginRoot: root,
                        stateDir: root,
                        appVersion: "1.0.0",
                        settings: try JSONEncoder().encode(CodexSettings(commandPath: "codex", exportTelemetry: false)),
                        marketplaceSource: root
                    ),
                    host: DummyPluginHost()
                )

                // 1. Unconfigured Auto in unbound dir -> Official default ("openai") with full scrub & pin.
                let official = try #require(try await core.commandForLaunch(projectPath: root.path, providerID: nil))
                #expect(official.args.prefix(2).elementsEqual(["-c", #"model_provider="openai""#]))
                #expect(official.env[AgentProviderEnvironment.markerKey] == CodexSettings.builtInProviderID)
                #expect(official.unsetEnvironment.contains("OPENAI_API_KEY"))
                #expect(official.unsetEnvironment.contains("OPENAI_BASE_URL"))
                #expect(official.unsetEnvironment.contains("CODEX_API_KEY"))
                #expect(official.unsetEnvironment.contains("CODEX_HOME"))

                // 2. Decision 2: Unconfigured Auto with explicit `-c model_provider="custom"` passthrough
                //    preserves user override, scrubs conflicting official env vars, and leaves marker unset.
                let explicitOverride = try #require(try await core.commandForLaunch(
                    projectPath: root.path,
                    providerID: nil,
                    overridingArguments: ["-c", #"model_provider="custom""#, "--search"]
                ))
                #expect(explicitOverride.args == ["-c", #"model_provider="custom""#, "--search"])
                #expect(!explicitOverride.args.contains(#"model_provider="openai""#))
                #expect(explicitOverride.env[AgentProviderEnvironment.markerKey] == nil)
                #expect(explicitOverride.unsetEnvironment.contains(AgentProviderEnvironment.markerKey))
                #expect(explicitOverride.unsetEnvironment.contains("OPENAI_API_KEY"))
                #expect(explicitOverride.unsetEnvironment.contains("OPENAI_BASE_URL"))
                #expect(explicitOverride.unsetEnvironment.contains("CODEX_API_KEY"))
                #expect(explicitOverride.unsetEnvironment.contains("CODEX_HOME"))

                // 3. Preserved path: `--here` project binding still wins over Official default.
                let bound = try #require(try await core.commandForLaunch(projectPath: boundDir.path, providerID: nil))
                #expect(bound.env[AgentProviderEnvironment.markerKey] == c1.providerID)
                #expect(bound.env["CODEX_HOME"] == c1.path)

                // 4. Fail-closed: Deleted custom defaultProviderID MUST throw, never silently switch to Official.
                _ = await core.applySettings(try JSONEncoder().encode(CodexSettings(
                    commandPath: "codex",
                    exportTelemetry: false,
                    defaultProviderID: "removed-custom"
                )))
                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                // 5. Fail-closed: Corrupt accounts.json MUST throw, never silently switch to Official.
                _ = await core.applySettings(try JSONEncoder().encode(CodexSettings(commandPath: "codex", exportTelemetry: false)))
                try Data("{ not valid json".utf8).write(to: registry.accountsFileURL, options: .atomic)
                await #expect(throws: Error.self) {
                    _ = try await core.commandForLaunch(projectPath: boundDir.path, providerID: nil)
                }
            }
        }

        @Test("R01: Corrupt or 0-byte Codex settings fail closed on launch while absent settings uses Official default")
        func r01CorruptAndEmptySettingsFailClosedWhileMissingSettingsUsesOfficialDefault() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-r01-codex-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
            } operation: {
                // 1. Corrupt `providers: {}` must NOT silently fall back to Official "openai".
                let corruptCore = CodexPluginCore()
                try await corruptCore.initialize(
                    PluginEnv(
                        pluginRoot: root,
                        stateDir: root,
                        appVersion: "1.0.0",
                        settings: Data(#"{"default_provider_id":"team","providers":{}}"#.utf8),
                        marketplaceSource: root
                    ),
                    host: DummyPluginHost()
                )
                await #expect(throws: AgentProviderError.self) {
                    _ = try await corruptCore.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                // 2. Non-empty whitespace sentinel (representing existing 0-byte settings.json) fails closed.
                let zeroByteCore = CodexPluginCore()
                try await zeroByteCore.initialize(
                    PluginEnv(
                        pluginRoot: root,
                        stateDir: root,
                        appVersion: "1.0.0",
                        settings: Data(" ".utf8),
                        marketplaceSource: root
                    ),
                    host: DummyPluginHost()
                )
                await #expect(throws: AgentProviderError.self) {
                    _ = try await zeroByteCore.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                // 3. Invalid `applySettings` returns `.error` and keeps fail-closed state; valid `applySettings` recovers.
                let badApply = await corruptCore.applySettings(Data(#"{"default_provider_id":"team","providers":{}}"#.utf8))
                if case .error = badApply {
                    // Expected
                } else {
                    Issue.record("Expected applySettings to reject malformed providers object")
                }
                await #expect(throws: AgentProviderError.self) {
                    _ = try await corruptCore.commandForLaunch(projectPath: root.path, providerID: nil)
                }
                let goodApply = await corruptCore.applySettings(try JSONEncoder().encode(CodexSettings(commandPath: "codex", exportTelemetry: false)))
                if case .applied = goodApply {
                    // Expected
                } else {
                    Issue.record("Expected valid applySettings to succeed")
                }
                let recovered = try #require(try await corruptCore.commandForLaunch(projectPath: root.path, providerID: nil))
                #expect(recovered.env[AgentProviderEnvironment.markerKey] == CodexSettings.builtInProviderID)

                // 4. Fresh install (`Data()`, representing absent settings.json ENOENT) launches Official default cleanly.
                let freshCore = CodexPluginCore()
                try await freshCore.initialize(
                    PluginEnv(
                        pluginRoot: root,
                        stateDir: root,
                        appVersion: "1.0.0",
                        settings: Data(),
                        marketplaceSource: root
                    ),
                    host: DummyPluginHost()
                )
                let freshLaunch = try #require(try await freshCore.commandForLaunch(projectPath: root.path, providerID: nil))
                #expect(freshLaunch.args.prefix(2).elementsEqual(["-c", #"model_provider="openai""#]))
                #expect(freshLaunch.env[AgentProviderEnvironment.markerKey] == CodexSettings.builtInProviderID)

                // 5. R01 (Round 2): Valid boot -> GUI `applySettings` rejection preserves valid state,
                //    while external `reloadSettingsFromDisk` corruption blocks launch until valid reload.
                let badGUISave = await freshCore.applySettings(Data(#"{"default_provider_id":"team","providers":{}}"#.utf8))
                if case .error = badGUISave {
                    // Expected
                } else {
                    Issue.record("Expected GUI applySettings to reject malformed settings")
                }
                let stillWorksAfterGUIRollback = try #require(try await freshCore.commandForLaunch(projectPath: root.path, providerID: nil))
                #expect(stillWorksAfterGUIRollback.env[AgentProviderEnvironment.markerKey] == CodexSettings.builtInProviderID)

                let badExternalReload = await freshCore.reloadSettingsFromDisk(Data(#"{"default_provider_id":"team","providers":{}}"#.utf8))
                if case .error = badExternalReload {
                    // Expected
                } else {
                    Issue.record("Expected external reloadSettingsFromDisk to reject malformed settings")
                }
                await #expect(throws: AgentProviderError.self) {
                    _ = try await freshCore.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                let recoveredExternalReload = await freshCore.reloadSettingsFromDisk(Data("{}".utf8))
                if case .applied = recoveredExternalReload {
                    // Expected
                } else {
                    Issue.record("Expected valid external reload to recover launch")
                }
                let recoveredAgain = try #require(try await freshCore.commandForLaunch(projectPath: root.path, providerID: nil))
                #expect(recoveredAgain.env[AgentProviderEnvironment.markerKey] == CodexSettings.builtInProviderID)
            }
        }

        @Test("R01 (Round 3): Codex external reload provider-sync error blocks launch until valid reload while GUI save failure preserves valid state")
        func r01Round3CodexExternalReloadProviderSyncErrorBlocksLaunchAndPreservesGUIRollback() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-r01-r3-codex-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let badProviderSettings = try JSONEncoder().encode(CodexSettings(
                commandPath: "codex",
                exportTelemetry: false,
                providers: [
                    .init(
                        id: "bad-url",
                        name: "Bad URL",
                        baseURL: "ftp://invalid.example",
                        model: "gpt-5.4",
                        environmentKey: "OPENAI_API_KEY"
                    ),
                ],
                defaultProviderID: "bad-url"
            ))

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[CodexProviderConfigurationClient.self].synchronize = { _, _, profiles in
                    if profiles.contains(where: { $0.baseURL.hasPrefix("ftp://") }) {
                        throw AgentProviderError("Unsupported Codex provider URL scheme.")
                    }
                }
            } operation: {
                let core = CodexPluginCore()
                try await core.initialize(
                    PluginEnv(
                        pluginRoot: root,
                        stateDir: root,
                        appVersion: "1.0.0",
                        settings: Data(),
                        marketplaceSource: root
                    ),
                    host: DummyPluginHost()
                )
                #expect(try await core.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "openai")

                // Preserved path: GUI `applySettings` returns `.error(field: "providers", ...)` without breaking active settings.
                let guiRejected = await core.applySettings(badProviderSettings)
                if case let .error(field, _) = guiRejected {
                    #expect(field == "providers")
                } else {
                    Issue.record("Expected providers error from applySettings")
                }
                #expect(try await core.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "openai")

                // External disk reload with the same provider-sync failure MUST fail closed.
                let reloadRejected = await core.reloadSettingsFromDisk(badProviderSettings)
                if case let .error(field, _) = reloadRejected {
                    #expect(field == "providers")
                } else {
                    Issue.record("Expected providers error from reloadSettingsFromDisk")
                }
                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                // Valid reload recovers launch cleanly.
                let recoveredReload = await core.reloadSettingsFromDisk(Data("{}".utf8))
                if case .applied = recoveredReload {
                    // Expected
                } else {
                    Issue.record("Expected valid reload to recover Codex launch")
                }
                #expect(try await core.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "openai")
            }
        }

        @Test("R5/R7: Codex cross-account fork enforces post-initialize verifyBeforeMutatingCopy and WAL prepare before thread/fork and thread/resume")
        func codexCrossAccountForkReverifiesAuthorizationAfterInitializeBeforeDispatch() async throws {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("ctrlx-codex-r5-init-\(UUID().uuidString)")
            let src = root.appendingPathComponent("src")
            let dstDirect = root.appendingPathComponent("dst-direct")
            let dstFast = root.appendingPathComponent("dst-fast")
            let dstSuccess = root.appendingPathComponent("dst-success")
            let srcSessions = src.appendingPathComponent("sessions/2026/12/31")
            for dir in [srcSessions, dstDirect, dstFast, dstSuccess] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            defer { try? fm.removeItem(at: root) }

            let smallID = "01a29d8c-0000-70f0-a00e-111122223333"
            let smallURL = srcSessions.appendingPathComponent("rollout-2026-12-31T01-00-00-\(smallID).jsonl")
            let smallRaw = """
            {"timestamp":"2026-12-31T01:00:00.000Z","type":"session_meta","payload":{"id":"\(smallID)"}}
            {"timestamp":"2026-12-31T01:00:01.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"hello"}]}}
            """ + "\n"
            try Data(smallRaw.utf8).write(to: smallURL)

            let paginatedID = "01a29d8c-0000-70f0-a00e-444455556666"
            let paginatedURL = srcSessions.appendingPathComponent("rollout-2026-12-31T01-01-00-\(paginatedID).jsonl")
            let paginatedRaw = """
            {"ordinal":0,"timestamp":"2026-12-31T01:01:00.000Z","type":"session_meta","payload":{"id":"\(paginatedID)","session_id":"\(paginatedID)","history_mode":"paginated"}}
            {"ordinal":1,"timestamp":"2026-12-31T01:01:01.000Z","type":"event_msg","payload":{"type":"item_completed","thread_id":"\(paginatedID)","turn_id":"t1","item":{"type":"UserMessage","id":"u1","content":[{"type":"text","text":"hi","text_elements":[]}]}}}
            """ + "\n"
            try Data(paginatedRaw.utf8).write(to: paginatedURL)

            let childID = "01a29d8c-0000-70f0-a00e-777788889999"
            let rpcLogURL = root.appendingPathComponent("rpc.log")
            let fakeCodex = root.appendingPathComponent("fake-codex-r5")
            let script = """
            #!/usr/bin/env python3
            import json, sys
            log_path = \(String(reflecting: rpcLogURL.path))
            for line in sys.stdin:
                msg = json.loads(line)
                m = msg.get("method")
                with open(log_path, "a") as lf:
                    lf.write(f"{m}\\n")
                if m == "initialize":
                    print(json.dumps({"id": msg["id"], "result": {}}), flush=True)
                elif m == "thread/fork":
                    print(json.dumps({"id": msg["id"], "result": {"thread": {"id": \(String(reflecting: childID))}}}), flush=True)
                elif m == "thread/resume":
                    tid = msg["params"]["threadId"]
                    print(json.dumps({"id": msg["id"], "result": {"thread": {"id": tid}}}), flush=True)
            """
            try Data(script.utf8).write(to: fakeCodex)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCodex.path)

            // 1. Small (< 512 KiB) non-paginated rollout -> direct `thread/fork`:
            //    Revoking authorization after `initialize` aborts with 0 `thread/fork` RPCs and 0 WAL writes!
            let directPrepareCalls = LockIsolated(0)
            let directTracker = AgentForkCopyTracker(
                beforeMutatingCopy: { throw AgentForkError("Room member removed during Codex initialize") },
                prepareMutatingCopy: { directPrepareCalls.withValue { $0 += 1 } }
            )
            do {
                _ = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                } operation: {
                    try await AgentForkCopyTracker.$current.withValue(directTracker) {
                        try await CodexForkClient.liveValue.forkThread(CodexForkRequest(
                            command: fakeCodex.path,
                            targetConfigRoot: dstDirect.path,
                            sourceConfigRoot: src.path,
                            sourceSessionID: smallID,
                            sourceRolloutPath: smallURL.path,
                            projectPath: root.path,
                            model: nil,
                            effort: nil
                        ))
                    }
                }
                Issue.record("Expected post-initialize revocation to block thread/fork")
            } catch {
                #expect(error.localizedDescription.contains("Room member removed"))
            }
            #expect(directPrepareCalls.value == 0)
            let directLog = try String(contentsOf: rpcLogURL, encoding: .utf8)
            #expect(directLog.contains("initialize"))
            #expect(!directLog.contains("thread/fork"))

            // 1b. Synchronous authorization check after WAL write blocks `thread/fork` cleanly!
            try Data().write(to: rpcLogURL)
            let syncFailPrepareCalls = LockIsolated(0)
            let syncFailTracker = AgentForkCopyTracker(
                beforeMutatingCopy: { },
                prepareMutatingCopy: { syncFailPrepareCalls.withValue { $0 += 1 } },
                checkCopyStillAuthorized: { throw AgentForkError("Synchronous permit revoked after WAL") }
            )
            do {
                _ = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                } operation: {
                    try await AgentForkCopyTracker.$current.withValue(syncFailTracker) {
                        try await CodexForkClient.liveValue.forkThread(CodexForkRequest(
                            command: fakeCodex.path,
                            targetConfigRoot: dstDirect.path,
                            sourceConfigRoot: src.path,
                            sourceSessionID: smallID,
                            sourceRolloutPath: smallURL.path,
                            projectPath: root.path,
                            model: nil,
                            effort: nil
                        ))
                    }
                }
                Issue.record("Expected synchronous permit check to block thread/fork")
            } catch {
                #expect(error.localizedDescription.contains("Synchronous permit revoked"))
            }
            #expect(syncFailPrepareCalls.value == 1)
            let syncFailLog = try String(contentsOf: rpcLogURL, encoding: .utf8)
            #expect(syncFailLog.contains("initialize"))
            #expect(!syncFailLog.contains("thread/fork"))

            // 2a. R7: Paginated fast path stages `.tmp` and runs WAL `prepareForMutatingCopy` BEFORE
            //     moving to formal `rollout-*.jsonl`. Rejecting at WAL leaves 0 `.jsonl`, 0 `.tmp`, 0 RPCs!
            try Data().write(to: rpcLogURL)
            let dstFastPreWAL = root.appendingPathComponent("dst-fast-prewal")
            try fm.createDirectory(at: dstFastPreWAL, withIntermediateDirectories: true)
            let formalFilesDuringWAL = LockIsolated<[String]>([])
            let preWALTracker = AgentForkCopyTracker(
                beforeMutatingCopy: { },
                prepareMutatingCopy: {
                    let formal = (try? FileManager.default.subpathsOfDirectory(atPath: dstFastPreWAL.path))?.filter { $0.hasSuffix(".jsonl") } ?? []
                    formalFilesDuringWAL.setValue(formal)
                    throw AgentForkError("WAL refused revoked workflow before committing rollout")
                }
            )
            do {
                _ = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                } operation: {
                    try await AgentForkCopyTracker.$current.withValue(preWALTracker) {
                        try await CodexForkClient.liveValue.forkThread(CodexForkRequest(
                            command: fakeCodex.path,
                            targetConfigRoot: dstFastPreWAL.path,
                            sourceConfigRoot: src.path,
                            sourceSessionID: paginatedID,
                            sourceRolloutPath: paginatedURL.path,
                            projectPath: root.path,
                            model: nil,
                            effort: nil
                        ))
                    }
                }
                Issue.record("Expected WAL rejection to abort before staging commit")
            } catch {
                #expect(error.localizedDescription.contains("WAL refused revoked workflow"))
            }
            #expect(formalFilesDuringWAL.value.isEmpty)
            let preWALLeftovers = (try? fm.subpathsOfDirectory(atPath: dstFastPreWAL.path))?.filter {
                $0.hasSuffix(".jsonl") || $0.hasSuffix(".tmp")
            } ?? []
            #expect(preWALLeftovers.isEmpty)
            let preWALLog = try String(contentsOf: rpcLogURL, encoding: .utf8)
            #expect(preWALLog.isEmpty)

            // 2b. R5/R7: Paginated rollout -> fast `thread/resume` path:
            //     WAL persists BEFORE formal rollout commit; revoking authorization DURING `initialize`
            //     (2nd verify call) still had WAL persisted (protecting crash), aborts with 0 `thread/resume`
            //     RPCs, and unlinks the formal cloned rollout file cleanly!
            try Data().write(to: rpcLogURL)
            let fastVerifyCalls = LockIsolated(0)
            let fastPrepareCalls = LockIsolated(0)
            let formalDuringFastWAL = LockIsolated<[String]>([])
            let fastTracker = AgentForkCopyTracker(
                beforeMutatingCopy: {
                    let count = fastVerifyCalls.withValue {
                        $0 += 1
                        return $0
                    }
                    if count >= 2 {
                        throw AgentForkError("Delegation revoked during Codex resume initialize")
                    }
                },
                prepareMutatingCopy: {
                    let formal = (try? FileManager.default.subpathsOfDirectory(atPath: dstFast.path))?.filter { $0.hasSuffix(".jsonl") } ?? []
                    formalDuringFastWAL.setValue(formal)
                    fastPrepareCalls.withValue { $0 += 1 }
                }
            )
            do {
                _ = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                } operation: {
                    try await AgentForkCopyTracker.$current.withValue(fastTracker) {
                        try await CodexForkClient.liveValue.forkThread(CodexForkRequest(
                            command: fakeCodex.path,
                            targetConfigRoot: dstFast.path,
                            sourceConfigRoot: src.path,
                            sourceSessionID: paginatedID,
                            sourceRolloutPath: paginatedURL.path,
                            projectPath: root.path,
                            model: nil,
                            effort: nil
                        ))
                    }
                }
                Issue.record("Expected post-initialize revocation to block thread/resume")
            } catch {
                #expect(error.localizedDescription.contains("Delegation revoked"))
            }
            #expect(formalDuringFastWAL.value.isEmpty)
            #expect(fastPrepareCalls.value == 1)
            #expect(fastTracker.didPrepareMutatingCopy)
            let fastLog = try String(contentsOf: rpcLogURL, encoding: .utf8)
            #expect(fastLog.contains("initialize"))
            #expect(!fastLog.contains("thread/resume"))
            let leftoverFiles = (try? fm.subpathsOfDirectory(atPath: dstFast.path))?.filter {
                $0.hasSuffix(".jsonl") || $0.hasSuffix(".tmp")
            } ?? []
            #expect(leftoverFiles.isEmpty)

            // 2c. R7: Large (>= 512 KiB) non-paginated fast path ALSO stages `.tmp` and runs WAL
            //     BEFORE exposing any formal `rollout-*.jsonl`, then succeeds cleanly!
            try Data().write(to: rpcLogURL)
            let dstLarge = root.appendingPathComponent("dst-large")
            try fm.createDirectory(at: dstLarge, withIntermediateDirectories: true)
            let largeID = "01a29d8c-0000-70f0-a00e-555566667777"
            let largeURL = srcSessions.appendingPathComponent("rollout-2026-12-31T01-02-00-\(largeID).jsonl")
            let largePad = String(repeating: "x", count: 560 * 1_024)
            let largeRaw = """
            {"timestamp":"2026-12-31T01:02:00.000Z","type":"session_meta","payload":{"id":"\(largeID)"}}
            {"timestamp":"2026-12-31T01:02:01.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"\(largePad)"}]}}
            """ + "\n"
            try Data(largeRaw.utf8).write(to: largeURL)
            let largeFormalDuringWAL = LockIsolated<[String]>([])
            let largePrepareCalls = LockIsolated(0)
            let largeTracker = AgentForkCopyTracker(
                beforeMutatingCopy: { },
                prepareMutatingCopy: {
                    let formal = (try? FileManager.default.subpathsOfDirectory(atPath: dstLarge.path))?.filter { $0.hasSuffix(".jsonl") } ?? []
                    largeFormalDuringWAL.setValue(formal)
                    largePrepareCalls.withValue { $0 += 1 }
                }
            )
            let largeForkedID = try await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
            } operation: {
                try await AgentForkCopyTracker.$current.withValue(largeTracker) {
                    try await CodexForkClient.liveValue.forkThread(CodexForkRequest(
                        command: fakeCodex.path,
                        targetConfigRoot: dstLarge.path,
                        sourceConfigRoot: src.path,
                        sourceSessionID: largeID,
                        sourceRolloutPath: largeURL.path,
                        projectPath: root.path,
                        model: nil,
                        effort: nil
                    ))
                }
            }
            #expect(largeForkedID != largeID)
            #expect(largeFormalDuringWAL.value.isEmpty)
            #expect(largePrepareCalls.value == 1)
            let largeLog = try String(contentsOf: rpcLogURL, encoding: .utf8)
            #expect(largeLog.contains("thread/resume"))

            // 3. Preserved path: authorized direct `thread/fork` runs WAL once and succeeds!
            try Data().write(to: rpcLogURL)
            let successPrepareCalls = LockIsolated(0)
            let successTracker = AgentForkCopyTracker(
                beforeMutatingCopy: { },
                prepareMutatingCopy: { successPrepareCalls.withValue { $0 += 1 } }
            )
            let forkedID = try await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
            } operation: {
                try await AgentForkCopyTracker.$current.withValue(successTracker) {
                    try await CodexForkClient.liveValue.forkThread(CodexForkRequest(
                        command: fakeCodex.path,
                        targetConfigRoot: dstSuccess.path,
                        sourceConfigRoot: src.path,
                        sourceSessionID: smallID,
                        sourceRolloutPath: smallURL.path,
                        projectPath: root.path,
                        model: nil,
                        effort: nil
                    ))
                }
            }
            #expect(forkedID == childID)
            #expect(successPrepareCalls.value == 1)
            #expect(successTracker.didPrepareMutatingCopy)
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
