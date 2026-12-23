import ClaudeCodePluginCore
import CodexPluginCore
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
#if os(macOS)
    import CtrlxVaultCore
    import CtrlxVaultProtocol
#endif
import Dependencies
import Foundation

extension AppCoordinator {
    func handleSetAgentModelShortcuts(_ request: SetAgentModelShortcuts, paneID: String) async throws -> AgentModelShortcutPreferences {
        let captured = try await tmuxService.captureWorkspacePane(target: paneID)
        let value = try agentModelPreferences.update(request, current: captured.identity)
        await connectedViewerManager?.pushSessionStateToAll()
        return value
    }

    func newAgentModelShortcuts(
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
        let data = pluginSettingsData(id: pluginID)
        switch pluginID {
        case CodexPluginCore.pluginID:
            return CodexSettings.decode(from: data).modelShortcuts(forProviderID: effectiveProviderID)
        case "traex":
            let settings = CodexSettings.decode(from: data)
            return settings.modelShortcutDefaults[(effectiveProviderID ?? settings.resolvedDefaultProviderID) ?? ""] ?? .init()
        case ClaudeCodePluginCore.pluginID:
            return ClaudeCodeSettings.decode(from: data).modelShortcuts(forProviderID: effectiveProviderID)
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
            if ManagedAccountPlugin(rawValue: pluginID) != nil {
                @Dependency(AccountRegistryClient.self) var registry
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
            }
        #endif
        return nil
    }

    func forkAgentModelShortcuts(pluginID: String, providerID: String?) -> AgentModelShortcuts {
        // Fork's omitted Provider means current CLI configuration, not the
        // configured New Agent default. Its settings row uses the empty key.
        newAgentModelShortcuts(pluginID: pluginID, providerID: providerID ?? "")
    }

    /// Export only metadata through the same native catalog reader as the status bar.
    func agentProviderModels(pluginID: String, providerID: String?) async throws -> [AgentModelOption] {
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
                return custom
            }
            if let claude = core as? ClaudeCodePluginCore, let custom = await claude.customProviderModelOptions(providerID: providerID) {
                return custom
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
        let context = AgentModelContext(
            invocation: .init(executable: path, arguments: launch.args, providerID: launch.env[AgentProviderEnvironment.markerKey], version: version),
            environment: environment, directory: directory
        )
        if let issue = models.modelRuntimeIssue(context) {
            throw AgentModelError(issue)
        }
        return try await models.modelOptions(context)
    }
}
