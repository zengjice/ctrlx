import AntigravityPluginCore
import ClaudeCodePluginCore
import CodexPluginCore
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies

extension AppCoordinator {
    static func forkPromptLaunch(
        pluginID: String,
        preparation: RoomLaunchPreparation,
        agentLaunchPresent: Bool
    ) -> TmuxService.AgentPromptLaunchContext? {
        guard
            agentLaunchPresent,
            let directory = preparation.workingDirectory,
            let mode = preparation.folderTrustLaunchMode(isFork: true) else { return nil }
        return .init(pluginID: pluginID, mode: mode, directory: directory)
    }

    func agentForkSourceInvocation(_ source: AgentForkSource) async throws -> AgentResumeInvocation {
        let (identity, invocation, _, _, _) = try await forkSourceInvocation(source)
        try await validateForkProcess(identity)
        return invocation
    }

    func prepareAgentForkSourceSettings(_ source: AgentForkSource) async throws -> AgentForkPreparation.SourceSettings {
        let (identity, invocation, modelName, modelSource, modelOptions) = try await forkSourceInvocation(source)
        try await validateForkProcess(identity)
        return .init(
            providerID: invocation.providerID,
            modelSelection: invocation.modelSelection,
            modelName: modelName,
            modelSource: modelSource,
            modelOptions: modelOptions
        )
    }

    func inheritedAgentForkLaunch(_ source: AgentForkSource, projectPath: String) async throws -> AgentForkLaunch {
        let identity: AgentSessionIdentity
        let invocation: AgentResumeInvocation
        do {
            (identity, invocation, _, _, _) = try await forkSourceInvocation(source)
        } catch {
            throw AgentForkPreflightError(error)
        }
        guard
            let agent = pluginRegistry?.core(source.pluginID) as? any AgentSessionForking,
            identity.source.workspaceIdentity != nil else {
            throw AgentForkPreflightError(AgentForkError("This Agent cannot inherit its source configuration."))
        }
        let launch = try await agent.commandForFork(sessionID: source.sessionID, projectPath: projectPath, inheriting: invocation)
        try await validateForkProcess(identity)
        return launch
    }

    private func forkSourceInvocation(_ source: AgentForkSource) async throws -> (
        identity: AgentSessionIdentity,
        invocation: AgentResumeInvocation,
        modelName: String?,
        modelSource: AgentForkPreparation.SourceSettings.ModelSource?,
        modelOptions: [AgentModelOption]?
    ) {
        let identity = try await captureAgentForkIdentity(source)
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        var invocation = try await processes.invocation(identity.processID, identity.runtimeID)
        invocation.workingDirectory = identity.source.workingDirectory
        var modelName: String?
        var modelSource: AgentForkPreparation.SourceSettings.ModelSource?
        var modelOptions: [AgentModelOption]?
        if let workspace = identity.source.workspaceIdentity, pluginRegistry?.core(source.pluginID) is any AgentModelProviding {
            // A CLI can lack live model reporting. Its recorded startup options
            // remain available for the inherited launch.
            let models = try? await handleAgentModels(.init(workspacePane: workspace), paneID: source.paneID, expectedConversationID: source.sessionID)
            try Task.checkCancellation()
            if let models {
                guard models.runtimeID == identity.runtimeID else {
                    throw AgentForkError("The source Agent changed while reading its model.")
                }
                if !models.models.isEmpty {
                    modelOptions = models.models
                }
                if let selection = models.selection {
                    invocation.modelSelection = selection
                    modelSource = .live
                    modelName = models.models.first { $0.id == selection.model }?.name
                }
            }
        }
        if invocation.modelSelection == nil {
            let startupSelection: AgentModelSelection? = switch source.pluginID {
            case CodexPluginCore.pluginID:
                CodexPluginCore.extractStartupModelSelection(from: invocation.arguments)
            case ClaudeCodePluginCore.pluginID:
                ClaudeCodePluginCore.extractStartupModelSelection(from: invocation.arguments)
            case AntigravityPluginCore.pluginID:
                AntigravityPluginCore.extractStartupModelSelection(from: invocation.arguments)
            default:
                nil
            }
            if let startupSelection {
                invocation.modelSelection = startupSelection
                modelSource = .startup
                modelName = modelOptions?.first { $0.id == startupSelection.model }?.name
            }
        }
        return (identity, invocation, modelName, modelSource, modelOptions)
    }

    private func validateForkProcess(_ identity: AgentSessionIdentity) async throws {
        let source = identity.source
        let current = try await captureAgentForkIdentity(source, runtimeID: identity.runtimeID)
        guard current.processID == identity.processID else {
            throw AgentForkError("The source Agent changed while preparing Fork.")
        }
    }
}
