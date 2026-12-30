import ArgumentParser
import CtrlxVaultCore
import CtrlxVaultProtocol
import Darwin
import Foundation

/// Pure local offline launch command (`ctrlx agent run <codex|claude-code|antigravity>`).
/// Works identically in external terminals (Ghostty / iTerm2 / tmux) and inside
/// CtrlX panes without requiring the CtrlX GUI Host to be running.
struct AgentRunCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Launch Codex, Claude Code, or Antigravity locally with a managed subscription account or Tier-3 CtrlXVault provider"
    )
    @Argument(help: "Plugin ID: codex, claude-code, or antigravity") var pluginID: String
    @Option(name: [.short, .long], help: "Managed subscription account alias, short ID (c1/k1/g1), or 'default'") var account: String?
    @Option(name: .long, help: "Provider ID (e.g. openai:c1, anthropic:k1, google:g1, adc, or custom Vault provider ID)") var provider: String?
    @OptionGroup var options: GlobalOptions
    @Argument(parsing: .postTerminator, help: "Extra arguments after `--` passed through to the CLI") var passthrough: [String] = []

    func run() async throws {
        try rejectRemoteHost(options, command: "agent run")
        guard let plugin = ManagedAccountPlugin(rawValue: pluginID) else {
            throw ValidationError(VaultError.unsupportedPlugin(pluginID).localizedDescription)
        }
        if account != nil && provider != nil {
            throw ValidationError("Specify either -a/--account or --provider, not both.")
        }
        let extraArgs = passthrough
        let registry = AccountRegistry()
        let cwd = FileManager.default.currentDirectoryPath
        let pluginSettings: [String: Any]?
        do {
            pluginSettings = try Self.loadPluginSettingsJSONThrowing(pluginID: plugin.pluginID)
        } catch let error as VaultError {
            try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
        }
        let cliExecutable = Self.configuredCLICommand(plugin: plugin, pluginSettings: pluginSettings)
        let agyStandalone16 = plugin == .antigravity
            ? Self.detectAntigravityStandalone16Mode(executable: cliExecutable, environment: ProcessInfo.processInfo.environment)
            : false

        let selection: LaunchSelection
        do {
            selection = try Self.resolveLaunchSelection(
                plugin: plugin,
                explicitAccount: account,
                explicitProvider: provider,
                workingDirectory: cwd,
                pluginSettings: pluginSettings,
                registry: registry
            )
        } catch let error as VaultError {
            try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
        }

        switch selection {
        case let .customProvider(customProviderID):
            do {
                try launchCustomProvider(
                    plugin: plugin,
                    providerID: customProviderID,
                    cliExecutable: cliExecutable,
                    pluginSettings: pluginSettings,
                    extraArgs: extraArgs,
                    registry: registry,
                    antigravityStandalone16Mode: agyStandalone16
                )
            } catch let error as VaultError {
                try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
            }

        case let .subscription(resolved):
            do {
                let plan = try Self.planSubscriptionLaunch(
                    plugin: plugin,
                    resolved: resolved,
                    cliExecutable: cliExecutable,
                    extraArgs: extraArgs,
                    inheritedEnv: ProcessInfo.processInfo.environment,
                    antigravityStandalone16Mode: agyStandalone16
                )
                try execReplacingProcess(command: plan.command, arguments: plan.arguments, environment: plan.environment)
            } catch let error as VaultError {
                try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
            }
        }
    }

    struct SubscriptionLaunchPlan: Equatable {
        let command: String
        let arguments: [String]
        let environment: [String: String]
    }

    /// Plans an official subscription launch matching Host plugin semantics:
    /// - All CtrlX official-login launches (explicit `-a`/`--provider`, `--here`,
    ///   configured `accounts.json` default, or final Official default fallback)
    ///   apply subscription environment isolation, scrub conflicting API keys,
    ///   tag `CTRLX_AGENT_PROVIDER_ID`, pin Codex `-c model_provider="openai"`
    ///   unless overridden, and pin Antigravity `--settings {"modelProvider":""}`.
    /// - Exception (Codex): on the final Official default fallback (no explicit
    ///   selector, no `--here`, no global default), when the user explicitly
    ///   passes `-c model_provider=...`, preserve that override, scrub
    ///   conflicting official env vars, and leave `CTRLX_AGENT_PROVIDER_ID` unset
    ///   so subsequent recovery keeps the explicit `model_provider` override.
    static func planSubscriptionLaunch(
        plugin: ManagedAccountPlugin,
        resolved: ResolvedSubscriptionLaunch,
        cliExecutable: String,
        extraArgs: [String],
        inheritedEnv: [String: String],
        antigravityStandalone16Mode: Bool = true,
        verifyAntigravityIsolation: ((String, [String: String]) throws -> Void)? = nil
    ) throws -> SubscriptionLaunchPlan {
        var env = inheritedEnv
        var args = extraArgs

        if plugin == .codex,
           !resolved.isExplicitOrConfigured,
           CodexPassthroughArguments.hasConfigOverride("model_provider", in: extraArgs) {
            plugin.applySubscriptionEnvironment(
                to: &env,
                configDirectoryPath: resolved.configDirectory.path,
                usesDefaultDirectory: resolved.usesDefaultDirectory
            )
            env.removeValue(forKey: "CTRLX_AGENT_PROVIDER_ID")
        } else {
            var preparedAntigravityArgs: [String] = []
            if plugin == .antigravity {
                // Validate & merge passthrough args BEFORE probing binary
                // isolation so bad flags fail fast with zero subprocess spawns.
                preparedAntigravityArgs = try prepareAntigravityArguments(
                    passthroughArgs: extraArgs,
                    expectedModelProvider: "",
                    profile: nil,
                    standalone16Mode: antigravityStandalone16Mode
                )
                if !resolved.usesDefaultDirectory {
                    let verifier = verifyAntigravityIsolation ?? { executable, environment in
                        try AntigravityAccountProbe.verifyManagedIsolation(
                            executable: executable,
                            environment: environment
                        )
                    }
                    var probeEnv = inheritedEnv
                    probeEnv[ManagedAccountPlugin.antigravity.homeEnvironmentVariable] = resolved.configDirectory.path
                    try verifier(cliExecutable, probeEnv)
                }
            }
            plugin.applySubscriptionEnvironment(
                to: &env,
                configDirectoryPath: resolved.configDirectory.path,
                usesDefaultDirectory: resolved.usesDefaultDirectory
            )
            env["CTRLX_AGENT_PROVIDER_ID"] = resolved.providerID
            if plugin == .codex, !CodexPassthroughArguments.hasConfigOverride("model_provider", in: extraArgs) {
                args = ["-c", #"model_provider="openai""#] + args
            } else if plugin == .antigravity {
                let dirPrefix = resolved.usesDefaultDirectory
                    ? []
                    : plugin.managedDirectoryPrefixArguments(configDirectoryPath: resolved.configDirectory.path)
                args = dirPrefix + preparedAntigravityArgs
            }
        }

        let (execCmd, execArgs) = wrapCodexNativeChatIfPresent(
            plugin: plugin,
            command: cliExecutable,
            arguments: args,
            environment: env
        )
        return SubscriptionLaunchPlan(command: execCmd, arguments: execArgs, environment: env)
    }

    enum LaunchSelection: Equatable {
        case customProvider(String)
        case subscription(ResolvedSubscriptionLaunch)
    }

    /// Resolves launch target using the EXACT same precedence as Host plugins:
    /// explicit (`-a` / `--provider`) > longest-prefix `--here` project binding
    /// > global custom API `default_provider_id` in plugin settings
    /// > `AccountRegistry` global subscription default > built-in CLI directory.
    static func resolveLaunchSelection(
        plugin: ManagedAccountPlugin,
        explicitAccount: String?,
        explicitProvider: String?,
        workingDirectory: String,
        pluginSettings: [String: Any]?,
        registry: AccountRegistry
    ) throws -> LaunchSelection {
        if let explicitProvider {
            if !ManagedSubscriptionProviderID.isOfficialSubscription(explicitProvider, pluginID: plugin.pluginID) {
                return .customProvider(explicitProvider)
            }
            return .subscription(try registry.resolveLaunchTarget(
                pluginID: plugin.pluginID,
                explicitSelector: explicitProvider,
                explicitSelectorKind: .providerID,
                workingDirectory: workingDirectory
            ))
        }
        if let explicitAccount {
            return .subscription(try registry.resolveLaunchTarget(
                pluginID: plugin.pluginID,
                explicitSelector: explicitAccount,
                explicitSelectorKind: .accountIdentifier,
                workingDirectory: workingDirectory
            ))
        }

        let resolvedSub = try registry.resolveLaunchTarget(
            pluginID: plugin.pluginID,
            explicitSelector: nil,
            workingDirectory: workingDirectory
        )
        if resolvedSub.matchedProjectBinding {
            return .subscription(resolvedSub)
        }
        if
            let settingsDefault = (pluginSettings?["default_provider_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !settingsDefault.isEmpty,
            !ManagedSubscriptionProviderID.isOfficialSubscription(settingsDefault, pluginID: plugin.pluginID) {
            if plugin == .antigravity && (settingsDefault == "adc" || settingsDefault == "gemini") {
                return .customProvider(settingsDefault)
            }
            if let providers = pluginSettings?["providers"] as? [[String: Any]],
               providers.contains(where: { ($0["id"] as? String) == settingsDefault }) {
                return .customProvider(settingsDefault)
            }
            throw VaultError.notFound(
                "Configured default \(plugin.displayName) Provider '\(settingsDefault)' was not found in plugin settings."
            )
        }
        if plugin == .antigravity, !resolvedSub.isExplicitOrConfigured {
            let legacy = (pluginSettings?["native_authentication"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            switch legacy {
            case "gemini",
                 "adc":
                return .customProvider(legacy)
            case "cli":
                return .subscription(ResolvedSubscriptionLaunch(
                    plugin: .antigravity,
                    accountID: AccountRegistry.defaultSlotID,
                    alias: "Default",
                    configDirectory: plugin.defaultHomeDirectory(),
                    usesDefaultDirectory: true,
                    providerID: plugin.builtInProviderID,
                    matchedProjectBinding: false,
                    isExplicitOrConfigured: true
                ))
            default:
                break
            }
        }
        return .subscription(resolvedSub)
    }

    struct CustomProviderLaunchPlan: Equatable {
        let command: String
        let arguments: [String]
        let environment: [String: String]
        let usesVaultProxy: Bool
    }

    /// Plans a custom API Provider launch using the exact same storage-mode
    /// rules as Host plugins:
    /// - `storage_mode == "vault_data_protection"` OR Vault metadata present ->
    ///   strict Tier-3 `CtrlXVault` proxy (never downgrades).
    /// - Loopback (`direct_loopback` or loopback URL without Vault) ->
    ///   optional saved Keychain key > inherited env var > `"local-loopback"`.
    /// - Unmigrated legacy non-loopback -> legacy `login.keychain-db` key.
    static func planCustomProviderLaunch(
        plugin: ManagedAccountPlugin,
        providerID: String,
        cliExecutable: String,
        pluginSettings: [String: Any]?,
        extraArgs: [String],
        metadata: VaultProviderMetadata?,
        inheritedEnv: [String: String],
        jsonErrorFormat: Bool,
        antigravityStandalone16Mode: Bool = true,
        ensureCleanCodexAPI: () throws -> URL,
        resolveVaultBinary: () -> URL?,
        readLegacySecret: (String) -> String?,
        prepareCodexModelCatalog: ((_ providerID: String, _ providerName: String, _ modelIDs: [String], _ reasoningEffort: String?) throws -> URL)? = nil
    ) throws -> CustomProviderLaunchPlan {
        if plugin == .antigravity && providerID == "adc" {
            let args = try prepareAntigravityArguments(
                passthroughArgs: extraArgs,
                expectedModelProvider: "",
                profile: nil,
                standalone16Mode: antigravityStandalone16Mode
            )
            var env = inheritedEnv
            plugin.applySubscriptionEnvironment(
                to: &env,
                configDirectoryPath: plugin.defaultHomeDirectory().path,
                usesDefaultDirectory: true
            )
            env["AGY_ADC_AUTH"] = "true"
            env["CTRLX_AGENT_PROVIDER_ID"] = "adc"
            return CustomProviderLaunchPlan(
                command: cliExecutable,
                arguments: args,
                environment: env,
                usesVaultProxy: false
            )
        }

        let configuredProfile = (pluginSettings?["providers"] as? [[String: Any]])?
            .first(where: { ($0["id"] as? String) == providerID })

        let fallbackLegacyGeminiURL: String? = (plugin == .antigravity && providerID == "gemini")
            ? "https://generativelanguage.googleapis.com"
            : nil
        let baseURL = (configuredProfile?["base_url"] as? String) ?? metadata?.allowedBaseUrl ?? fallbackLegacyGeminiURL
        guard let baseURL, !baseURL.isEmpty else {
            throw VaultError.notFound(
                "Provider '\(providerID)' was not found in \(plugin.displayName) settings or CtrlXVault."
            )
        }
        let preparedAntigravityArgs: [String] = if plugin == .antigravity {
            try prepareAntigravityArguments(
                passthroughArgs: extraArgs,
                expectedModelProvider: "gemini",
                profile: configuredProfile,
                standalone16Mode: antigravityStandalone16Mode
            )
        } else {
            []
        }
        let defaultModel = configuredProfile?["model"] as? String
        let configuredModels = configuredProfile?["models"] as? [String]
        let codexModelIDs = CodexProviderModelCatalogBuilder.orderedModelIDs(defaultModel: defaultModel, models: configuredModels)
        let codexReasoningEffort = (configuredProfile?["reasoning_effort"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let configuredEnvKey = resolveConfiguredEnvKey(plugin: plugin, profile: configuredProfile)
        let envKey: String = try resolveProviderEnvKey(
            plugin: plugin,
            providerID: providerID,
            configuredEnvKey: configuredEnvKey,
            metadata: metadata
        )

        var env = inheritedEnv
        if plugin == .antigravity {
            // Brand-new custom Gemini API sessions use the default ~/.gemini directory.
            plugin.applySubscriptionEnvironment(
                to: &env,
                configDirectoryPath: plugin.defaultHomeDirectory().path,
                usesDefaultDirectory: true
            )
        } else {
            for key in plugin.unsetAPIEnvironmentKeys {
                env.removeValue(forKey: key)
            }
        }
        env["CTRLX_AGENT_PROVIDER_ID"] = providerID

        let resolveCodexCatalogPath: () throws -> String? = {
            guard plugin == .codex,
                  !codexModelIDs.isEmpty,
                  !CodexPassthroughArguments.hasConfigOverride("model_catalog_json", in: extraArgs) else {
                return nil
            }
            let providerName = configuredProfile?["name"] as? String ?? providerID
            let catalogURL: URL
            do {
                if let prepareCodexModelCatalog {
                    catalogURL = try prepareCodexModelCatalog(providerID, providerName, codexModelIDs, codexReasoningEffort)
                } else {
                    let bundled = try CodexProviderModelCatalogBuilder.exportBundledCatalog(
                        command: cliExecutable,
                        environment: inheritedEnv
                    )
                    let stateDir = FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent(".ctrlx/state/plugins/codex", isDirectory: true)
                    catalogURL = try CodexProviderModelCatalogBuilder.writeCatalog(
                        fromBundledCatalog: bundled,
                        providerID: providerID,
                        providerName: providerName,
                        modelIDs: codexModelIDs,
                        defaultReasoningEffort: codexReasoningEffort,
                        stateDirectory: stateDir
                    )
                }
            } catch let error as CodexProviderModelCatalogBuilder.CatalogError {
                throw VaultError.processFailure(error.localizedDescription)
            }
            return catalogURL.path
        }

        let storageMode = configuredProfile?["storage_mode"] as? String
        let isLoopbackURL = VaultLaunchSpec.isLoopbackBaseURL(baseURL)
        if storageMode == VaultProviderStorageMode.directLoopback.rawValue && !isLoopbackURL {
            throw VaultError.processFailure(
                "\(plugin.displayName) provider '\(providerID)' cannot use direct_loopback storage mode with non-loopback Base URL '\(baseURL)'."
            )
        }
        let isVaultBacked = storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue || metadata != nil

        if !isVaultBacked {
            let account = VaultLaunchSpec.keychainAccount(pluginID: plugin.pluginID, providerID: providerID)
            if plugin == .antigravity && !isLoopbackURL {
                // R06: Non-loopback Antigravity gateways must always use strict HTTPS.
                _ = try VaultLaunchSpec.normalizedBaseURLString(baseURL)
            }
            let resolvedKey: String
            if let saved = readLegacySecret(account), !saved.isEmpty {
                resolvedKey = saved
            } else if isLoopbackURL {
                if let existing = inheritedEnv[envKey], !existing.isEmpty {
                    resolvedKey = existing
                } else {
                    resolvedKey = "local-loopback"
                }
            } else {
                throw VaultError.notFound(
                    "No API key found in Keychain for \(plugin.displayName) provider '\(providerID)'. Add one in Settings → Agents → \(plugin.displayName) → Providers or migrate it with `ctrlx vault migrate`."
                )
            }
            env[envKey] = resolvedKey

            var args = extraArgs
            if plugin == .codex {
                let cAPI = try ensureCleanCodexAPI()
                env["CODEX_HOME"] = cAPI.path
                let catalogPath = try resolveCodexCatalogPath()
                args = codexProviderArgs(
                    providerID: providerID,
                    name: configuredProfile?["name"] as? String ?? providerID,
                    baseURL: baseURL,
                    envKey: envKey,
                    model: defaultModel,
                    reasoningEffort: codexReasoningEffort,
                    modelCatalogPath: catalogPath,
                    passthroughArgs: extraArgs
                ) + args
            } else if plugin == .antigravity {
                env["GOOGLE_GEMINI_BASE_URL"] = baseURL
                args = preparedAntigravityArgs
            } else {
                env["ANTHROPIC_BASE_URL"] = baseURL
                if let defaultModel, !defaultModel.isEmpty {
                    env["ANTHROPIC_MODEL"] = defaultModel
                }
                if let ctx = configuredProfile?["context_window_tokens"] as? Int {
                    env["CLAUDE_CODE_MAX_CONTEXT_TOKENS"] = String(ctx)
                }
                args = claudeProviderArgs(profile: configuredProfile, passthroughArgs: extraArgs) + args
            }
            let (execCmd, execArgs) = wrapCodexNativeChatIfPresent(
                plugin: plugin,
                command: cliExecutable,
                arguments: args,
                environment: env
            )
            return CustomProviderLaunchPlan(
                command: execCmd,
                arguments: execArgs,
                environment: env,
                usesVaultProxy: false
            )
        }

        // Tier-3 CtrlXVault proxy launch (outer CtrlXVault -> inner native_chat.py -> CLI).
        guard let vaultBinary = resolveVaultBinary() else {
            throw VaultError.unavailable(.helperNotFound)
        }
        let normalizedURL = try VaultLaunchSpec.normalizedBaseURLString(baseURL)
        var targetArgs = extraArgs
        var baseURLEnvKey: String?
        let proxyUnsetKeys: [String]

        if plugin == .codex {
            let cAPI = try ensureCleanCodexAPI()
            env["CODEX_HOME"] = cAPI.path
            let catalogPath = try resolveCodexCatalogPath()
            targetArgs = codexProviderArgs(
                providerID: providerID,
                name: configuredProfile?["name"] as? String ?? providerID,
                baseURL: VaultLaunchSpec.baseURLPlaceholder,
                envKey: envKey,
                model: defaultModel,
                reasoningEffort: codexReasoningEffort,
                modelCatalogPath: catalogPath,
                passthroughArgs: extraArgs
            ) + targetArgs
            proxyUnsetKeys = Array(Set(plugin.unsetAPIEnvironmentKeys + [envKey])).sorted()
        } else if plugin == .antigravity {
            baseURLEnvKey = "GOOGLE_GEMINI_BASE_URL"
            targetArgs = preparedAntigravityArgs
            proxyUnsetKeys = ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL", "AGY_ADC_AUTH"]
        } else {
            baseURLEnvKey = "ANTHROPIC_BASE_URL"
            if let defaultModel, !defaultModel.isEmpty {
                env["ANTHROPIC_MODEL"] = defaultModel
            }
            if let ctx = configuredProfile?["context_window_tokens"] as? Int {
                env["CLAUDE_CODE_MAX_CONTEXT_TOKENS"] = String(ctx)
            }
            targetArgs = claudeProviderArgs(profile: configuredProfile, passthroughArgs: extraArgs) + targetArgs
            // Only scrub connection & auth vars inside CtrlXVault so the
            // provider's ANTHROPIC_MODEL and CLAUDE_CODE_MAX_CONTEXT_TOKENS survive.
            proxyUnsetKeys = ["ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]
        }

        let (innerCmd, innerArgs) = wrapCodexNativeChatIfPresent(
            plugin: plugin,
            command: cliExecutable,
            arguments: targetArgs,
            environment: env
        )
        let proxyArgs = VaultLaunchSpec.buildProxyArguments(
            pluginID: plugin.pluginID,
            providerID: providerID,
            expectURL: normalizedURL,
            envKey: envKey,
            baseURLEnvKey: baseURLEnvKey,
            unsetKeys: proxyUnsetKeys,
            errorFormat: jsonErrorFormat ? "json" : nil,
            targetCommand: innerCmd,
            targetArguments: innerArgs
        )
        return CustomProviderLaunchPlan(
            command: vaultBinary.path,
            arguments: proxyArgs,
            environment: env,
            usesVaultProxy: true
        )
    }

    /// R05: Reads CtrlXVault metadata strictly so a corrupt/unreadable
    /// `providers.json` fails closed instead of downgrading to legacy Keychain.
    static func loadVaultMetadataStrict(
        store: VaultMetadataStore = VaultMetadataStore(),
        pluginID: String,
        providerID: String
    ) throws -> VaultProviderMetadata? {
        do {
            return try store.metadataThrowing(pluginID: pluginID, providerID: providerID)
        } catch let error as VaultError {
            throw error
        } catch {
            throw VaultError.processFailure(
                "Could not read CtrlXVault metadata index (~/.ctrlx/vault/providers.json): \(error.localizedDescription)"
            )
        }
    }

    /// R05/R17: Resolves CtrlXVault metadata strictly for API providers so a
    /// corrupt `providers.json` fails closed instead of downgrading to legacy
    /// Keychain, while bypassing Vault metadata lookup entirely for Antigravity
    /// ADC (which never uses CtrlXVault).
    static func resolveCustomProviderMetadata(
        store: VaultMetadataStore = VaultMetadataStore(),
        plugin: ManagedAccountPlugin,
        providerID: String
    ) throws -> VaultProviderMetadata? {
        if plugin == .antigravity && providerID == "adc" {
            return nil
        }
        return try loadVaultMetadataStrict(store: store, pluginID: plugin.pluginID, providerID: providerID)
    }

    private func launchCustomProvider(
        plugin: ManagedAccountPlugin,
        providerID: String,
        cliExecutable: String,
        pluginSettings: [String: Any]?,
        extraArgs: [String],
        registry: AccountRegistry,
        antigravityStandalone16Mode: Bool
    ) throws {
        let metadata = try Self.resolveCustomProviderMetadata(plugin: plugin, providerID: providerID)
        let plan = try Self.planCustomProviderLaunch(
            plugin: plugin,
            providerID: providerID,
            cliExecutable: cliExecutable,
            pluginSettings: pluginSettings,
            extraArgs: extraArgs,
            metadata: metadata,
            inheritedEnv: ProcessInfo.processInfo.environment,
            jsonErrorFormat: options.json,
            antigravityStandalone16Mode: antigravityStandalone16Mode,
            ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
            resolveVaultBinary: { VaultHelperClient.liveValue.resolveBinaryURL() },
            readLegacySecret: { LegacyLoginKeychain.readSecret(account: $0) }
        )
        try execReplacingProcess(command: plan.command, arguments: plan.arguments, environment: plan.environment)
    }

    /// Reads the configured CLI executable path from plugin `settings.json`
    /// (`command_path`, matching all Host plugins, `R12`), falling back to the
    /// plugin's default command name.
    static func configuredCLICommand(
        plugin: ManagedAccountPlugin,
        pluginSettings: [String: Any]? = nil
    ) -> String {
        let loaded = pluginSettings ?? loadPluginSettingsJSON(pluginID: plugin.pluginID)
        let trimmed = (loaded?["command_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false ? trimmed : nil) ?? plugin.defaultCommand
    }

    private static func detectAntigravityStandalone16Mode(
        executable: String,
        environment: [String: String]
    ) -> Bool {
        let process = Process()
        if executable.hasPrefix("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["--version"]
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executable, "--version"]
        }
        var env = environment
        env["TMUX_PANE"] = ""
        process.environment = env
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return true
        }
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning {
            process.terminate()
            return true
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return true }
        let output = outPipe.fileHandleForReading.readDataToEndOfFile()
        guard let versionText = String(bytes: output, encoding: .utf8) else { return true }
        let text = versionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text.wholeMatch(of: /(?:agy\s+)?([0-9]+)\.([0-9]+)\.[0-9]+/),
              let major = Int(match.output.1),
              let minor = Int(match.output.2) else {
            return true
        }
        return major > 1 || (major == 1 && minor >= 6)
    }

    private static func resolveConfiguredEnvKey(plugin: ManagedAccountPlugin, profile: [String: Any]?) -> String? {
        if let explicit = (profile?["environment_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        if plugin == .claudeCode, let authKind = profile?["auth_kind"] as? String {
            return authKind == "auth_token" ? "ANTHROPIC_AUTH_TOKEN" : "ANTHROPIC_API_KEY"
        }
        return nil
    }

    private static func resolveProviderEnvKey(
        plugin: ManagedAccountPlugin,
        providerID: String,
        configuredEnvKey: String?,
        metadata: VaultProviderMetadata?
    ) throws -> String {
        switch plugin {
        case .codex:
            if let metadata, metadata.authHeader != .authorizationBearer {
                throw VaultError.processFailure(
                    "Codex provider '\(providerID)' has incompatible Vault auth header '\(metadata.authHeader.rawValue)'. Re-save with --auth bearer."
                )
            }
            return configuredEnvKey ?? "OPENAI_API_KEY"
        case .claudeCode:
            let expectedFromMeta: String? = metadata.map { meta in
                switch meta.authHeader {
                case .xAPIKey:
                    "ANTHROPIC_API_KEY"
                case .anthropicAuthToken,
                     .authorizationBearer,
                     .xGoogAPIKey:
                    "ANTHROPIC_AUTH_TOKEN"
                }
            }
            if let configuredEnvKey, let expectedFromMeta, configuredEnvKey != expectedFromMeta {
                throw VaultError.processFailure(
                    "Claude Code provider '\(providerID)' expects \(configuredEnvKey) in settings, but CtrlXVault is bound to \(metadata!.authHeader.rawValue) (\(expectedFromMeta)). Re-save the API key to align auth type."
                )
            }
            return configuredEnvKey ?? expectedFromMeta ?? "ANTHROPIC_API_KEY"
        case .antigravity:
            if let metadata, metadata.authHeader != .xGoogAPIKey {
                throw VaultError.processFailure(
                    "Antigravity provider '\(providerID)' has incompatible Vault auth header '\(metadata.authHeader.rawValue)'. Re-save with --auth x-goog-api-key."
                )
            }
            return configuredEnvKey ?? "GEMINI_API_KEY"
        }
    }

    /// Validates Antigravity passthrough arguments and merges any safe user
    /// `--settings` overrides with enforced authentication (`modelProvider`),
    /// `customModelsConfig`, and 1.6+ standalone mode (`--no-server` +
    /// `agentViewOnStart:false`) (`R07`, `R08`).
    private static func prepareAntigravityArguments(
        passthroughArgs: [String],
        expectedModelProvider: String,
        profile: [String: Any]?,
        standalone16Mode: Bool
    ) throws -> [String] {
        var remaining: [String] = []
        var mergedSettings: [String: Any] = [:]
        var idx = 0
        while idx < passthroughArgs.count {
            let arg = passthroughArgs[idx]
            if arg == "--" {
                remaining.append(contentsOf: passthroughArgs[idx...])
                break
            }
            if arg == "--gemini_dir" || arg.hasPrefix("--gemini_dir=")
                || arg == "--gemini-dir" || arg.hasPrefix("--gemini-dir=")
                || arg == "--app_data_dir" || arg.hasPrefix("--app_data_dir=")
                || arg == "--app-data-dir" || arg.hasPrefix("--app-data-dir=") {
                throw VaultError.processFailure(
                    "Cannot pass \(arg) when launching Antigravity with a managed account or Provider; use `-a`/`--provider` instead."
                )
            }
            if standalone16Mode {
                if arg == "--no-server" || arg == "--no_server" {
                    idx += 1
                    continue
                }
                if arg.hasPrefix("--no-server=") || arg.hasPrefix("--no_server=") {
                    let value = String(arg.split(separator: "=", maxSplits: 1).dropFirst().first ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    if value == "true" || value == "1" {
                        idx += 1
                        continue
                    }
                    throw VaultError.processFailure(
                        "Cannot pass \(arg) when launching Antigravity 1.6+ in standalone mode."
                    )
                }
                if arg == "--server" {
                    throw VaultError.processFailure(
                        "Cannot pass \(arg) when launching Antigravity 1.6+ in standalone mode."
                    )
                }
                if arg.hasPrefix("--server=") {
                    let value = String(arg.dropFirst("--server=".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    if value == "false" || value == "0" {
                        idx += 1
                        continue
                    }
                    throw VaultError.processFailure(
                        "Cannot pass \(arg) when launching Antigravity 1.6+ in standalone mode."
                    )
                }
            }
            if arg == "--settings" || arg.hasPrefix("--settings=") {
                let rawSettings: String
                if arg == "--settings" {
                    guard idx + 1 < passthroughArgs.count else {
                        throw VaultError.processFailure("Passthrough --settings flag is missing its JSON value.")
                    }
                    rawSettings = passthroughArgs[idx + 1]
                    idx += 2
                } else {
                    rawSettings = String(arg.dropFirst("--settings=".count))
                    idx += 1
                }
                let data = Data(rawSettings.utf8)
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw VaultError.processFailure("Passthrough --settings must be a valid JSON object.")
                }
                if let overridden = obj["modelProvider"] as? String, overridden != expectedModelProvider {
                    throw VaultError.processFailure(
                        "Passthrough --settings specifies conflicting modelProvider '\(overridden)'."
                    )
                }
                if obj["modelProvider"] != nil && !(obj["modelProvider"] is String) {
                    throw VaultError.processFailure("Passthrough --settings specifies an invalid modelProvider.")
                }
                if standalone16Mode,
                   let rawAgentView = obj["agentViewOnStart"],
                   (rawAgentView as? Bool) != false {
                    throw VaultError.processFailure(
                        "Passthrough --settings cannot enable agentViewOnStart when launching a managed Antigravity session."
                    )
                }
                mergedSettings.merge(obj) { _, latest in latest }
                continue
            }
            remaining.append(arg)
            idx += 1
        }

        mergedSettings["modelProvider"] = expectedModelProvider
        if standalone16Mode {
            mergedSettings["agentViewOnStart"] = false
        }
        if let profile, (profile["custom_models_enabled"] as? Bool) == true {
            let defaultModel = (profile["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var ordered: [String] = []
            var seen = Set<String>()
            if !defaultModel.isEmpty, seen.insert(defaultModel).inserted {
                ordered.append(defaultModel)
            }
            if let models = profile["models"] as? [String] {
                for raw in models {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                        ordered.append(trimmed)
                    }
                }
            }
            if !ordered.isEmpty {
                var customModels: [String: [String: String]] = [:]
                for id in ordered {
                    let modelName = id.hasPrefix("gemini-api://") ? id : "gemini-api://\(id)"
                    customModels[id] = ["modelName": modelName, "label": id]
                }
                mergedSettings["customModelsConfig"] = ["customModels": customModels]
            }
        }

        var prefix: [String] = []
        if standalone16Mode {
            prefix.append("--no-server")
        }
        let encodedData = try JSONSerialization.data(withJSONObject: mergedSettings, options: [.sortedKeys])
        guard let settings = String(bytes: encodedData, encoding: .utf8) else {
            throw VaultError.processFailure("Could not encode Antigravity startup settings.")
        }
        prefix += ["--settings", settings]
        if
            let defaultModel = (profile?["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !defaultModel.isEmpty,
            !hasOption("--model", in: remaining) {
            prefix += ["--model", defaultModel]
        }
        return prefix + remaining
    }

    private static func codexProviderArgs(
        providerID: String,
        name: String,
        baseURL: String,
        envKey: String,
        model: String?,
        reasoningEffort: String?,
        modelCatalogPath: String?,
        passthroughArgs: [String]
    ) -> [String] {
        let prefix = "model_providers.\(providerID)"
        var args = [
            "-c", "model_provider=\(CodexPassthroughArguments.tomlString(providerID))",
            "-c", "\(prefix).name=\(CodexPassthroughArguments.tomlString(name))",
            "-c", "\(prefix).base_url=\(CodexPassthroughArguments.tomlString(baseURL))",
            "-c", "\(prefix).env_key=\(CodexPassthroughArguments.tomlString(envKey))",
            "-c", #"\#(prefix).wire_api="responses""#,
            "-c", "\(prefix).requires_openai_auth=false",
        ]
        if let reasoningEffort,
           !reasoningEffort.isEmpty,
           !CodexPassthroughArguments.hasConfigOverride("model_reasoning_effort", in: passthroughArgs) {
            args += ["-c", "model_reasoning_effort=\(CodexPassthroughArguments.tomlString(reasoningEffort))"]
        }
        if let modelCatalogPath,
           !modelCatalogPath.isEmpty,
           !CodexPassthroughArguments.hasConfigOverride("model_catalog_json", in: passthroughArgs) {
            args += ["-c", "model_catalog_json=\(CodexPassthroughArguments.tomlString(modelCatalogPath))"]
        }
        if !CodexPassthroughArguments.hasFlag("--no-daemon", in: passthroughArgs) {
            args.append("--no-daemon")
        }
        if let model, !model.isEmpty, !CodexPassthroughArguments.hasModelOverride(in: passthroughArgs) {
            args += ["--model", model]
        }
        return args
    }

    /// Mirrors `ClaudeCodePluginCore` (`--effort` + `--settings` modelPicker JSON)
    /// while respecting explicit passthrough overrides (`R54`).
    private static func claudeProviderArgs(profile: [String: Any]?, passthroughArgs: [String]) -> [String] {
        guard let profile else { return [] }
        var args: [String] = []
        if
            let effort = (profile["reasoning_effort"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !effort.isEmpty,
            !hasOption("--effort", in: passthroughArgs) {
            args += ["--effort", effort]
        }
        if !hasOption("--settings", in: passthroughArgs),
           let settingsJSON = claudeModelPickerSettingsJSON(profile: profile) {
            args += ["--settings", settingsJSON]
        }
        return args
    }

    private static func hasOption(_ name: String, in arguments: [String]) -> Bool {
        for arg in arguments {
            if arg == "--" { break }
            if arg == name || arg.hasPrefix(name + "=") {
                return true
            }
        }
        return false
    }

    private static func claudeModelPickerSettingsJSON(profile: [String: Any]) -> String? {
        let defaultModel = (profile["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var ordered: [String] = []
        var seen = Set<String>()
        if !defaultModel.isEmpty, seen.insert(defaultModel).inserted {
            ordered.append(defaultModel)
        }
        if let models = profile["models"] as? [String] {
            for raw in models {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                    ordered.append(trimmed)
                }
            }
        }
        guard !ordered.isEmpty else { return nil }
        let payload: [String: Any] = [
            "modelPicker": [
                "replaceBuiltInOptions": true,
                "options": ordered.map { ["model": $0, "label": $0] },
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return nil
        }
        return String(bytes: data, encoding: .utf8)
    }

    /// Preserves the CtrlX Codex native control plane (`native_chat.py launch`)
    /// inside CtrlX panes while remaining outermost under `CtrlXVault`.
    private static func wrapCodexNativeChatIfPresent(
        plugin: ManagedAccountPlugin,
        command: String,
        arguments: [String],
        environment: [String: String]
    ) -> (String, [String]) {
        guard
            plugin == .codex,
            let launcher = environment["CTRLX_CODEX_CHAT_LAUNCHER"],
            !launcher.isEmpty,
            !arguments.contains(where: { $0 == "--remote" || $0.hasPrefix("--remote=") }) else {
            return (command, arguments)
        }
        return ("/usr/bin/python3", ["-I", launcher, "launch", command] + arguments)
    }

    static func loadPluginSettingsJSON(pluginID: String, settingsURL: URL? = nil) -> [String: Any]? {
        try? loadPluginSettingsJSONThrowing(pluginID: pluginID, settingsURL: settingsURL)
    }

    static func loadPluginSettingsJSONThrowing(pluginID: String, settingsURL: URL? = nil) throws -> [String: Any]? {
        let url = settingsURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ctrlx/state/plugins/\(pluginID)/settings.json")
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return nil
        } catch {
            throw VaultError.processFailure("Could not read \(pluginID) plugin settings at \(url.path): \(error.localizedDescription)")
        }
        guard !data.isEmpty else {
            throw VaultError.processFailure("Could not parse \(pluginID) plugin settings at \(url.path): file is empty.")
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw VaultError.processFailure("Could not parse \(pluginID) plugin settings at \(url.path): \(error.localizedDescription)")
        }
        guard let dict = object as? [String: Any] else {
            throw VaultError.processFailure("Invalid \(pluginID) plugin settings at \(url.path): expected JSON object.")
        }
        try validatePluginSettingsSchema(pluginID: pluginID, data: data, dict: dict, url: url)
        return dict
    }

    private enum StrictLogLevel: String, Decodable {
        case debug, info, warn, error
    }

    private enum StrictCodexReasoningEffort: String, Decodable {
        case none, minimal, low, medium, high, xhigh, max, ultra
    }

    private enum StrictClaudeAuthKind: String, Decodable {
        case apiKey = "api_key"
        case authToken = "auth_token"
    }

    private enum StrictClaudeReasoningEffort: String, Decodable {
        case low, medium, high, xhigh, max
    }

    private struct StrictModelShortcuts: Decodable {
        let models: [String]
        let efforts: [String]
    }

    private struct StrictCodexProviderProfile: Decodable {
        let id: String
        let name: String
        let baseURL: String
        let model: String
        let models: [String]?
        let environmentKey: String
        let reasoningEffort: StrictCodexReasoningEffort?
        let storageMode: String?

        private enum CodingKeys: String, CodingKey {
            case id, name, model, models
            case baseURL = "base_url"
            case environmentKey = "environment_key"
            case reasoningEffort = "reasoning_effort"
            case storageMode = "storage_mode"
        }
    }

    private struct StrictCodexSettingsSchema: Decodable {
        let commandPath: String?
        let autoRun: Bool?
        let logLevel: StrictLogLevel?
        let closePaneOnSessionEnd: Bool?
        let additionalConfigFolders: [String]?
        let exportTelemetry: Bool?
        let providers: [StrictCodexProviderProfile]?
        let defaultProviderID: String?
        let modelShortcutDefaults: [String: StrictModelShortcuts]?

        private enum CodingKeys: String, CodingKey {
            case providers
            case commandPath = "command_path"
            case autoRun = "auto_run"
            case logLevel = "log_level"
            case closePaneOnSessionEnd = "close_pane_on_session_end"
            case additionalConfigFolders = "additional_config_folders"
            case exportTelemetry = "export_telemetry"
            case defaultProviderID = "default_provider_id"
            case modelShortcutDefaults = "model_shortcut_defaults"
        }
    }

    private struct StrictClaudeProviderProfile: Decodable {
        let id: String
        let name: String
        let baseURL: String
        let model: String
        let models: [String]?
        let authKind: StrictClaudeAuthKind
        let environmentKey: String
        let reasoningEffort: StrictClaudeReasoningEffort?
        let contextWindowTokens: Int?
        let storageMode: String?

        private enum CodingKeys: String, CodingKey {
            case id, name, model, models
            case baseURL = "base_url"
            case authKind = "auth_kind"
            case environmentKey = "environment_key"
            case reasoningEffort = "reasoning_effort"
            case contextWindowTokens = "context_window_tokens"
            case storageMode = "storage_mode"
        }
    }

    private struct StrictClaudeSettingsSchema: Decodable {
        let commandPath: String?
        let autoRun: Bool?
        let logLevel: StrictLogLevel?
        let additionalConfigFolders: [String]?
        let closePaneOnSessionEnd: Bool?
        let detectFalseStops: Bool?
        let providers: [StrictClaudeProviderProfile]?
        let defaultProviderID: String?
        let modelShortcutDefaults: [String: StrictModelShortcuts]?

        private enum CodingKeys: String, CodingKey {
            case providers
            case commandPath = "command_path"
            case autoRun = "auto_run"
            case logLevel = "log_level"
            case additionalConfigFolders = "additional_config_folders"
            case closePaneOnSessionEnd = "close_pane_on_session_end"
            case detectFalseStops = "detect_false_stops"
            case defaultProviderID = "default_provider_id"
            case modelShortcutDefaults = "model_shortcut_defaults"
        }
    }

    private struct StrictAntigravityProviderProfile: Decodable {
        let id: String
        let name: String
        let baseURL: String
        let model: String?
        let models: [String]?
        let environmentKey: String?
        let reasoningEffort: String?
        let storageMode: String?
        let customModelsEnabled: Bool?

        private enum CodingKeys: String, CodingKey {
            case id, name, model, models
            case baseURL = "base_url"
            case environmentKey = "environment_key"
            case reasoningEffort = "reasoning_effort"
            case storageMode = "storage_mode"
            case customModelsEnabled = "custom_models_enabled"
        }
    }

    private struct StrictAntigravitySettingsSchema: Decodable {
        let commandPath: String?
        let autoRun: Bool?
        let logLevel: StrictLogLevel?
        let additionalConfigFolders: [String]?
        let nativeMode: String?
        let nativeAgent: String?
        let nativeAuthentication: String?
        let closePaneOnSessionEnd: Bool?
        let providers: [StrictAntigravityProviderProfile]?
        let defaultProviderID: String?
        let modelShortcutDefaults: [String: StrictModelShortcuts]?

        private enum CodingKeys: String, CodingKey {
            case providers
            case commandPath = "command_path"
            case autoRun = "auto_run"
            case logLevel = "log_level"
            case additionalConfigFolders = "additional_config_folders"
            case nativeMode = "native_mode"
            case nativeAgent = "native_agent"
            case nativeAuthentication = "native_authentication"
            case closePaneOnSessionEnd = "close_pane_on_session_end"
            case defaultProviderID = "default_provider_id"
            case modelShortcutDefaults = "model_shortcut_defaults"
        }
    }

    /// Mirrors Host `CodexSettings.decodeStrict` / `ClaudeCodeSettings.decodeStrict` /
    /// `AntigravitySettings.decodeStrict` so malformed provider entries (e.g.
    /// `{"providers":[{"id":123}]}`) fail closed consistently on offline CLI too.
    private static func validatePluginSettingsSchema(
        pluginID: String,
        data: Data,
        dict: [String: Any],
        url: URL
    ) throws {
        do {
            switch pluginID {
            case ManagedAccountPlugin.codex.pluginID:
                _ = try JSONDecoder().decode(StrictCodexSettingsSchema.self, from: data)
            case ManagedAccountPlugin.claudeCode.pluginID:
                _ = try JSONDecoder().decode(StrictClaudeSettingsSchema.self, from: data)
            case ManagedAccountPlugin.antigravity.pluginID:
                if let rawProviders = dict["providers"], !(rawProviders is [[String: Any]]) {
                    throw VaultError.processFailure("Invalid \(pluginID) plugin settings at \(url.path): 'providers' must be an array.")
                }
                _ = try JSONDecoder().decode(StrictAntigravitySettingsSchema.self, from: data)
            default:
                if let rawProviders = dict["providers"], !(rawProviders is NSNull), !(rawProviders is [[String: Any]]) {
                    throw VaultError.processFailure("Invalid \(pluginID) plugin settings at \(url.path): 'providers' must be an array.")
                }
                if let rawDefault = dict["default_provider_id"], !(rawDefault is NSNull), !(rawDefault is String) {
                    throw VaultError.processFailure("Invalid \(pluginID) plugin settings at \(url.path): 'default_provider_id' must be a string.")
                }
            }
        } catch let error as VaultError {
            throw error
        } catch {
            throw VaultError.processFailure("Invalid \(pluginID) plugin settings at \(url.path): \(error.localizedDescription)")
        }
    }

    private func execReplacingProcess(command: String, arguments: [String], environment: [String: String]) throws -> Never {
        for (key, value) in environment {
            setenv(key, value, 1)
        }
        // Clear any keys removed from inherited environment.
        for key in ProcessInfo.processInfo.environment.keys where environment[key] == nil {
            unsetenv(key)
        }
        let argv = ([command] + arguments).map { strdup($0) } + [nil]
        defer {
            for ptr in argv where ptr != nil { free(ptr) }
        }
        argv.withUnsafeBufferPointer { buf in
            if command.hasPrefix("/") {
                _ = execv(command, buf.baseAddress!)
            } else {
                _ = execvp(command, buf.baseAddress!)
            }
        }
        throw ValidationError("Failed to execute '\(command)': \(String(cString: strerror(errno)))")
    }
}
