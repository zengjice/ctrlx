import CtrlxServerCore
import CtrlxServerWorkflows
import AntigravityPluginCore
import ClaudeCodePluginCore
import CodexPluginCore
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
#if os(macOS)
    import CtrlxVaultCore
    import CtrlxVaultProtocol
#endif
import Dependencies
import Foundation

extension AppCoordinator {
    package func handleSetAgentModelShortcuts(_ request: SetAgentModelShortcuts, paneID: String) async throws -> AgentModelShortcutPreferences {
        let captured = try await tmuxService.captureWorkspacePane(target: paneID)
        let value = try agentModelPreferences.update(request, current: captured.identity)
        await connectedViewerManager?.pushSessionStateToAll()
        return value
    }

    package func newAgentModelShortcuts(
        pluginID: String,
        providerID: String?,
        workingDirectory: String? = nil,
        prepared: RoomLaunchPreparation? = nil
    ) -> AgentModelShortcuts {
        let effectiveProviderID = resolvedLaunchProviderIDForShortcuts(
            pluginID: pluginID,
            requestedProviderID: providerID,
            workingDirectory: workingDirectory,
            prepared: prepared
        )
        return configuredAgentModelShortcuts(pluginID: pluginID, effectiveProviderID: effectiveProviderID)
    }

    private func configuredAgentModelShortcuts(
        pluginID: String,
        effectiveProviderID: String?
    ) -> AgentModelShortcuts {
        let data = pluginSettingsData(id: pluginID)
        switch pluginID {
        case CodexPluginCore.pluginID:
            return CodexSettings.decode(from: data).modelShortcuts(forProviderID: effectiveProviderID)
        case "traex":
            let settings = CodexSettings.decode(from: data)
            return settings.modelShortcutDefaults[(effectiveProviderID ?? settings.resolvedDefaultProviderID) ?? ""] ?? .init()
        case ClaudeCodePluginCore.pluginID:
            return ClaudeCodeSettings.decode(from: data).modelShortcuts(forProviderID: effectiveProviderID)
        case AntigravityPluginCore.pluginID:
            return AntigravitySettings.decode(from: data).modelShortcuts(forProviderID: effectiveProviderID)
        default:
            return .init()
        }
    }

    private func resolvedLaunchProviderIDForShortcuts(
        pluginID: String,
        requestedProviderID: String?,
        workingDirectory: String?,
        prepared: RoomLaunchPreparation?
    ) -> String? {
        if let launched = prepared?.launch?.env[AgentProviderEnvironment.markerKey], !launched.isEmpty {
            return launched
        }
        // Preserve Fork's explicit empty-string sentinel (`providerID == ""`).
        if let requestedProviderID {
            return requestedProviderID
        }
        #if os(macOS)
            if let managedPlugin = ManagedAccountPlugin(rawValue: pluginID) {
                let registry = accountRegistryClient
                let cwd = (workingDirectory?.isEmpty == false) ? workingDirectory : nil
                let resolved = try? registry.resolveLaunchTarget(pluginID, nil, cwd)
                if let resolved, resolved.matchedProjectBinding {
                    return resolved.providerID
                }
                let data = pluginSettingsData(id: pluginID)
                let settingsDefault: String? = switch pluginID {
                case CodexPluginCore.pluginID:
                    CodexSettings.decode(from: data).defaultProviderID
                case ClaudeCodePluginCore.pluginID:
                    ClaudeCodeSettings.decode(from: data).defaultProviderID
                case AntigravityPluginCore.pluginID:
                    AntigravitySettings.decode(from: data).effectiveSettingsDefaultProviderID()
                default:
                    nil
                }
                if let settingsDefault,
                   !ManagedSubscriptionProviderID.isOfficialSubscription(settingsDefault, pluginID: pluginID) {
                    return settingsDefault
                }
                if let resolved {
                    return resolved.providerID
                }
                return managedPlugin.builtInProviderID
            }
        #endif
        return nil
    }

    package func forkAgentModelShortcuts(pluginID: String, providerID: String?) -> AgentModelShortcuts {
        // Fork's omitted Provider means current CLI configuration, not the
        // configured New Agent default. Its settings row uses the empty key.
        newAgentModelShortcuts(pluginID: pluginID, providerID: providerID ?? "")
    }

    /// Resolves shortcut defaults for a resumed historical role without
    /// consulting current `--here` project bindings or later global defaults.
    package func resumedAgentModelShortcuts(
        descriptor: AgentResumeDescriptor,
        prepared: RoomLaunchPreparation? = nil
    ) -> AgentModelShortcuts {
        let effectiveProviderID = resolvedResumedProviderIDForShortcuts(
            descriptor: descriptor,
            prepared: prepared
        )
        return configuredAgentModelShortcuts(pluginID: descriptor.pluginID, effectiveProviderID: effectiveProviderID)
    }

    private func resolvedResumedProviderIDForShortcuts(
        descriptor: AgentResumeDescriptor,
        prepared: RoomLaunchPreparation?
    ) -> String {
        if let launched = prepared?.launch?.env[AgentProviderEnvironment.markerKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !launched.isEmpty {
            return launched
        }
        if let recorded = descriptor.providerID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !recorded.isEmpty {
            return recorded
        }
        #if os(macOS)
            if let managedPlugin = ManagedAccountPlugin(rawValue: descriptor.pluginID) {
                if !descriptor.configurationRoot.isEmpty,
                   let matched = accountRegistryClient.accounts(descriptor.pluginID).first(where: {
                       Self.pathsMatch($0.path, descriptor.configurationRoot)
                   }) {
                    return matched.providerID
                }
                let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(managedPlugin.defaultDirectoryName).path
                if descriptor.usesDefaultConfiguration
                    || (!descriptor.configurationRoot.isEmpty && Self.pathsMatch(descriptor.configurationRoot, defaultRoot)) {
                    return managedPlugin.builtInProviderID
                }
            }
        #endif
        return ""
    }

    private static func pathsMatch(_ lhs: String, _ rhs: String) -> Bool {
        let lhsURL = URL(fileURLWithPath: lhs)
        let rhsURL = URL(fileURLWithPath: rhs)
        return lhsURL.standardizedFileURL.path == rhsURL.standardizedFileURL.path
            || lhsURL.resolvingSymlinksInPath().standardizedFileURL.path
            == rhsURL.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Resolves the effective Provider ID that a fresh launch would use for
    /// pre-launch model discovery and validation (Workflow catalog, Orbie
    /// engines, and launch-time model checks).
    ///
    /// Distinguishes genuinely unconfigured defaults (which fall back to
    /// built-in Official for Codex, Claude Code, and Antigravity) from corrupt
    /// account registry files or deleted custom defaults (which fail closed).
    package func resolvedPrelaunchModelProviderID(
        pluginID: String,
        requestedProviderID: String?,
        workingDirectory: String? = nil
    ) throws -> String? {
        if let requested = requestedProviderID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !requested.isEmpty {
            return requested
        }
        #if os(macOS)
            if let managedPlugin = ManagedAccountPlugin(rawValue: pluginID) {
                let cwd: String?
                if let trimmed = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    cwd = RoomDirectoryPath.expanded(
                        trimmed,
                        hostHome: FileManager.default.homeDirectoryForCurrentUser.path
                    ) ?? trimmed
                } else {
                    cwd = nil
                }
                let resolved = try accountRegistryClient.resolveLaunchTarget(pluginID, nil, cwd)
                if let resolved, resolved.matchedProjectBinding {
                    return resolved.providerID
                }
                let rawSettingsData = try readPluginSettingsDataStrictIfConfigured(id: pluginID)
                let settingsDefault: String?
                if let rawSettingsData {
                    guard !rawSettingsData.isEmpty else {
                        throw AgentProviderError("Could not parse \(pluginID) plugin settings: file is empty.")
                    }
                    settingsDefault = switch pluginID {
                    case CodexPluginCore.pluginID:
                        try CodexSettings.decodeStrict(from: rawSettingsData).defaultProviderID?.trimmingCharacters(in: .whitespacesAndNewlines)
                    case ClaudeCodePluginCore.pluginID:
                        try ClaudeCodeSettings.decodeStrict(from: rawSettingsData).defaultProviderID?.trimmingCharacters(in: .whitespacesAndNewlines)
                    case AntigravityPluginCore.pluginID:
                        try AntigravitySettings.decodeStrict(from: rawSettingsData).effectiveSettingsDefaultProviderID()?.trimmingCharacters(in: .whitespacesAndNewlines)
                    default:
                        nil
                    }
                } else {
                    settingsDefault = nil
                }
                if let settingsDefault, !settingsDefault.isEmpty,
                   !ManagedSubscriptionProviderID.isOfficialSubscription(settingsDefault, pluginID: pluginID) {
                    return settingsDefault
                }
                if let resolved {
                    return resolved.providerID
                }
                return managedPlugin.builtInProviderID
            }
        #endif
        return agentProviderPresentation(id: pluginID).defaultProviderID
    }

    /// Export only metadata through the same native catalog reader as the status bar.
    package func agentProviderModels(pluginID: String, providerID: String?, refresh: Bool = false) async throws -> [AgentModelOption] {
        try await agentProviderModelResolution(pluginID: pluginID, providerID: providerID, refresh: refresh).models
    }

    package func agentProviderModelResolution(
        pluginID: String,
        providerID: String?,
        refresh: Bool = false
    ) async throws -> AgentModelCatalogCache.Resolution {
        let startCatalogGeneration = agentModelCatalogCache.generationToken(forPluginID: pluginID)
        let agent = InstallableAgentCLI(rawValue: pluginID)
        guard
            let core = pluginRegistry?.core(pluginID),
            let models = core as? any AgentModelProviding else {
            throw AgentModelError("Model shortcuts are not available for this Agent.")
        }
        let directory = FileManager.default.homeDirectoryForCurrentUser.path
        // Custom API Providers use their configured model list directly so opening
        // Settings → Model Shortcuts never invokes CtrlXVault or prompts Touch ID.
        if let providerID {
            if let codex = core as? CodexPluginCore, let custom = await codex.customProviderModelOptions(providerID: providerID) {
                return .init(models: custom, scopeDigest: "", version: 1, fromStaleCache: false)
            }
            if let claude = core as? ClaudeCodePluginCore, let custom = await claude.customProviderModelOptions(providerID: providerID) {
                return .init(models: custom, scopeDigest: "", version: 1, fromStaleCache: false)
            }
            if let agy = core as? AntigravityPluginCore, let custom = await agy.customProviderModelOptions(providerID: providerID) {
                return .init(models: custom, scopeDigest: "", version: 1, fromStaleCache: false)
            }
        }
        let launch: LaunchCommand
        if let providerID {
            guard
                let selecting = core as? any AgentProviderSelecting,
                let command = try await selecting.commandForLaunch(projectPath: directory, providerID: providerID) else {
                throw AgentModelError("The Provider could not be loaded. Check its launch settings.")
            }
            launch = CodexNativeChatLaunch.unwrapped(command)
        } else {
            // This row means the CLI configuration, independently of the chosen launch default.
            let data = pluginSettingsData(id: pluginID)
            let command: String = if let agent {
                AgentCLICommandSettings.command(in: data, agent: agent)
            } else if pluginID == "traex" {
                CodexDistribution.traex.settings(from: data).commandPath
            } else {
                {
                    let configured = SidecarPluginSettings.decode(from: data).commandPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    return configured.isEmpty ? (models.modelDiscoveryCommand ?? pluginID) : configured
                }()
            }
            launch = LaunchCommand(command: command)
        }
        let path: String
        let version: String?
        if let agent {
            @Dependency(AgentCLIClient.self) var cli
            guard case let .available(resolved, detected, _) = await cli.inspect(agent, launch.command) else {
                throw AgentModelError("The Agent CLI is unavailable. Check Agent Setup before refreshing models.")
            }
            path = resolved
            version = detected
        } else {
            @Dependency(AgentResumeExecutableClient.self) var executables
            @Dependency(WorkspaceAgentProcessClient.self) var processes
            path = try await executables.resolve(nil, launch.command)
            version = await processes.version(path)
        }
        @Dependency(LoginShellPath.self) var loginPath
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = ProcessRunner.effectivePath(resolved: loginPath.resolve(), inherited: environment["PATH"])
        for key in launch.unsetEnvironment {
            environment.removeValue(forKey: key)
        }
        environment.merge(launch.env) { _, override in override }
        let configurationRoots = Self.modelConfigurationRoots(from: environment, arguments: launch.args)
        let context = AgentModelContext(
            invocation: .init(
                executable: path,
                arguments: launch.args,
                configurationRoots: configurationRoots,
                providerID: launch.env[AgentProviderEnvironment.markerKey],
                version: version
            ),
            environment: environment,
            directory: directory
        )
        if let issue = await models.resolveModelRuntimeIssue(context) {
            throw AgentModelError(issue)
        }
        let resolution = try await resolveModelCatalog(
            pluginID: pluginID,
            provider: models,
            context: context,
            forceRefresh: refresh
        )
        // R04/R05: Settings and Orbie must never consume models discovered under
        // invalidated settings for this plugin (or global invalidation), while
        // remaining isolated from unrelated plugins saving settings.
        guard agentModelCatalogCache.generationToken(forPluginID: pluginID) == startCatalogGeneration else {
            throw AgentModelError("Agent settings changed while loading models. Retry the request.")
        }
        return resolution
    }

    private static let modelConfigurationRootKeys: Set<String> = [
        "CODEX_HOME",
        "TRAE_HOME",
        "CLAUDE_CONFIG_DIR",
        "ANTIGRAVITY_APP_DATA_DIR",
        "ANTIGRAVITY_GEMINI_DIR",
        "OPENCODE_CONFIG_DIR",
        "OPENCODE_CONFIG",
        "OPENCODE_DB",
        "XDG_CONFIG_HOME",
        "XDG_DATA_HOME",
        "XDG_STATE_HOME",
        "XDG_CACHE_HOME",
        "PI_CODING_AGENT_DIR",
        "PI_CODING_AGENT_SESSION_DIR",
        "GOOGLE_APPLICATION_CREDENTIALS",
    ]

    /// Extracts resolved configuration root overrides from a synthesized launch
    /// command's environment and CLI directory flags so provider/Orbie model
    /// discovery queries the selected account's root instead of Default (`R16`).
    package static func modelConfigurationRoots(
        from environment: [String: String],
        arguments: [String]
    ) -> [String: String] {
        var roots: [String: String] = [:]
        for key in modelConfigurationRootKeys {
            if let value = environment[key], value.hasPrefix("/") {
                roots[key] = value
            }
        }
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" { break }
            if arg == "--gemini_dir" || arg == "--gemini-dir", idx + 1 < arguments.count {
                let value = arguments[idx + 1]
                if value.hasPrefix("/") {
                    roots["ANTIGRAVITY_GEMINI_DIR"] = value
                }
                idx += 2
                continue
            }
            if arg.hasPrefix("--gemini_dir=") || arg.hasPrefix("--gemini-dir=") {
                let value = String(arg.dropFirst("--gemini_dir=".count))
                if value.hasPrefix("/") {
                    roots["ANTIGRAVITY_GEMINI_DIR"] = value
                }
                idx += 1
                continue
            }
            if arg == "--app_data_dir" || arg == "--app-data-dir", idx + 1 < arguments.count {
                let value = arguments[idx + 1]
                if value.hasPrefix("/") {
                    roots["ANTIGRAVITY_APP_DATA_DIR"] = value
                }
                idx += 2
                continue
            }
            if arg.hasPrefix("--app_data_dir=") || arg.hasPrefix("--app-data-dir=") {
                let value = String(arg.dropFirst("--app_data_dir=".count))
                if value.hasPrefix("/") {
                    roots["ANTIGRAVITY_APP_DATA_DIR"] = value
                }
                idx += 1
                continue
            }
            idx += 1
        }
        return roots
    }
}
