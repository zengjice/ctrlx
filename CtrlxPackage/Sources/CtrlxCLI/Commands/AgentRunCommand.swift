import ArgumentParser
import CtrlxVaultCore
import CtrlxVaultProtocol
import Darwin
import Foundation

/// Pure local offline launch command (`ctrlx agent run <codex|claude-code>`).
/// Works identically in external terminals (Ghostty / iTerm2 / tmux) and inside
/// CtrlX panes without requiring the CtrlX GUI Host to be running.
struct AgentRunCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Launch Codex or Claude Code locally with a managed subscription account or Tier-3 CtrlXVault provider"
    )
    @Argument(help: "Plugin ID: codex or claude-code") var pluginID: String
    @Option(name: [.short, .long], help: "Managed subscription account alias, short ID (c1/k1), or 'default'") var account: String?
    @Option(name: .long, help: "Provider ID (e.g. openai:c1, anthropic:k1, or custom Vault provider ID)") var provider: String?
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
        let pluginSettings = Self.loadPluginSettingsJSON(pluginID: plugin.pluginID)
        let cliExecutable = (pluginSettings?["command_path"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? plugin.defaultCommand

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
                    registry: registry
                )
            } catch let error as VaultError {
                try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
            }

        case let .subscription(resolved):
            let plan = Self.planSubscriptionLaunch(
                plugin: plugin,
                resolved: resolved,
                cliExecutable: cliExecutable,
                extraArgs: extraArgs,
                inheritedEnv: ProcessInfo.processInfo.environment
            )
            try execReplacingProcess(command: plan.command, arguments: plan.arguments, environment: plan.environment)
        }
    }

    struct SubscriptionLaunchPlan: Equatable {
        let command: String
        let arguments: [String]
        let environment: [String: String]
    }

    /// Plans an official subscription launch matching Host plugin semantics (`R58`):
    /// - When explicitly selected (`-a` / `--provider`), matched via `--here`,
    ///   or configured in `accounts.json` default: switches home dir, scrubs
    ///   API keys, tags `CTRLX_AGENT_PROVIDER_ID`, and for Codex pins
    ///   `-c model_provider="openai"` unless overridden in passthrough args.
    /// - When untouched (never selected/bound/configured): preserves native CLI
    ///   configuration without overriding `model_provider`.
    static func planSubscriptionLaunch(
        plugin: ManagedAccountPlugin,
        resolved: ResolvedSubscriptionLaunch,
        cliExecutable: String,
        extraArgs: [String],
        inheritedEnv: [String: String]
    ) -> SubscriptionLaunchPlan {
        var env = inheritedEnv
        var args = extraArgs

        if resolved.isExplicitOrConfigured {
            for key in plugin.unsetAPIEnvironmentKeys {
                env.removeValue(forKey: key)
            }
            if resolved.usesDefaultDirectory {
                env.removeValue(forKey: plugin.homeEnvironmentVariable)
            } else {
                env[plugin.homeEnvironmentVariable] = resolved.configDirectory.path
            }
            env["CTRLX_AGENT_PROVIDER_ID"] = resolved.providerID
            if plugin == .codex, !CodexPassthroughArguments.hasConfigOverride("model_provider", in: extraArgs) {
                args = ["-c", #"model_provider="openai""#] + args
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
            !ManagedSubscriptionProviderID.isOfficialSubscription(settingsDefault, pluginID: plugin.pluginID),
            let providers = pluginSettings?["providers"] as? [[String: Any]],
            providers.contains(where: { ($0["id"] as? String) == settingsDefault }) {
            return .customProvider(settingsDefault)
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
        ensureCleanCodexAPI: () throws -> URL,
        resolveVaultBinary: () -> URL?,
        readLegacySecret: (String) -> String?,
        prepareCodexModelCatalog: ((_ providerID: String, _ providerName: String, _ modelIDs: [String], _ reasoningEffort: String?) throws -> URL)? = nil
    ) throws -> CustomProviderLaunchPlan {
        let configuredProfile = (pluginSettings?["providers"] as? [[String: Any]])?
            .first(where: { ($0["id"] as? String) == providerID })

        let baseURL = (configuredProfile?["base_url"] as? String) ?? metadata?.allowedBaseUrl
        guard let baseURL, !baseURL.isEmpty else {
            throw VaultError.notFound(
                "Provider '\(providerID)' was not found in \(plugin.displayName) settings or CtrlXVault."
            )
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
        for key in plugin.unsetAPIEnvironmentKeys {
            env.removeValue(forKey: key)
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
        let isVaultBacked = storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue || metadata != nil

        if !isVaultBacked {
            let account = VaultLaunchSpec.keychainAccount(pluginID: plugin.pluginID, providerID: providerID)
            let isLoopback = storageMode == VaultProviderStorageMode.directLoopback.rawValue
                || VaultLaunchSpec.isLoopbackBaseURL(baseURL)
            let resolvedKey: String
            if let saved = readLegacySecret(account), !saved.isEmpty {
                resolvedKey = saved
            } else if isLoopback {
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

    private func launchCustomProvider(
        plugin: ManagedAccountPlugin,
        providerID: String,
        cliExecutable: String,
        pluginSettings: [String: Any]?,
        extraArgs: [String],
        registry: AccountRegistry
    ) throws {
        let metadata = VaultMetadataStore().metadata(pluginID: plugin.pluginID, providerID: providerID)
        let plan = try Self.planCustomProviderLaunch(
            plugin: plugin,
            providerID: providerID,
            cliExecutable: cliExecutable,
            pluginSettings: pluginSettings,
            extraArgs: extraArgs,
            metadata: metadata,
            inheritedEnv: ProcessInfo.processInfo.environment,
            jsonErrorFormat: options.json,
            ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
            resolveVaultBinary: { VaultHelperClient.liveValue.resolveBinaryURL() },
            readLegacySecret: { LegacyLoginKeychain.readSecret(account: $0) }
        )
        try execReplacingProcess(command: plan.command, arguments: plan.arguments, environment: plan.environment)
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
                     .authorizationBearer:
                    "ANTHROPIC_AUTH_TOKEN"
                }
            }
            if let configuredEnvKey, let expectedFromMeta, configuredEnvKey != expectedFromMeta {
                throw VaultError.processFailure(
                    "Claude Code provider '\(providerID)' expects \(configuredEnvKey) in settings, but CtrlXVault is bound to \(metadata!.authHeader.rawValue) (\(expectedFromMeta)). Re-save the API key to align auth type."
                )
            }
            return configuredEnvKey ?? expectedFromMeta ?? "ANTHROPIC_API_KEY"
        }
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
        return String(decoding: data, as: UTF8.self)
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
        let url = settingsURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ctrlx/state/plugins/\(pluginID)/settings.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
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
