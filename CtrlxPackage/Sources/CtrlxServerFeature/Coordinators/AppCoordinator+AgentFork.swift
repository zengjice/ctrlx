import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies

extension AppCoordinator {
    func agentForkSourceInvocation(_ source: AgentForkSource) async throws -> AgentResumeInvocation {
        let identity = try await captureAgentForkIdentity(source)
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        let invocation = try await processes.invocation(identity.processID, identity.runtimeID)
        let current = try await captureAgentForkIdentity(source, runtimeID: identity.runtimeID)
        guard current.processID == identity.processID else {
            throw AgentForkError("The source Agent changed while locating its conversation.")
        }
        return invocation
    }

    func prepareAgentForkSourceSettings(_ source: AgentForkSource) async throws -> AgentForkPreparation.SourceSettings {
        let (identity, invocation, modelName) = try await forkSourceInvocation(source)
        try await validateForkProcess(identity)
        return .init(providerID: invocation.providerID, modelSelection: invocation.modelSelection, modelName: modelName)
    }

    func inheritedAgentForkLaunch(_ source: AgentForkSource, projectPath: String) async throws -> AgentForkLaunch {
        let identity: AgentSessionIdentity
        let invocation: AgentResumeInvocation
        do {
            (identity, invocation, _) = try await forkSourceInvocation(source)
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

    private func forkSourceInvocation(_ source: AgentForkSource) async throws -> (identity: AgentSessionIdentity, invocation: AgentResumeInvocation, modelName: String?) {
        let identity = try await captureAgentForkIdentity(source)
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        var invocation = try await processes.invocation(identity.processID, identity.runtimeID)
        var modelName: String?
        if let workspace = identity.source.workspaceIdentity, pluginRegistry?.core(source.pluginID) is any AgentModelProviding {
            // A CLI can lack live model reporting. Its recorded startup options
            // remain available for the inherited launch.
            let models = try? await handleAgentModels(.init(workspacePane: workspace), paneID: source.paneID, expectedConversationID: source.sessionID)
            try Task.checkCancellation()
            if let models {
                guard models.runtimeID == identity.runtimeID else {
                    throw AgentForkError("The source Agent changed while reading its model.")
                }
                invocation.modelSelection = models.selection
                modelName = models.models.first { $0.id == models.selection?.model }?.name
            }
        }
        return (identity, invocation, modelName)
    }

    private func validateForkProcess(_ identity: AgentSessionIdentity) async throws {
        let source = identity.source
        let current = try await captureAgentForkIdentity(source, runtimeID: identity.runtimeID)
        guard current.processID == identity.processID else {
            throw AgentForkError("The source Agent changed while preparing Fork.")
        }
    }
}
