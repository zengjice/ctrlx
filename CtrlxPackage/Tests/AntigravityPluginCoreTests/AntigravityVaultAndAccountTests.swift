import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore
#if os(macOS)
    import CtrlxVaultCore
    import CtrlxVaultProtocol
#endif

#if os(macOS)
    private actor VaultFixtureSidecar: PluginMaintenanceExecutableOverriding {
        let command: String
        var installStatusCalls: [String?] = []
        var pinnedInstallStatusCommands: [String?] = []
        var pinnedInstallCommands: [String?] = []
        var pinnedUninstallCommands: [String?] = []
        var appliedCommandPaths: [String] = []
        var initializeCalls = 0
        init(command: String = "/fixture/agy") {
            self.command = command
        }

        func initialize(_: PluginEnv, host _: any PluginHost) {
            initializeCalls += 1
        }
        func handleIngress(_: IngressFrame) -> PluginEvent? { nil }
        func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
        func refreshProjects() { }
        func commandForLaunch(projectPath _: String) -> LaunchCommand? {
            LaunchCommand(
                command: command,
                args: AntigravityPluginCore.terminalLaunchArguments + ["--mode", "auto"],
                env: [:]
            )
        }

        func install(configRoot: String?) -> InstallResult {
            install(configRoot: configRoot, commandPath: nil)
        }

        func install(configRoot _: String?, commandPath: String?) -> InstallResult {
            pinnedInstallCommands.append(commandPath)
            return .alreadyInstalled
        }

        func uninstall(configRoot: String?) {
            uninstall(configRoot: configRoot, commandPath: nil)
        }

        func uninstall(configRoot _: String?, commandPath: String?) {
            pinnedUninstallCommands.append(commandPath)
        }

        func installStatus(configRoot: String?) -> PluginInstallStatus {
            installStatus(configRoot: configRoot, commandPath: nil)
        }

        func installStatus(configRoot: String?, commandPath: String?) -> PluginInstallStatus {
            installStatusCalls.append(configRoot)
            pinnedInstallStatusCommands.append(commandPath)
            return .installed(version: "0.2.17")
        }
        func applySettings(_ raw: Data) -> SettingsResult {
            if let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
               let path = obj["command_path"] as? String {
                appliedCommandPaths.append(path)
            }
            return .applied
        }
        func shutdown() { }
    }

    private actor DummyAntigravityTestHost: PluginHost {
        func emit(_: PluginEvent) async { }
        func emit(_: PluginEvent, origin _: PluginEventOrigin?) async { }
        func setProjects(_: [AgentProject]) async { }
        func sendText(sessionID _: String, _: String) async { }
        func sendKeys(sessionID _: String, _: [TmuxKey]) async { }
        func log(_: LogLine) async { }
        func agentPanesIfAvailable() async -> [String]? { nil }
        func eventOrigin(paneID _: String) async -> PluginEventOrigin? { nil }
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int = 0
        func increment() -> Int { lock.withLock { value += 1; return value } }
        var count: Int { lock.withLock { value } }
    }

    struct AntigravityVaultAndAccountTests {
        private func makeTempDir(_ prefix: String) throws -> URL {
            let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        private func usageJSON(remaining: Double = 0.72) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "command": [
                    "name": "usage",
                    "data": [
                        "groups": [[
                            "name": "Pro",
                            "buckets": [[
                                "id": "model-pool",
                                "name": "Models",
                                "window": "5h",
                                "remaining_fraction": remaining,
                                "reset_time": "2026-12-25T12:00:00Z",
                            ]],
                        ]],
                    ],
                ],
            ])
        }

        // MARK: - D01 / D02: Managed Google Subscriptions, Isolation Proof & Precedence

        @Test("Managed Google accounts isolate --gemini_dir + file tokens and scrub Default env (D01/D02)")
        func managedGoogleAccountIsolationAndDefaultScrubbing() async throws {
            let root = try makeTempDir("cx-agy-iso")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            var g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Work Google")
            g1.accountHint = "work@example.test"
            g1.accountIdentityKey = "google::work@example.test"
            try registry.registerAccount(g1)
            let g1Path = g1.path

            let settings = AntigravitySettings(commandPath: "/fixture/agy")
            let settingsData = try JSONEncoder().encode(settings)

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    #expect(args == ["--version"])
                    return .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data())
                }
                $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in }
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
                _ = await core.applySettings(settingsData)

                let options = await core.providerOptions()
                #expect(options.contains(where: { $0.id == "google" }))
                #expect(options.contains(where: { $0.id == "google:g1" && $0.name == "Google · Work Google" }))
                #expect(!options.contains(where: { $0.id == "adc" }))

                // 1. Managed account launch: prepends --gemini_dir g1, sets file token storage & scrubs API keys.
                let managed = try #require(try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "google:g1"))
                #expect(managed.args.prefix(2) == ["--gemini_dir", g1Path])
                #expect(managed.args.contains("--no-server"))
                #expect(managed.env["ANTIGRAVITY_GEMINI_DIR"] == g1Path)
                #expect(managed.env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1")
                #expect(managed.env[AgentProviderEnvironment.markerKey] == "google:g1")
                for scrubbed in ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL", "AGY_ADC_AUTH", "AGY_UNIFIED_LOGIN"] {
                    #expect(managed.unsetEnvironment.contains(scrubbed))
                }

                // 2. Default Google ("google" and legacy "cli") omits --gemini_dir and strips managed env vars.
                for selector in ["google", "cli"] {
                    let def = try #require(try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: selector))
                    #expect(!def.args.contains("--gemini_dir"))
                    #expect(def.unsetEnvironment.contains("ANTIGRAVITY_GEMINI_DIR"))
                    #expect(def.unsetEnvironment.contains("AGY_CLI_FORCE_FILE_TOKEN_STORAGE"))
                    #expect(def.unsetEnvironment.contains("GEMINI_API_KEY"))
                    #expect(def.unsetEnvironment.contains("GOOGLE_API_KEY"))
                    #expect(def.unsetEnvironment.contains("GOOGLE_GEMINI_BASE_URL"))
                    #expect(def.env[AgentProviderEnvironment.markerKey] == "google")
                }

                // 3. Project binding (`--here`) wins over global default when providerID == nil.
                try registry.bindProject(pluginID: "antigravity", directory: "/tmp/bound-proj", identifier: "g1")
                let bound = try #require(try await core.commandForLaunch(projectPath: "/tmp/bound-proj/sub", providerID: nil))
                #expect(bound.args.prefix(2) == ["--gemini_dir", g1Path])
                #expect(bound.env[AgentProviderEnvironment.markerKey] == "google:g1")
            }
        }

        @Test("Failed isolation probe blocks managed operations while preserving directories and never falling back (D01)")
        func failedIsolationBlocksManagedOperationsAndPreservesFiles() async throws {
            let root = try makeTempDir("cx-agy-iso-fail")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Work")
            try registry.registerAccount(g1)
            let markerFile = URL(fileURLWithPath: g1.path).appendingPathComponent("keep-history.txt")
            try Data("precious-history".utf8).write(to: markerFile)

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data()) }
                $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in
                    throw VaultError.processFailure("Isolation probe failed: binary ignored --gemini_dir")
                }
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
                await #expect(throws: VaultError.self) {
                    _ = try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "google:g1")
                }
                // Managed directory and user files remain completely untouched on disk.
                #expect(FileManager.default.fileExists(atPath: markerFile.path))
                let preserved = try String(contentsOf: markerFile, encoding: .utf8)
                #expect(preserved == "precious-history")
            }
        }

        @Test("Newer agy version (1.7.0) is admitted only when empirically verified for isolation")
        func newerVersionGatedByEmpiricalIsolation() async throws {
            let root = try makeTempDir("cx-agy-17")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Work")
            try registry.registerAccount(g1)

            // 1. Unverified 1.7.0 rejected.
            await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.7.0\n".utf8), stderr: Data()) }
                $0[AntigravityAccountProbeClient.self].supportsIsolatedNewerVersion = { _, _ in false }
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
                await #expect(throws: AgentResumeConfigurationError.self) {
                    _ = try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "google:g1")
                }
            }

            // 2. Empirically verified 1.7.0 accepted.
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.7.0\n".utf8), stderr: Data()) }
                $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in }
                $0[AntigravityAccountProbeClient.self].supportsIsolatedNewerVersion = { _, _ in true }
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
                let launch = try #require(try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "google:g1"))
                #expect(launch.args.prefix(2) == ["--gemini_dir", g1.path])
                #expect(launch.args.contains("--no-server"))
            }
        }

        // MARK: - D03 / D06: Tier-3 Vault Proxy, overridingArguments, applyingLaunchModel & Resume customModelsConfig

        @Test("Vault custom Gemini API Provider uses CtrlXVault proxy, supports customModelsConfig, protects overridingArguments and strips on Resume (D03/D06)")
        func vaultCustomGeminiProviderOverridingArgsAndResume() async throws {
            let root = try makeTempDir("cx-agy-vault")
            defer { try? FileManager.default.removeItem(at: root) }
            let helper = root.appendingPathComponent("CtrlXVault")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)

            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let gwProfile = AntigravityProviderProfile(
                id: "gw",
                name: "Gemini Gateway",
                baseURL: "https://gemini-gw.example/api",
                model: "gemini-2.5-pro",
                models: ["gemini-2.5-flash"],
                environmentKey: "GEMINI_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue,
                customModelsEnabled: true
            )
            let localProfile = AntigravityProviderProfile(
                id: "local",
                name: "Local Proxy",
                baseURL: "http://127.0.0.1:8787",
                model: "local-gemini",
                environmentKey: "GEMINI_API_KEY",
                storageMode: VaultProviderStorageMode.directLoopback.rawValue
            )
            let settings = AntigravitySettings(commandPath: "/fixture/agy", providers: [gwProfile, localProfile])
            let settingsData = try JSONEncoder().encode(settings)
            let sessionID = "11111111-1111-4111-8111-111111111111"

            try await withDependencies {
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self].resolveBinaryURL = { helper }
                $0[SecretsService.self] = .inMemory()
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[AntigravitySessionClient.self].verify = { _, _ in }
                $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data()) }
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
                let applyResult = await core.applySettings(settingsData)
                if case let .error(_, msg) = applyResult {
                    Issue.record("Unexpected settings rejection: \(msg)")
                }

                // 1. Vault provider launches through CtrlXVault proxy with placeholder endpoint & zero plaintext keys.
                let launch = try #require(try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "gw"))
                #expect(launch.command == helper.path)
                let unwrapped = try #require(VaultLaunchSpec.unwrapProxyInvocation(command: launch.command, arguments: launch.args))
                #expect(unwrapped.command == "/fixture/agy")
                #expect(launch.args.contains("--plugin") && launch.args.contains("antigravity"))
                #expect(launch.args.contains("--provider") && launch.args.contains("gw"))
                #expect(launch.args.contains("--expect-url") && launch.args.contains("https://gemini-gw.example/api"))
                #expect(launch.args.contains("--env-key") && launch.args.contains("GEMINI_API_KEY"))
                #expect(launch.args.contains("--base-url-env") && launch.args.contains("GOOGLE_GEMINI_BASE_URL"))
                #expect(launch.env["GEMINI_API_KEY"] == nil)
                #expect(launch.env[AgentProviderEnvironment.markerKey] == "gw")
                // Brand-new custom API session uses default ~/.gemini.
                #expect(launch.unsetEnvironment.contains("ANTIGRAVITY_GEMINI_DIR"))
                #expect(launch.unsetEnvironment.contains("AGY_CLI_FORCE_FILE_TOKEN_STORAGE"))
                // customModelsConfig uses agy's native customModels map, never raw secrets.
                #expect(launch.args.contains(where: { $0.contains("customModelsConfig") && $0.contains("gemini-api:\\/\\/gemini-2.5-pro") }))
                #expect(launch.args.contains("--model") && launch.args.contains("gemini-2.5-pro"))

                // 2. D03: applyingLaunchModel modifies inner `agy` args inside the CtrlXVault wrapper.
                let modelChanged = try core.applyingLaunchModel(.init(model: "gemini-2.5-flash", effort: "high"), to: launch)
                #expect(modelChanged.command == helper.path)
                let sep = try #require(modelChanged.args.firstIndex(of: "--"))
                let innerAfterModel = Array(modelChanged.args[(sep + 2)...])
                #expect(innerAfterModel.contains("--model") && innerAfterModel.contains("gemini-2.5-flash"))
                #expect(innerAfterModel.contains("--effort") && innerAfterModel.contains("high"))
                #expect(!Array(modelChanged.args[..<sep]).contains("--model"))

                // 3. D03: overridingArguments preserves Vault wrapper and rejects conflicting --gemini_dir / modelProvider.
                let overridden = try #require(try await core.commandForLaunch(
                    projectPath: "/tmp/proj",
                    providerID: "gw",
                    overridingArguments: ["--mode", "plan"]
                ))
                #expect(overridden.command == helper.path)
                #expect(overridden.args.contains("plan"))

                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForLaunch(
                        projectPath: "/tmp/proj",
                        providerID: "gw",
                        overridingArguments: ["--gemini_dir", "/tmp/evil"]
                    )
                }
                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForLaunch(
                        projectPath: "/tmp/proj",
                        providerID: "gw",
                        overridingArguments: ["--settings", #"{"modelProvider":""}"#]
                    )
                }

                // 4. D06: Resume strips customModelsConfig from persisted descriptor, then rebuilds Vault proxy cleanly.
                let liveInnerArgs = [
                    "--no-server",
                    "--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","customModelsConfig":{"customModels":{"gemini-2.5-pro":{"label":"gemini-2.5-pro","modelName":"gemini-api://gemini-2.5-pro"}}},"modelProvider":"gemini","showFeedbackSurvey":false}"#,
                    "--model", "gemini-2.5-pro",
                ]
                let invocation = AgentResumeInvocation(
                    executable: "/fixture/agy",
                    arguments: liveInnerArgs,
                    providerID: "gw",
                    version: "1.6.4",
                    processVersion: "1.6.4"
                )
                let descriptor = try await core.recoveryDescriptor(sessionID: sessionID, projectPath: "/tmp/proj", invocation: invocation)
                let descriptorData = try JSONEncoder().encode(descriptor)
                let encodedDescriptor = try #require(String(bytes: descriptorData, encoding: .utf8))
                #expect(!encodedDescriptor.contains("customModelsConfig"))
                #expect(descriptor.providerID == "gw")

                let resumed = try await core.commandForResume(descriptor)
                #expect(resumed.command.command == helper.path)
                #expect(resumed.command.args.contains(where: { $0.contains("customModelsConfig") && $0.contains("gemini-api:\\/\\/gemini-2.5-pro") }))
                #expect(resumed.command.args.suffix(2) == ["--conversation", sessionID])

                // 5. Loopback custom provider runs directly without CtrlXVault.
                let localLaunch = try #require(try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "local"))
                #expect(localLaunch.command == "/fixture/agy")
                #expect(localLaunch.env["GOOGLE_GEMINI_BASE_URL"] == "http://127.0.0.1:8787")
                #expect(localLaunch.env["GEMINI_API_KEY"] == "local-loopback")
            }
        }

        // MARK: - D05: Same-Root Native Fork, Cross-Root Zero-Side-Effect Rejection & 3-Tier Model Policies

        @Test("Native Fork allows g1->g1 & g1->API/ADC, rejects cross-account pre-ACP with --context guidance, supports 3-tier policies and recovery (D05)")
        func managedRootNativeForkCrossRootRejectionAndPolicies() async throws {
            let root = try makeTempDir("cx-agy-fork")
            defer { try? FileManager.default.removeItem(at: root) }
            let helper = root.appendingPathComponent("CtrlXVault")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Work")
            let g2 = try registry.allocateAccount(pluginID: "antigravity", alias: "Personal")
            try registry.registerAccount(g1)
            try registry.registerAccount(g2)
            let g1Path = g1.path

            let gwProfile = AntigravityProviderProfile(
                id: "gw",
                name: "Gateway",
                baseURL: "https://gw.example",
                model: "gemini-2.5-pro",
                environmentKey: "GEMINI_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let settingsData = try JSONEncoder().encode(AntigravitySettings(commandPath: "/fixture/agy", providers: [gwProfile]))
            let parent = "11111111-1111-4111-8111-111111111111"
            let child = "22222222-2222-4222-8222-222222222222"
            let acpCalls = LockedFlag()

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultHelperClient.self].resolveBinaryURL = { helper }
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[AntigravitySessionClient.self].verify = { _, _ in }
                $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in }
                $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data()) }
                $0[AntigravityACPClient.self].fork = { _, acpRoot, sessionID, _ in
                    _ = acpCalls.increment()
                    #expect(sessionID == parent)
                    let env = AntigravityACPClient.environmentOverride
                    if acpRoot == g1Path {
                        #expect(env?["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1")
                        #expect(env?["ANTIGRAVITY_GEMINI_DIR"] == g1Path)
                    } else {
                        #expect(env?["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == nil)
                        #expect(env?["ANTIGRAVITY_GEMINI_DIR"] == nil)
                    }
                    return child
                }
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
                _ = await core.applySettings(settingsData)

                let g1Source = AgentResumeInvocation(
                    executable: "/fixture/agy",
                    arguments: ["--gemini_dir", g1Path, "--no-server", "--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#, "--model", "gemini-2.5-pro", "--effort", "high"],
                    configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": g1Path],
                    providerID: "google:g1",
                    version: "1.6.4",
                    processVersion: "1.6.4"
                )
                let defaultSource = AgentResumeInvocation(
                    executable: "/fixture/agy",
                    arguments: ["--no-server", "--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#],
                    configurationRoots: [:],
                    providerID: "google",
                    version: "1.6.4",
                    processVersion: "1.6.4"
                )

                // 1. Prepare-phase nil target on managed g1 MUST succeed so Fork panel can open (D05).
                try await core.validateFork(
                    sessionID: parent,
                    projectPath: "/tmp/proj",
                    locatingWith: g1Source,
                    inheriting: false,
                    targetProviderID: nil,
                    modelOptions: nil
                )
                #expect(acpCalls.count == 0)

                // 2. Cross-account pairs rejected with ZERO ACP side effects and --context guidance.
                for (src, target) in [(g1Source, "google"), (g1Source, "google:g2"), (defaultSource, "google:g1")] {
                    do {
                        try await core.validateFork(
                            sessionID: parent,
                            projectPath: "/tmp/proj",
                            locatingWith: src,
                            inheriting: false,
                            targetProviderID: target,
                            modelOptions: nil
                        )
                        Issue.record("Expected cross-account rejection for target \(target)")
                    } catch {
                        #expect(error.localizedDescription.contains("--context") || error.localizedDescription.contains("Context Fork"))
                    }
                    await #expect(throws: Error.self) {
                        _ = try await core.commandForFork(
                            sessionID: parent,
                            projectPath: "/tmp/proj",
                            targetProviderID: target,
                            locatingWith: src
                        )
                    }
                }
                #expect(acpCalls.count == 0)

                // 3. Invalid model/effort rejected pre-ACP.
                await #expect(throws: Error.self) {
                    try await core.validateFork(
                        sessionID: parent,
                        projectPath: "/tmp/proj",
                        locatingWith: g1Source,
                        inheriting: false,
                        targetProviderID: "google:g1",
                        modelOptions: .init(policy: .custom, selection: .init(model: "-bad-flag", effort: nil))
                    )
                }
                #expect(acpCalls.count == 0)

                // 4. g1 -> g1 with custom model policy succeeds via ACP and produces complete recovery info.
                let sameRootCustom = try await core.commandForFork(
                    sessionID: parent,
                    projectPath: "/tmp/proj",
                    targetProviderID: "google:g1",
                    locatingWith: g1Source,
                    modelOptions: .init(policy: .custom, selection: .init(model: "gemini-2.5-flash", effort: "low"))
                )
                #expect(acpCalls.count == 1)
                #expect(sameRootCustom.command.args.prefix(2) == ["--gemini_dir", g1Path])
                #expect(sameRootCustom.command.args.contains("gemini-2.5-flash"))
                #expect(sameRootCustom.command.args.contains("low"))
                #expect(sameRootCustom.command.args.suffix(2) == ["--conversation", child])
                let created = try #require(sameRootCustom.createdSession)
                #expect(created.pluginID == "antigravity")
                #expect(created.sessionID == child)
                #expect(created.targetConfigRoot == g1Path)
                #expect(created.targetUsesDefaultRoot == false)
                #expect(created.recoveryCommand.contains("--gemini_dir"))
                #expect(created.recoveryCommand.contains("AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1"))
                #expect(created.recoveryCommand.contains(child))

                // 4b. Inherit Source falls back to startup --model / --effort when live modelSelection is nil.
                let sameRootInheritStartup = try await core.commandForFork(
                    sessionID: parent,
                    projectPath: "/tmp/proj",
                    targetProviderID: "google:g1",
                    locatingWith: g1Source,
                    modelOptions: .init(policy: .inheritSource)
                )
                #expect(acpCalls.count == 2)
                #expect(sameRootInheritStartup.command.args.contains("gemini-2.5-pro"))
                #expect(sameRootInheritStartup.command.args.contains("high"))

                // 5. g1 -> Vault API provider keeps g1 history root and emits directly runnable zero-secret CtrlXVault recovery.
                let g1ToVault = try await core.commandForFork(
                    sessionID: parent,
                    projectPath: "/tmp/proj",
                    targetProviderID: "gw",
                    locatingWith: g1Source,
                    modelOptions: .init(policy: .targetDefault)
                )
                #expect(acpCalls.count == 3)
                #expect(g1ToVault.command.command == helper.path)
                #expect(g1ToVault.command.args.contains("--gemini_dir") && g1ToVault.command.args.contains(g1Path))
                #expect(g1ToVault.createdSession?.recoveryCommand.contains(helper.path) == true)
                #expect(g1ToVault.createdSession?.recoveryCommand.contains("--gemini_dir") == true)
                #expect(g1ToVault.createdSession?.recoveryCommand.contains("AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1") == true)

                // 5b. R18: Default -> Vault API provider ALSO pins recovery directly to the
                // zero-secret absolute-path `CtrlXVault proxy` command (unsetting managed env
                // vars and never bouncing through `ctrlx agent run`, which could downgrade if
                // Vault metadata is later removed).
                let defToVault = try await core.commandForFork(
                    sessionID: parent,
                    projectPath: "/tmp/proj",
                    targetProviderID: "gw",
                    locatingWith: defaultSource,
                    modelOptions: .init(policy: .targetDefault)
                )
                #expect(acpCalls.count == 4)
                let defVaultRecovery = try #require(defToVault.createdSession?.recoveryCommand)
                #expect(defVaultRecovery.contains("'\(helper.path)' 'proxy'"))
                #expect(defVaultRecovery.contains("-u ANTIGRAVITY_GEMINI_DIR"))
                #expect(!defVaultRecovery.contains("--gemini_dir"))
                #expect(!defVaultRecovery.contains("ctrlx agent run"))

                // 6. g1 -> ADC keeps g1 history root.
                let g1ToADC = try await core.commandForFork(
                    sessionID: parent,
                    projectPath: "/tmp/proj",
                    targetProviderID: "adc",
                    locatingWith: g1Source,
                    modelOptions: .init(policy: .targetDefault)
                )
                #expect(acpCalls.count == 5)
                #expect(g1ToADC.command.env["AGY_ADC_AUTH"] == "true")
                #expect(g1ToADC.command.args.prefix(2) == ["--gemini_dir", g1Path])
            }
        }

        // MARK: - D08: Multi-Root Dashboard Quotas & Before/After Identity Consistency

        @Test("dashboardAccounts isolates managed roots, populates verified email identity, and drops mixed quotas on mid-probe switch (D08)")
        func multiRootDashboardAccountsAndMidProbeSwitchGuard() async throws {
            let root = try makeTempDir("cx-agy-dash")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Work")
            let g2 = try registry.allocateAccount(pluginID: "antigravity", alias: "Switched")
            try registry.registerAccount(g1)
            try registry.registerAccount(g2)
            let g1Path = g1.path
            let g2Path = g2.path
            let usageData = try usageJSON(remaining: 0.80)
            let g2ProbeCount = LockedFlag()

            try await withDependencies {
                $0.date.now = Date(timeIntervalSince1970: 500)
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in }
                $0[AntigravityAccountProbeClient.self].probeLoginStatus = { _, configRoot, isDefault, _ in
                    if isDefault {
                        return AntigravityAccountProbeResult(loggedIn: true, email: nil, hint: "Signed in", identityKey: nil)
                    }
                    if configRoot == g1Path {
                        return AntigravityAccountProbeResult(
                            loggedIn: true,
                            email: "work@example.test",
                            hint: "work@example.test",
                            identityKey: "google::work@example.test"
                        )
                    }
                    // g2 switches identity between before and after usage!
                    let call = g2ProbeCount.increment()
                    let email = call == 1 ? "before@example.test" : "after@example.test"
                    return AntigravityAccountProbeResult(
                        loggedIn: true,
                        email: email,
                        hint: email,
                        identityKey: "google::\(email)"
                    )
                }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, args, env, _, _, _ in
                    if args.first == "--gemini_dir" {
                        #expect(env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1")
                        #expect(env["GEMINI_API_KEY"] == nil)
                    } else {
                        #expect(args == ["usage", "--json"])
                        #expect(env["ANTIGRAVITY_GEMINI_DIR"] == nil)
                        #expect(env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == nil)
                    }
                    return .init(exitCode: 0, stdout: usageData, stderr: Data())
                }
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
                let accounts = await core.dashboardAccounts()
                // Default: unverified email -> nil identity (stays independent, never collides).
                let def = try #require(accounts.first(where: { $0.configurationLabel == "Default" }))
                #expect(def.availability == .available)
                #expect(def.identity == nil)

                // g1: alias preserved, verified email identity populated.
                let acct1 = try #require(accounts.first(where: { $0.id == g1Path }))
                #expect(acct1.configurationLabel == "Work")
                #expect(acct1.label == "work@example.test")
                #expect(acct1.availability == .available)
                #expect(acct1.identity?.accountID == "work@example.test")
                #expect(acct1.identity?.providerID == "google")

                // g2: identity changed mid-probe -> mixed quotas discarded!
                let acct2 = try #require(accounts.first(where: { $0.id == g2Path }))
                #expect(acct2.configurationLabel == "Switched")
                #expect(acct2.availability == .failed)
                #expect(acct2.windows.isEmpty)
            }
        }

        // MARK: - Round 1 Review Regressions (R02–R06, R09–R11, R13–R14)

        @Test("R02: installStatus gates managed roots on isolation verification without calling sidecar on failure")
        func installStatusGatesManagedRootsOnIsolation() async throws {
            let root = try makeTempDir("cx-agy-r02")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Work")
            try registry.registerAccount(g1)

            let observedProbeDir = LockIsolated<String?>(nil)
            await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, env in
                    observedProbeDir.setValue(env["ANTIGRAVITY_GEMINI_DIR"])
                    throw VaultError.processFailure("unverified binary")
                }
            } operation: {
                let sidecar = VaultFixtureSidecar()
                let core = AntigravityPluginCore(sidecar: sidecar)
                let managedStatus = await core.installStatus(configRoot: g1.path)
                guard case let .checkFailed(message) = managedStatus else {
                    Issue.record("Expected checkFailed for managed root when isolation fails, got \(managedStatus)")
                    return
                }
                #expect(observedProbeDir.value == g1.path)
                #expect(message.contains("unverified"))
                #expect(await sidecar.installStatusCalls.isEmpty)

                // Preserved path: default root (nil) still checks sidecar normally.
                let defaultStatus = await core.installStatus(configRoot: nil)
                #expect(defaultStatus == .installed(version: "0.2.17"))
                #expect(await sidecar.installStatusCalls == [nil])
            }
        }

        @Test("R03/R04/R05/R06: strict ID lookup, explicit Default modelProvider override, Vault gemini precedence, and remote HTTPS enforcement")
        func authHardeningRegressionsR03ToR06() async throws {
            let root = try makeTempDir("cx-agy-r0306")
            defer { try? FileManager.default.removeItem(at: root) }
            let helper = root.appendingPathComponent("CtrlXVault")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Old")
            try registry.registerAccount(g1)
            let removedG1Path = g1.path
            _ = try registry.removeAccount(pluginID: "antigravity", id: g1.id, expectedPath: g1.path, purgeDirectory: true)
            let g2 = try registry.allocateAccount(pluginID: "antigravity", alias: "g1")
            try registry.registerAccount(g2)

            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            try vaultStore.upsert(VaultProviderMetadata(
                pluginID: "antigravity",
                providerID: "gemini",
                allowedBaseUrl: AntigravitySettings.officialGeminiBaseURL,
                authHeader: .xGoogAPIKey,
                revision: "rev-gem"
            ))
            let legacyReads = LockedFlag()
            let sessionID = "11111111-1111-4111-8111-111111111111"

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self].resolveBinaryURL = { helper }
                $0[SecretsService.self].loadSecret = { _ in
                    _ = legacyReads.increment()
                    return "AIza-STALE-LEGACY"
                }
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[AntigravitySessionClient.self].verify = { _, _ in }
                $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in }
                $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data()) }
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())

                // R03: Deleted google:g1 MUST NOT resolve to g2 (whose alias is "g1").
                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "google:g1")
                }
                // R03: Resume checks managed root matches descriptor.configurationRoot.
                let mismatchedDescriptor = AgentResumeDescriptor(
                    pluginID: "antigravity",
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    configurationRoot: removedG1Path,
                    usesDefaultConfiguration: false,
                    executable: "/fixture/agy",
                    cliVersion: "1.6.4",
                    sourceProcessVersion: "1.6.4",
                    arguments: ["--no-server", "--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#],
                    automaticResumeUnavailableReason: nil,
                    providerID: "google:g2"
                )
                await #expect(throws: AgentResumeConfigurationError.self) {
                    _ = try await core.commandForResume(mismatchedDescriptor)
                }

                // AC-4: Explicit "google", legacy "cli", and unconfigured nil all resolve to Official Google default
                // with modelProvider:"", API/ADC env scrub, and "google" marker.
                for selector in ["google", "cli", nil] as [String?] {
                    let launch = try #require(try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: selector))
                    #expect(launch.args.contains(where: { $0.contains(#""modelProvider":"""#) }))
                    #expect(launch.env[AgentProviderEnvironment.markerKey] == AntigravitySettings.builtInProviderID)
                    #expect(launch.unsetEnvironment.contains("GEMINI_API_KEY"))
                    #expect(launch.unsetEnvironment.contains("AGY_ADC_AUTH"))
                }

                // R05: Existing Vault binding for "gemini" (with empty providers[]) MUST use CtrlXVault and NEVER read legacy Keychain!
                let gemLaunch = try #require(try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "gemini"))
                #expect(gemLaunch.command == helper.path)
                #expect(legacyReads.count == 0)

                // R06: Remote non-loopback HTTP gateway is rejected by applySettings even without Vault.
                let badHTTPSettings = try JSONEncoder().encode(AntigravitySettings(providers: [
                    AntigravityProviderProfile(
                        id: "remote-http",
                        name: "Bad Remote",
                        baseURL: "http://remote-gw.example/v1",
                        model: "gemini-2.5-pro",
                        environmentKey: "GEMINI_API_KEY",
                        storageMode: VaultProviderStorageMode.legacyLoginKeychain.rawValue
                    ),
                ]))
                let applyBad = await core.applySettings(badHTTPSettings)
                guard case .error = applyBad else {
                    Issue.record("Expected non-loopback http:// provider to be rejected")
                    return
                }
            }
        }

        @Test("R09/R10/R11: pre-ACP missing legacy key rejection, 1.6+ non-default root --gemini_dir + isolation, and rich recovery + VaultWrappedError")
        func forkPreflightNonDefaultResumeAndRecoveryR09ToR11() async throws {
            let root = try makeTempDir("cx-agy-r0911")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Work")
            try registry.registerAccount(g1)
            let orphanRoot = root.appendingPathComponent("orphan-g0", isDirectory: true)
            try FileManager.default.createDirectory(at: orphanRoot, withIntermediateDirectories: true)

            let localProfile = AntigravityProviderProfile(
                id: "local",
                name: "Local Proxy",
                baseURL: "http://127.0.0.1:8787",
                model: "local-gemini",
                environmentKey: "GEMINI_API_KEY",
                storageMode: VaultProviderStorageMode.directLoopback.rawValue
            )
            let vaultProfile = AntigravityProviderProfile(
                id: "vault-gw",
                name: "Vault GW",
                baseURL: "https://vault-gw.example",
                model: "gemini-2.5-pro",
                models: ["gemini-2.5-pro", "gemini-2.5-flash"],
                environmentKey: "GEMINI_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue,
                customModelsEnabled: true
            )
            let metaOnlyVaultProfile = AntigravityProviderProfile(
                id: "meta-vault-gw",
                name: "Meta Vault GW",
                baseURL: "https://meta-vault.example",
                model: "gemini-2.5-pro",
                environmentKey: "GEMINI_API_KEY",
                storageMode: nil,
                customModelsEnabled: true
            )
            let helper = root.appendingPathComponent("CtrlXVault")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)

            let parent = "11111111-1111-4111-8111-111111111111"
            let child = "22222222-2222-4222-8222-222222222222"
            let acpCalls = LockedFlag()
            let isoFail = LockedFlag()
            let helperPresent = LockedFlag()
            _ = helperPresent.increment()

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultHelperClient.self].resolveBinaryURL = { helperPresent.count > 0 ? helper : nil }
                $0[SecretsService.self] = .inMemory()
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[AntigravitySessionClient.self].verify = { _, _ in }
                $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in
                    if isoFail.count > 0 {
                        throw VaultError.processFailure("isolation denied")
                    }
                }
                $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data()) }
                $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                    _ = acpCalls.increment()
                    return child
                }
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
                let settingsData = try JSONEncoder().encode(AntigravitySettings(
                    additionalConfigFolders: [orphanRoot.path],
                    providers: [localProfile, vaultProfile, metaOnlyVaultProfile]
                ))
                _ = await core.applySettings(settingsData)

                let g1Source = AgentResumeInvocation(
                    executable: "/fixture/agy",
                    arguments: ["--gemini_dir", g1.path, "--no-server", "--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#],
                    configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": g1.path],
                    providerID: "google:g1",
                    version: "1.6.4",
                    processVersion: "1.6.4"
                )

                // R09: Direct commandForFork (no worktree) with missing legacy gemini key MUST fail BEFORE ACP (acpCalls == 0)!
                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForFork(
                        sessionID: parent,
                        projectPath: "/tmp/proj",
                        targetProviderID: "gemini",
                        locatingWith: g1Source
                    )
                }
                #expect(acpCalls.count == 0)

                // R10: Non-default unregistered root resumed on agy 1.6.4 with ADC MUST pass --gemini_dir and enforce isolation.
                let orphanDescriptor = AgentResumeDescriptor(
                    pluginID: "antigravity",
                    sessionID: parent,
                    projectPath: "/tmp/proj",
                    configurationRoot: orphanRoot.path,
                    usesDefaultConfiguration: false,
                    executable: "/fixture/agy",
                    cliVersion: "1.6.4",
                    sourceProcessVersion: "1.6.4",
                    arguments: ["--no-server", "--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#],
                    automaticResumeUnavailableReason: nil,
                    providerID: "adc",
                    configurationRoots: ["GOOGLE_APPLICATION_CREDENTIALS": "/tmp/adc.json"]
                )
                let orphanResumed = try await core.commandForResume(orphanDescriptor)
                #expect(orphanResumed.command.args.prefix(2) == ["--gemini_dir", orphanRoot.path])
                #expect(orphanResumed.command.env["AGY_ADC_AUTH"] == "true")

                // Free-tier non-default root holding only `antigravity-oauth-token` (no `-unified-session`)
                // must still receive `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` on agy 1.6+.
                let orphanTokenDir = orphanRoot.appendingPathComponent("antigravity-cli", isDirectory: true)
                try FileManager.default.createDirectory(at: orphanTokenDir, withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: orphanTokenDir.appendingPathComponent("antigravity-oauth-token"))
                let orphanLegacyTokenResumed = try await core.commandForResume(orphanDescriptor)
                #expect(orphanLegacyTokenResumed.command.env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1")

                _ = isoFail.increment()
                await #expect(throws: VaultError.self) {
                    _ = try await core.commandForResume(orphanDescriptor)
                }

                // R11: Recovery command preserves loopback GOOGLE_GEMINI_BASE_URL and ADC credential paths without leaking keys.
                let coreRecovery = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
                _ = await coreRecovery.applySettings(settingsData)
                try await withDependencies {
                    $0[AccountRegistryClient.self] = .backed(by: registry)
                    $0[VaultHelperClient.self].resolveBinaryURL = { helper }
                    $0[SecretsService.self] = .inMemory()
                    $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                    $0[AntigravitySessionClient.self].verify = { _, _ in }
                    $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in }
                    $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data()) }
                    $0[AntigravityACPClient.self].fork = { _, _, _, _ in child }
                } operation: {
                    let loopbackFork = try await coreRecovery.commandForFork(
                        sessionID: parent,
                        projectPath: "/tmp/proj",
                        targetProviderID: "local",
                        locatingWith: g1Source
                    )
                    let loopbackCmd = try #require(loopbackFork.createdSession?.recoveryCommand)
                    #expect(loopbackCmd.contains("GOOGLE_GEMINI_BASE_URL='http://127.0.0.1:8787'"))
                    #expect(loopbackCmd.contains("--gemini_dir"))

                    let adcSource = AgentResumeInvocation(
                        executable: "/fixture/agy",
                        arguments: g1Source.arguments,
                        configurationRoots: [
                            "ANTIGRAVITY_GEMINI_DIR": g1.path,
                            "GOOGLE_APPLICATION_CREDENTIALS": "/private/adc.json",
                            "XDG_CONFIG_HOME": "/private/xdg",
                        ],
                        providerID: "adc",
                        version: "1.6.4",
                        processVersion: "1.6.4"
                    )
                    let adcFork = try await coreRecovery.commandForFork(
                        sessionID: parent,
                        projectPath: "/tmp/proj",
                        targetProviderID: "adc",
                        locatingWith: adcSource
                    )
                    let adcCmd = try #require(adcFork.createdSession?.recoveryCommand)
                    #expect(adcCmd.contains("GOOGLE_APPLICATION_CREDENTIALS='/private/adc.json'"))
                    #expect(adcCmd.contains("XDG_CONFIG_HOME='/private/xdg'"))

                    // R11: Legacy Gemini on managed root never leaks real key in recovery command.
                    @Dependency(SecretsService.self) var secrets
                    try await secrets.storeSecret("AIza-TOP-SECRET-KEY", AntigravityAuthentication.geminiKeychainAccount)
                    let legacyFork = try await coreRecovery.commandForFork(
                        sessionID: parent,
                        projectPath: "/tmp/proj",
                        targetProviderID: "gemini",
                        locatingWith: g1Source
                    )
                    let legacyCmd = try #require(legacyFork.createdSession?.recoveryCommand)
                    #expect(!legacyCmd.contains("AIza-TOP-SECRET-KEY"))
                    #expect(legacyCmd.contains("<your-gemini-api-key>"))
                }

                // R11: Post-ACP VaultError preserves BOTH structured VaultError code and created child recovery info.
                let helperDisappearedAfterPreflight = LockedFlag()
                try await withDependencies {
                    $0[AccountRegistryClient.self] = .backed(by: registry)
                    $0[VaultHelperClient.self].resolveBinaryURL = {
                        // First call (preflight) returns helper; second call (post-ACP buildAuthenticatedLaunch) returns nil!
                        helperDisappearedAfterPreflight.increment() == 1 ? helper : nil
                    }
                    $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                    $0[AntigravitySessionClient.self].verify = { _, _ in }
                    $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in }
                    $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data()) }
                    $0[AntigravityACPClient.self].fork = { _, _, _, _ in child }
                } operation: {
                    do {
                        _ = try await coreRecovery.commandForFork(
                            sessionID: parent,
                            projectPath: "/tmp/proj",
                            targetProviderID: "vault-gw",
                            locatingWith: g1Source
                        )
                        Issue.record("Expected VaultWrappedError after post-ACP helper loss")
                    } catch let wrapped as VaultWrappedError {
                        #expect(wrapped.vaultError.errorCode == "vault_unavailable")
                        #expect(wrapped.localizedDescription.contains(child))
                        #expect(wrapped.localizedDescription.contains(g1.path))
                        // R11: Recovery command for a Vault-backed provider MUST route through the
                        // preflight-captured absolute helper path (never bare `CtrlXVault` which is
                        // not on PATH) AND carry complete synthesized inner auth flags, never raw keys!
                        #expect(wrapped.localizedDescription.contains("'\(helper.path)' 'proxy'"))
                        #expect(!wrapped.localizedDescription.contains("'CtrlXVault' 'proxy'"))
                        #expect(FileManager.default.isExecutableFile(atPath: helper.path))
                        #expect(wrapped.localizedDescription.contains(#""modelProvider":"gemini""#))
                        #expect(wrapped.localizedDescription.contains("customModelsConfig"))
                        #expect(wrapped.localizedDescription.contains("--model"))
                        #expect(wrapped.localizedDescription.contains("gemini-2.5-pro"))
                        #expect(wrapped.localizedDescription.contains("--gemini_dir"))
                        #expect(!wrapped.localizedDescription.contains("GEMINI_API_KEY="))
                        #expect(!wrapped.localizedDescription.contains("<your-api-key>"))
                    }
                }

                // R18 (Round 4 & Round 5): Metadata-only Vault provider (`storageMode == nil` bound in
                // providers.json) whose Vault binding is CLEANLY REMOVED during ACP while an old legacy
                // Keychain key remains MUST NOT downgrade to legacy Keychain on EITHER managed OR Default
                // roots — must fail closed with VaultWrappedError(.notFound), zero legacy secret reads,
                // and a recovery command pinned to absolute `CtrlXVault proxy` (NEVER `ctrlx agent run`!).
                let defaultSourceR18 = AgentResumeInvocation(
                    executable: "/fixture/agy",
                    arguments: ["--no-server", "--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#],
                    configurationRoots: [:],
                    providerID: "google",
                    version: "1.6.4",
                    processVersion: "1.6.4"
                )
                for (isManagedCase, sourceInvocation) in [(true, g1Source), (false, defaultSourceR18)] {
                    let removedVaultStore = VaultMetadataStore(
                        ctrlxRootDirectory: root.appendingPathComponent(".cx-r18-removed-\(isManagedCase ? "g1" : "default")")
                    )
                    try removedVaultStore.upsert(VaultProviderMetadata(
                        pluginID: "antigravity",
                        providerID: "meta-vault-gw",
                        allowedBaseUrl: "https://meta-vault.example",
                        authHeader: .xGoogAPIKey
                    ))
                    let r18LegacyReads = LockedFlag()
                    try await withDependencies {
                        $0[AccountRegistryClient.self] = .backed(by: registry)
                        $0[VaultMetadataClient.self] = .backed(by: removedVaultStore)
                        $0[VaultHelperClient.self].resolveBinaryURL = { helper }
                        $0[SecretsService.self].loadSecret = { _ in
                            _ = r18LegacyReads.increment()
                            return "AIza-OLD-LEGACY-SECRET-MUST-NOT-USE"
                        }
                        $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                        $0[AntigravitySessionClient.self].verify = { _, _ in }
                        $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in }
                        $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data()) }
                        $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                            // Remove the Vault binding cleanly (valid JSON, entry absent) during ACP!
                            try removedVaultStore.remove(pluginID: "antigravity", providerID: "meta-vault-gw")
                            return child
                        }
                    } operation: {
                        do {
                            _ = try await coreRecovery.commandForFork(
                                sessionID: parent,
                                projectPath: "/tmp/proj",
                                targetProviderID: "meta-vault-gw",
                                locatingWith: sourceInvocation
                            )
                            Issue.record("Expected VaultWrappedError(.notFound) when Vault binding removed mid-ACP")
                        } catch let wrapped as VaultWrappedError {
                            #expect(wrapped.vaultError.errorCode == "vault_not_found")
                            #expect(r18LegacyReads.count == 0)
                            let desc = wrapped.localizedDescription
                            #expect(desc.contains(child))
                            #expect(desc.contains("'\(helper.path)' 'proxy'"))
                            #expect(!desc.contains("ctrlx agent run"))
                            #expect(!desc.contains("AIza-OLD-LEGACY-SECRET-MUST-NOT-USE"))
                            #expect(!desc.contains("<your-api-key>"))
                            if isManagedCase {
                                #expect(desc.contains(g1.path))
                            } else {
                                #expect(desc.contains("-u ANTIGRAVITY_GEMINI_DIR"))
                                #expect(!desc.contains("--gemini_dir"))
                            }
                        }
                    }
                }

                // Preserved path: Default-root non-Vault legacy `gemini` still uses `ctrlx agent run` recovery.
                try await withDependencies {
                    $0[AccountRegistryClient.self] = .backed(by: registry)
                    $0[VaultHelperClient.self].resolveBinaryURL = { helper }
                    $0[SecretsService.self] = .inMemory()
                    $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                    $0[AntigravitySessionClient.self].verify = { _, _ in }
                    $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in }
                    $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data()) }
                    $0[AntigravityACPClient.self].fork = { _, _, _, _ in child }
                } operation: {
                    @Dependency(SecretsService.self) var secrets
                    try await secrets.storeSecret("AIza-PRESERVED-DEFAULT-KEY", AntigravityAuthentication.geminiKeychainAccount)
                    let defaultLegacyFork = try await coreRecovery.commandForFork(
                        sessionID: parent,
                        projectPath: "/tmp/proj",
                        targetProviderID: "gemini",
                        locatingWith: defaultSourceR18
                    )
                    let defaultLegacyCmd = try #require(defaultLegacyFork.createdSession?.recoveryCommand)
                    #expect(defaultLegacyCmd.contains("ctrlx agent run antigravity --provider 'gemini'"))
                    #expect(!defaultLegacyCmd.contains("AIza-PRESERVED-DEFAULT-KEY"))
                }

                // R11 (Round 3): Metadata-only Vault provider (`storageMode == nil` bound in providers.json)
                // whose providers.json corrupts AFTER ACP MUST still preserve Vault recovery command (never `<your-api-key>`)!
                let metaVaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx-meta-r11"))
                try metaVaultStore.upsert(VaultProviderMetadata(
                    pluginID: "antigravity",
                    providerID: "meta-vault-gw",
                    allowedBaseUrl: "https://meta-vault.example",
                    authHeader: .xGoogAPIKey
                ))
                try await withDependencies {
                    $0[AccountRegistryClient.self] = .backed(by: registry)
                    $0[VaultMetadataClient.self] = .backed(by: metaVaultStore)
                    $0[VaultHelperClient.self].resolveBinaryURL = { helper }
                    $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                    $0[AntigravitySessionClient.self].verify = { _, _ in }
                    $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in }
                    $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data()) }
                    $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                        // Corrupt providers.json right as ACP finishes (before post-ACP buildAuthenticatedLaunch)!
                        try Data("{ corrupt-after-acp".utf8).write(to: metaVaultStore.fileURL)
                        return child
                    }
                } operation: {
                    do {
                        _ = try await coreRecovery.commandForFork(
                            sessionID: parent,
                            projectPath: "/tmp/proj",
                            targetProviderID: "meta-vault-gw",
                            locatingWith: g1Source
                        )
                        Issue.record("Expected post-ACP failure after providers.json corruption")
                    } catch {
                        let desc = error.localizedDescription
                        #expect(desc.contains(child))
                        #expect(desc.contains(helper.path))
                        #expect(desc.contains("proxy"))
                        #expect(desc.contains(#""modelProvider":"gemini""#))
                        #expect(desc.contains("customModelsConfig"))
                        #expect(!desc.contains("GEMINI_API_KEY="))
                        #expect(!desc.contains("<your-api-key>"))
                    }
                }
            }
        }

        @Test("R13/R14/R15: non-blocking sync modelRuntimeIssue, off-MainActor async probe, and strict initialize + applySettings")
        func newerVersionLifecycleAndStrictSettingsDecodeR13R14() async throws {
            let sidecar = VaultFixtureSidecar()
            let core = AntigravityPluginCore(sidecar: sidecar)
            // Static supportsWorkflowCLI remains strict for unverified 1.7.0.
            #expect(!core.supportsWorkflowCLI("1.7.0"))

            let descriptor17 = AgentResumeDescriptor(
                pluginID: "antigravity",
                sessionID: "11111111-1111-4111-8111-111111111111",
                projectPath: "/tmp/proj",
                configurationRoot: "/tmp/.gemini",
                usesDefaultConfiguration: true,
                executable: "/fixture/agy",
                cliVersion: "1.7.0",
                sourceProcessVersion: "1.7.0",
                arguments: ["--no-server", "--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#],
                automaticResumeUnavailableReason: nil
            )
            let modelCtx17 = AgentModelContext(
                invocation: AgentResumeInvocation(executable: "/fixture/agy", arguments: [], version: "1.7.0", processVersion: "1.7.0"),
                environment: [:],
                directory: "/tmp/proj",
                discoveryExecutable: "/fixture/agy",
                discoveryVersion: "1.7.0"
            )

            // R15: Sync modelRuntimeIssue is strictly non-blocking (never calls supportsIsolatedNewerVersion);
            // async resolveModelRuntimeIssue and automaticResumeUnavailableReason invoke it off @MainActor.
            let blockingCalls = LockedFlag()
            let ranOffMainThread = LockedFlag()
            await withDependencies {
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[AntigravityAccountProbeClient.self].isIsolatedNewerVersionCached = { _, _ in false }
                $0[AntigravityAccountProbeClient.self].supportsIsolatedNewerVersion = { _, _ in
                    _ = blockingCalls.increment()
                    if !Thread.isMainThread { _ = ranOffMainThread.increment() }
                    return false
                }
            } operation: {
                #expect(core.modelRuntimeIssue(modelCtx17) != nil)
                #expect(blockingCalls.count == 0)
                #expect(await core.resolveModelRuntimeIssue(modelCtx17) != nil)
                let resumeReason = await core.automaticResumeUnavailableReason(descriptor17, currentVersion: "1.7.0")
                #expect(resumeReason != nil)
                #expect(blockingCalls.count == 2)
                #expect(ranOffMainThread.count == 2)
            }

            // Empirically verified 1.7.0 admitted asynchronously (and synchronously once cached).
            await withDependencies {
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[AntigravityAccountProbeClient.self].isIsolatedNewerVersionCached = { _, _ in true }
                $0[AntigravityAccountProbeClient.self].supportsIsolatedNewerVersion = { _, _ in true }
            } operation: {
                #expect(core.modelRuntimeIssue(modelCtx17) == nil)
                #expect(await core.resolveModelRuntimeIssue(modelCtx17) == nil)
                let resumeReason = await core.automaticResumeUnavailableReason(descriptor17, currentVersion: "1.7.0")
                #expect(resumeReason == nil)
            }

            // R14: Corrupt providers[] on disk MUST throw in initialize() before starting sidecar,
            // while empty Data() / "{}" initialize cleanly!
            let root = try makeTempDir("cx-agy-r14-init")
            defer { try? FileManager.default.removeItem(at: root) }
            let malformedJSON = Data(#"{"providers":[{"id":"broken-no-url"}]}"#.utf8)
            let corruptSidecar = VaultFixtureSidecar()
            let corruptCore = AntigravityPluginCore(sidecar: corruptSidecar)
            let corruptEnv = PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: malformedJSON, marketplaceSource: root)
            await #expect(throws: AgentProviderError.self) {
                try await corruptCore.initialize(corruptEnv, host: DummyAntigravityTestHost())
            }
            #expect(await corruptSidecar.initializeCalls == 0)

            let emptySidecar = VaultFixtureSidecar()
            let emptyCore = AntigravityPluginCore(sidecar: emptySidecar)
            let emptyEnv = PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: Data("{}".utf8), marketplaceSource: root)
            try await emptyCore.initialize(emptyEnv, host: DummyAntigravityTestHost())
            #expect(await emptySidecar.initializeCalls == 1)
            await emptyCore.shutdown()

            // R14: Apply valid providers[], then apply malformed providers[] -> rejected & previous settings preserved!
            let validSettings = try JSONEncoder().encode(AntigravitySettings(providers: [
                AntigravityProviderProfile(
                    id: "keep-me",
                    name: "Keep Me",
                    baseURL: "https://keep.example",
                    model: "gemini-2.5-pro",
                    environmentKey: "GEMINI_API_KEY"
                ),
            ]))
            guard case .applied = await core.applySettings(validSettings) else {
                Issue.record("Expected valid providers[] settings to apply")
                return
            }
            #expect(await core.providerOptions().contains(where: { $0.id == "keep-me" }))

            let badResult = await core.applySettings(malformedJSON)
            guard case let .error(field, _) = badResult else {
                Issue.record("Expected malformed providers[] to be rejected, got \(badResult)")
                return
            }
            #expect(field == "providers")
            // Previous valid settings MUST remain intact!
            #expect(await core.providerOptions().contains(where: { $0.id == "keep-me" }))
        }

        @Test("Round 2 R02/R04/R05/R06: sidecar binary sync, implicit native Resume/Fork preservation, corrupt Vault index fail-closed, and stale direct_loopback rejection")
        func round2HostPluginRegressions() async throws {
            let root = try makeTempDir("cx-agy-r2")
            defer { try? FileManager.default.removeItem(at: root) }
            let ctrlxRoot = root.appendingPathComponent(".cx", isDirectory: true)
            let registry = AccountRegistry(ctrlxRootDirectory: ctrlxRoot, homeDirectory: root)
            let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Work")
            try registry.registerAccount(g1)

            // R02: Sidecar receives the verified login-shell binary per maintenance request
            // (never mutating global sidecar SETTINGS, so interleaved settings refreshes cannot hijack it).
            let verifiedPath = "/opt/login-shell/bin/agy"
            let sidecar = VaultFixtureSidecar(command: "/finder/wrong/agy")
            let probedPaths = LockedFlag()
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentResumeExecutableClient.self].resolve = { _, _ in verifiedPath }
                $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { exe, _ in
                    #expect(exe == verifiedPath)
                    _ = probedPaths.increment()
                }
            } operation: {
                let core = AntigravityPluginCore(sidecar: sidecar, pluginVersion: "0.2.17")
                let status = await core.installStatus(configRoot: g1.path)
                #expect(status == .installed(version: "0.2.17"))
                #expect(probedPaths.count == 1)
                #expect(await sidecar.pinnedInstallStatusCommands == [verifiedPath])
                #expect(await sidecar.appliedCommandPaths.isEmpty)
                // Simulate external settings refresh resetting command_path to empty right before reinstall/uninstall.
                _ = await core.applySettings(Data(#"{"command_path":""}"#.utf8))
                _ = try await core.reinstall(configRoot: g1.path)
                try await core.uninstall(configRoot: g1.path)
                #expect(await sidecar.pinnedInstallCommands == [verifiedPath])
                #expect(await sidecar.pinnedUninstallCommands == [verifiedPath])
                #expect(await sidecar.pinnedInstallStatusCommands == [verifiedPath, verifiedPath, verifiedPath])
            }

            // R16: Explicit official Google subscription model queries override persisted
            // `"modelProvider":"gemini"`, while implicit native queries (`providerID == nil`) do not.
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, args, env, _, _, _ in
                    if args.contains("--gemini_dir") {
                        #expect(args == ["--gemini_dir", g1.path, "--settings", #"{"modelProvider":""}"#, "models"])
                        #expect(env["GEMINI_API_KEY"] == nil)
                        return .init(exitCode: 0, stdout: Data("g1-official\tG1 Official\n".utf8), stderr: Data())
                    }
                    if args.contains("--settings") {
                        #expect(args == ["--settings", #"{"modelProvider":""}"#, "models"])
                        #expect(env["GEMINI_API_KEY"] == nil)
                        return .init(exitCode: 0, stdout: Data("google-official\tGoogle Official\n".utf8), stderr: Data())
                    }
                    #expect(args == ["models"])
                    #expect(env["GEMINI_API_KEY"] == "native-kept")
                    return .init(exitCode: 0, stdout: Data("native-implicit\tNative Implicit\n".utf8), stderr: Data())
                }
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
                let g1Models = try await core.modelOptions(.init(
                    invocation: .init(executable: "/fixture/agy", arguments: [], configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": g1.path], providerID: "google:g1", version: "1.6.4"),
                    environment: ["GEMINI_API_KEY": "should-scrub"],
                    directory: "/tmp/proj"
                ))
                #expect(g1Models.map(\.id) == ["g1-official"])
                let defaultOfficial = try await core.modelOptions(.init(
                    invocation: .init(executable: "/fixture/agy", arguments: [], providerID: "google", version: "1.6.4"),
                    environment: ["GEMINI_API_KEY": "should-scrub"],
                    directory: "/tmp/proj"
                ))
                #expect(defaultOfficial.map(\.id) == ["google-official"])
                let implicitNative = try await core.modelOptions(.init(
                    invocation: .init(executable: "/fixture/agy", arguments: [], providerID: nil, version: "1.6.4"),
                    environment: ["GEMINI_API_KEY": "native-kept"],
                    directory: "/tmp/proj"
                ))
                #expect(implicitNative.map(\.id) == ["native-implicit"])
            }

            // R04: Implicit unconfigured session omits CTRLX_AGENT_PROVIDER_ID and stays untouched across Resume & Inherit Fork,
            // while historical explicit "cli" still upgrades to Default Google.
            let parent = "11111111-1111-4111-8111-111111111111"
            let child = "22222222-2222-4222-8222-222222222222"
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[AntigravitySessionClient.self].verify = { _, _ in }
                $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data()) }
                $0[AntigravityACPClient.self].fork = { _, _, _, _ in child }
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
                // AC-4: Fresh unconfigured Auto launch uses Official Google default, while historical
                // providerID == nil Resume and external-source Native Fork preserve untouched native CLI args.
                let officialLaunch = try #require(try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: nil))
                #expect(officialLaunch.env[AgentProviderEnvironment.markerKey] == AntigravitySettings.builtInProviderID)
                #expect(officialLaunch.args.contains(where: { $0.contains(#""modelProvider":"""#) }))
                #expect(officialLaunch.unsetEnvironment.contains("GEMINI_API_KEY"))
                #expect(officialLaunch.unsetEnvironment.contains("GOOGLE_API_KEY"))
                #expect(officialLaunch.unsetEnvironment.contains("GOOGLE_GEMINI_BASE_URL"))
                #expect(officialLaunch.unsetEnvironment.contains("AGY_ADC_AUTH"))

                // Preserved legacy native_authentication priority (adc / gemini) and fail-closed on deleted default / corrupt registry.
                _ = await core.applySettings(try JSONEncoder().encode(AntigravitySettings(nativeAuthentication: "adc")))
                let adcLaunch = try #require(try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: nil))
                #expect(adcLaunch.env[AgentProviderEnvironment.markerKey] == AntigravitySettings.adcProviderID)
                #expect(adcLaunch.env["AGY_ADC_AUTH"] == "true")

                _ = await core.applySettings(try JSONEncoder().encode(AntigravitySettings(defaultProviderID: "removed-custom")))
                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: nil)
                }

                _ = await core.applySettings(try JSONEncoder().encode(AntigravitySettings()))
                let savedAccountsBytes = try? Data(contentsOf: registry.accountsFileURL)
                try Data("{ corrupt json".utf8).write(to: registry.accountsFileURL, options: .atomic)
                await #expect(throws: Error.self) {
                    _ = try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: nil)
                }
                if let savedAccountsBytes {
                    try savedAccountsBytes.write(to: registry.accountsFileURL, options: .atomic)
                } else {
                    try? FileManager.default.removeItem(at: registry.accountsFileURL)
                }

                let implicitDescriptor = AgentResumeDescriptor(
                    pluginID: "antigravity",
                    sessionID: parent,
                    projectPath: "/tmp/proj",
                    configurationRoot: root.path,
                    usesDefaultConfiguration: true,
                    executable: "/fixture/agy",
                    cliVersion: "1.6.4",
                    sourceProcessVersion: "1.6.4",
                    arguments: ["--no-server", "--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#],
                    automaticResumeUnavailableReason: nil,
                    providerID: nil
                )
                let resumedImplicit = try await core.commandForResume(implicitDescriptor)
                #expect(!resumedImplicit.command.args.contains(where: { $0.contains("modelProvider") }))
                #expect(!resumedImplicit.command.unsetEnvironment.contains("GEMINI_API_KEY"))

                let implicitSource = AgentResumeInvocation(
                    executable: "/fixture/agy",
                    arguments: implicitDescriptor.arguments,
                    configurationRoots: [:],
                    providerID: nil,
                    version: "1.6.4",
                    processVersion: "1.6.4"
                )
                let forkedImplicit = try await core.commandForFork(
                    sessionID: parent,
                    projectPath: "/tmp/proj",
                    targetProviderID: nil,
                    locatingWith: implicitSource
                )
                #expect(!forkedImplicit.command.args.contains(where: { $0.contains("modelProvider") }))
                #expect(!forkedImplicit.command.unsetEnvironment.contains("GEMINI_API_KEY"))

                // Historical explicit "cli" descriptor STILL upgrades to Default Google (modelProvider:"" + scrubs API env).
                let legacyCLIDescriptor = AgentResumeDescriptor(
                    pluginID: "antigravity",
                    sessionID: parent,
                    projectPath: "/tmp/proj",
                    configurationRoot: root.path,
                    usesDefaultConfiguration: true,
                    executable: "/fixture/agy",
                    cliVersion: "1.6.4",
                    sourceProcessVersion: "1.6.4",
                    arguments: implicitDescriptor.arguments,
                    automaticResumeUnavailableReason: nil,
                    providerID: "cli"
                )
                let resumedLegacyCLI = try await core.commandForResume(legacyCLIDescriptor)
                #expect(resumedLegacyCLI.command.args.contains(where: { $0.contains(#""modelProvider":"""#) }))
                #expect(resumedLegacyCLI.command.unsetEnvironment.contains("GEMINI_API_KEY"))
            }

            // R05: Corrupt Vault providers.json fails closed instead of downgrading "gemini" to legacy Keychain!
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: ctrlxRoot)
            try FileManager.default.createDirectory(at: vaultStore.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{ corrupt json".utf8).write(to: vaultStore.fileURL)
            let legacyReads = LockedFlag()
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[SecretsService.self].loadSecret = { _ in
                    _ = legacyReads.increment()
                    return "AIza-SHOULD-NOT-DOWNGRADE"
                }
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data()) }
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "gemini")
                }
                #expect(legacyReads.count == 0)
            }

            // R06: Stale storage_mode="direct_loopback" with a non-loopback URL is rejected in applySettings & launch!
            let staleLoopbackProfile = AntigravityProviderProfile(
                id: "stale-loopback",
                name: "Stale Loopback",
                baseURL: "http://remote-gw.example/v1",
                model: "gemini-2.5-pro",
                environmentKey: "GEMINI_API_KEY",
                storageMode: VaultProviderStorageMode.directLoopback.rawValue
            )
            let staleSettings = try JSONEncoder().encode(AntigravitySettings(providers: [staleLoopbackProfile]))
            let coreR06 = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
            guard case .error = await coreR06.applySettings(staleSettings) else {
                Issue.record("Expected stale direct_loopback with remote http:// URL to be rejected")
                return
            }
            let staleHTTPSProfile = AntigravityProviderProfile(
                id: "stale-https",
                name: "Stale HTTPS Loopback",
                baseURL: "https://remote-gw.example/v1",
                model: "gemini-2.5-pro",
                environmentKey: "GEMINI_API_KEY",
                storageMode: VaultProviderStorageMode.directLoopback.rawValue
            )
            let staleHTTPSSettings = try JSONEncoder().encode(AntigravitySettings(providers: [staleHTTPSProfile]))
            guard case .error = await coreR06.applySettings(staleHTTPSSettings) else {
                Issue.record("Expected stale direct_loopback with remote https:// URL to be rejected")
                return
            }
        }

        @Test("Unconfigured legacy Gemini API key does not appear in Antigravity provider options")
        func unconfiguredLegacyGeminiIsOmittedFromProviderOptions() async throws {
            let root = try makeTempDir("cx-agy-no-phantom-legacy")
            defer { try? FileManager.default.removeItem(at: root) }
            let ctrlxRoot = root.appendingPathComponent(".cx", isDirectory: true)
            let registry = AccountRegistry(ctrlxRootDirectory: ctrlxRoot, homeDirectory: root)
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: ctrlxRoot)
            let secrets = SecretsService.inMemory()

            // Default settings and AntigravityAuthentication.options must not fabricate legacy "gemini".
            #expect(!AntigravitySettings().providerOptions.contains(where: { $0.id == "gemini" }))
            #expect(!AntigravityAuthentication.options.contains(where: { $0.id == "gemini" }))

            let userProfile = AntigravityProviderProfile(
                id: "11111111-2222-3333-4444-555555555555",
                name: "Gemini API",
                baseURL: AntigravitySettings.officialGeminiBaseURL,
                model: "gemini-2.5-pro",
                environmentKey: "GEMINI_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let customOnlySettings = try JSONEncoder().encode(AntigravitySettings(providers: [userProfile]))

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[SecretsService.self] = secrets
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())

                // 1. Fresh config with zero custom providers omits legacy "gemini" and unconfigured "adc".
                let freshOptions = await core.providerOptions()
                #expect(freshOptions.map(\.id) == ["google"])

                // 1b. Explicit defaultProviderID or legacy native_authentication == "adc" exposes "adc".
                _ = await core.applySettings(try JSONEncoder().encode(AntigravitySettings(defaultProviderID: "adc")))
                #expect((await core.providerOptions()).map(\.id) == ["google", "adc"])
                _ = await core.applySettings(try JSONEncoder().encode(AntigravitySettings(nativeAuthentication: "adc")))
                #expect((await core.providerOptions()).map(\.id) == ["google", "adc"])

                // 1c. Model shortcuts for Official ("google" / "google:g1") and unconfigured default (`nil`)
                //     prefer explicit "google" over legacy "cli" / "", while explicit "" stays isolated for unmanaged Fork.
                let legacyEmptyShortcuts = AgentModelShortcuts(models: ["legacy-empty-model"])
                let legacyCLIShortcuts = AgentModelShortcuts(models: ["legacy-cli-model"])
                let explicitOfficialShortcuts = AgentModelShortcuts(models: ["official-model"])
                let emptyFallbackSettings = AntigravitySettings(modelShortcutDefaults: ["": legacyEmptyShortcuts])
                #expect(emptyFallbackSettings.modelShortcuts(forProviderID: "google") == legacyEmptyShortcuts)
                #expect(emptyFallbackSettings.modelShortcuts(forProviderID: "google:g1") == legacyEmptyShortcuts)
                #expect(emptyFallbackSettings.modelShortcuts(forProviderID: nil) == legacyEmptyShortcuts)
                #expect(emptyFallbackSettings.modelShortcuts(forProviderID: "") == legacyEmptyShortcuts)
                #expect(emptyFallbackSettings.modelShortcuts(forProviderID: "custom-gw") == .init())
                let cliOverEmptySettings = AntigravitySettings(modelShortcutDefaults: ["": legacyEmptyShortcuts, "cli": legacyCLIShortcuts])
                #expect(cliOverEmptySettings.modelShortcuts(forProviderID: "google") == legacyCLIShortcuts)
                #expect(cliOverEmptySettings.modelShortcuts(forProviderID: "google:g1") == legacyCLIShortcuts)
                #expect(cliOverEmptySettings.modelShortcuts(forProviderID: nil) == legacyCLIShortcuts)
                let explicitOverLegacySettings = AntigravitySettings(modelShortcutDefaults: ["": legacyEmptyShortcuts, "google": explicitOfficialShortcuts])
                #expect(explicitOverLegacySettings.modelShortcuts(forProviderID: "google") == explicitOfficialShortcuts)
                #expect(explicitOverLegacySettings.modelShortcuts(forProviderID: "google:g1") == explicitOfficialShortcuts)
                #expect(explicitOverLegacySettings.modelShortcuts(forProviderID: nil) == explicitOfficialShortcuts)
                #expect(explicitOverLegacySettings.modelShortcuts(forProviderID: "") == legacyEmptyShortcuts)
                let freshOfficialOnlySettings = AntigravitySettings(modelShortcutDefaults: ["google": explicitOfficialShortcuts])
                #expect(freshOfficialOnlySettings.modelShortcuts(forProviderID: nil) == explicitOfficialShortcuts)
                #expect(freshOfficialOnlySettings.modelShortcuts(forProviderID: "") == .init())
                let explicitClearSettings = AntigravitySettings(modelShortcutDefaults: ["": legacyEmptyShortcuts, "google": .init()])
                #expect(explicitClearSettings.modelShortcuts(forProviderID: "google") == .init())
                #expect(explicitClearSettings.modelShortcuts(forProviderID: nil) == .init())
                #expect(explicitClearSettings.modelShortcuts(forProviderID: "") == legacyEmptyShortcuts)

                // 2. User-added UUID custom provider shows ONLY that custom provider, never phantom "gemini".
                _ = await core.applySettings(customOnlySettings)
                let withUserCustom = await core.providerOptions()
                let customAPIs = withUserCustom.filter { $0.kind == .customAPI }
                #expect(customAPIs.map(\.id) == [userProfile.id])
                #expect(!withUserCustom.contains(where: { $0.id == "gemini" }))

                // 3. When an actual legacy Keychain key exists, legacy "gemini" IS exposed.
                try await secrets.storeSecret("AIza-REAL-LEGACY", AntigravityAuthentication.geminiKeychainAccount)
                let withLegacyKey = await core.providerOptions()
                let legacyOpt = try #require(withLegacyKey.first(where: { $0.id == "gemini" }))
                #expect(legacyOpt.storageBadge == "Legacy")

                // 4. Removing the legacy key hides "gemini" again.
                try await secrets.deleteSecret(AntigravityAuthentication.geminiKeychainAccount)
                #expect(!(await core.providerOptions()).contains(where: { $0.id == "gemini" }))

                // 5. Standalone Vault binding for "gemini" exposes it with Vault badge (legacy nil policy -> Touch ID, explicit unattended -> Remote).
                try vaultStore.upsert(.init(
                    pluginID: "antigravity",
                    providerID: "gemini",
                    allowedBaseUrl: AntigravitySettings.officialGeminiBaseURL,
                    authHeader: .xGoogAPIKey
                ))
                let withVaultBinding = await core.providerOptions()
                let vaultOpt = try #require(withVaultBinding.first(where: { $0.id == "gemini" }))
                #expect(vaultOpt.storageBadge == "Vault · Touch ID")

                try vaultStore.upsert(.init(
                    pluginID: "antigravity",
                    providerID: "gemini",
                    allowedBaseUrl: AntigravitySettings.officialGeminiBaseURL,
                    authHeader: .xGoogAPIKey,
                    accessPolicy: .unattended
                ))
                let withRemoteVaultBinding = await core.providerOptions()
                let remoteVaultOpt = try #require(withRemoteVaultBinding.first(where: { $0.id == "gemini" }))
                #expect(remoteVaultOpt.storageBadge == "Vault · Remote")
            }
        }

        @Test("R01 (Round 2): Antigravity external reload corruption blocks launch until valid reload while GUI save rejection preserves valid state")
        func r01Round2AntigravityExternalReloadCorruptionBlocksLaunch() async throws {
            let root = try makeTempDir("cx-r01-agy")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args == ["--version"] {
                        return .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data())
                    }
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, args, _, _, _, _ in
                    if args == ["--version"] {
                        return .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data())
                    }
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let core = AntigravityPluginCore(sidecar: VaultFixtureSidecar())
                try await core.initialize(
                    PluginEnv(
                        pluginRoot: root,
                        stateDir: root,
                        appVersion: "1.0.0",
                        settings: Data(),
                        marketplaceSource: root
                    ),
                    host: DummyAntigravityTestHost()
                )
                let initialLaunch = try #require(try await core.commandForLaunch(projectPath: root.path, providerID: nil))
                #expect(initialLaunch.env[AgentProviderEnvironment.markerKey] == AntigravitySettings.builtInProviderID)

                // GUI save rejection preserves active valid settings and does NOT block launch.
                let badGUISave = await core.applySettings(Data(#"{"default_provider_id":"team","providers":{}}"#.utf8))
                if case .error = badGUISave {
                    // Expected
                } else {
                    Issue.record("Expected GUI applySettings to reject malformed settings")
                }
                let afterGUIRollback = try #require(try await core.commandForLaunch(projectPath: root.path, providerID: nil))
                #expect(afterGUIRollback.env[AgentProviderEnvironment.markerKey] == AntigravitySettings.builtInProviderID)

                // External disk reload corruption marks Antigravity fail-closed until repaired.
                let badDiskReload = await core.reloadSettingsFromDisk(Data(#"{"default_provider_id":"team","providers":{}}"#.utf8))
                if case .error = badDiskReload {
                    // Expected
                } else {
                    Issue.record("Expected reloadSettingsFromDisk to reject malformed settings")
                }
                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                // External 0-byte sentinel also stays fail-closed.
                let emptyDiskReload = await core.reloadSettingsFromDisk(Data(" ".utf8))
                if case .error = emptyDiskReload {
                    // Expected
                } else {
                    Issue.record("Expected reloadSettingsFromDisk to reject 0-byte sentinel")
                }
                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                // Valid reload clears error and restores launch.
                let goodDiskReload = await core.reloadSettingsFromDisk(Data("{}".utf8))
                if case .applied = goodDiskReload {
                    // Expected
                } else {
                    Issue.record("Expected valid reloadSettingsFromDisk to recover launch")
                }
                let recovered = try #require(try await core.commandForLaunch(projectPath: root.path, providerID: nil))
                #expect(recovered.env[AgentProviderEnvironment.markerKey] == AntigravitySettings.builtInProviderID)
            }
        }

        private actor ControlledSettingsSidecar: PluginCore {
            func initialize(_: PluginEnv, host _: any PluginHost) { }
            func handleIngress(_: IngressFrame) -> PluginEvent? { nil }
            func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
            func refreshProjects() { }
            func commandForLaunch(projectPath _: String) -> LaunchCommand? {
                LaunchCommand(command: "/fixture/agy", args: AntigravityPluginCore.terminalLaunchArguments, env: [:])
            }
            func install(configRoot _: String?) -> InstallResult { .alreadyInstalled }
            func uninstall(configRoot _: String?) { }
            func installStatus(configRoot _: String?) -> PluginInstallStatus { .installed(version: "0.2.17") }
            func applySettings(_ raw: Data) -> SettingsResult {
                if let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                   obj["native_mode"] as? String == "unsupported" {
                    return .error(field: "native_mode", message: "Unsupported native_mode 'unsupported'.")
                }
                return .applied
            }
            func shutdown() { }
        }

        @Test("R01 (Round 3): Antigravity external reload sidecar error blocks launch until valid reload while GUI save failure preserves valid state")
        func r01Round3AntigravityExternalReloadSidecarErrorBlocksLaunchAndPreservesGUIRollback() async throws {
            let root = try makeTempDir("cx-r01-r3-agy")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let unsupportedNativeMode = Data(#"{"native_mode":"unsupported"}"#.utf8)

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    args == ["--version"]
                        ? .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data())
                        : .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, args, _, _, _, _ in
                    args == ["--version"]
                        ? .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data())
                        : .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let core = AntigravityPluginCore(sidecar: ControlledSettingsSidecar())
                try await core.initialize(
                    PluginEnv(
                        pluginRoot: root,
                        stateDir: root,
                        appVersion: "1.0.0",
                        settings: Data(),
                        marketplaceSource: root
                    ),
                    host: DummyAntigravityTestHost()
                )
                #expect(try await core.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "google")

                // Preserved path: GUI `applySettings` rejection preserves active settings.
                let guiRejected = await core.applySettings(unsupportedNativeMode)
                if case let .error(field, _) = guiRejected {
                    #expect(field == "native_mode")
                } else {
                    Issue.record("Expected native_mode error from sidecar applySettings")
                }
                #expect(try await core.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "google")

                // External disk reload with sidecar rejection MUST fail closed.
                let reloadRejected = await core.reloadSettingsFromDisk(unsupportedNativeMode)
                if case let .error(field, _) = reloadRejected {
                    #expect(field == "native_mode")
                } else {
                    Issue.record("Expected native_mode error from reloadSettingsFromDisk")
                }
                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                // Valid reload clears error and restores launch.
                let recovered = await core.reloadSettingsFromDisk(Data("{}".utf8))
                if case .applied = recovered {
                    // Expected
                } else {
                    Issue.record("Expected valid reload to recover Antigravity launch")
                }
                #expect(try await core.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "google")
            }
        }
    }
#endif
