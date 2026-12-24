import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AppCoordinator {
    func automaticallyResumeWorkflowAgent(
        _ invocation: AgentWorkflowInvocation, instance: AgentWorkflowInstance,
        gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        authorizeTrust: @escaping AgentWorkflowAutoResume.AuthorizeTrust,
        validate: @escaping @Sendable () async throws -> Void
    ) async throws -> AgentWorkflowInstance {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        let validateIdle: @MainActor @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            while true {
                try await validate()
                try gate.validate(claim)
                try await checkAgentMessageOccupancy(instance.agentID)
                do {
                    guard let current = try await agentRuntimeCatalog?.snapshot(refresh: true).first(where: { $0.matchesBinding(instance) }) else {
                        throw AgentRestartError("The workflow Agent process or conversation changed. Nothing was restarted.")
                    }
                    let live = try await inspectWorkflowInput(current)
                    guard live.matchesBinding(instance), live.capabilityIssue == nil else {
                        throw AgentRestartError(live.capabilityIssue ?? "The workflow Agent conversation changed.")
                    }
                    if live.readiness == .ready {
                        try await validate()
                        try gate.validate(claim)
                        return
                    }
                    guard [.busy, .unavailable].contains(live.readiness), ContinuousClock.now < deadline else {
                        throw AgentRestartError("The workflow Agent is not idle or has unsent input. Its current work and draft were kept.")
                    }
                } catch is AgentWorkflowInspectionUnavailable where ContinuousClock.now < deadline {
                    // A verified login failure can precede the terminal's idle prompt.
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        try await validateIdle()
        guard let state = windowManager.paneStates[instance.paneID], let source = AgentForkSource(pane: state) else {
            throw AgentRestartError("The workflow Agent's original terminal is unavailable.")
        }
        let request = RestartAgentSession(requestID: invocation.id, source: source, runtimeID: instance.processRuntimeID)
        @Dependency(RoomDirectoryClient.self) var directories
        let pinnedFolder = await directories.folderTrustIdentity(instance.workingDirectory)
        let authorizeFolder = await AgentWorkflowAutoResume.folderAuthorization(for: invocation, original: instance, source: source)
        let checkFolder: AgentPromptAction.CheckWrite = {
            guard let pinnedFolder, RoomDirectoryResolver.verifyFolderTrustIdentity(instance.workingDirectory) == pinnedFolder else {
                throw AgentPromptTrustRevokedError()
            }
        }
        try await makeAgentRestartService(inputClaim: claim, validate: validateIdle).restart(request, expectedWorkspacePane: instance.workspacePane)
        let readyDeadline = ContinuousClock.now.advanced(by: .seconds(60))
        let validateResumed: @MainActor @Sendable () async throws -> Void = { [weak self] in
            guard let self, tmuxService.workflowInputGate === gate else { throw CancellationError() }
            guard ContinuousClock.now < readyDeadline else {
                throw AgentRestartError(AgentMessageAutoResume.startupTimeout)
            }
            try await validate()
            try gate.validate(claim)
            try await checkAgentMessageOccupancy(instance.agentID)
        }
        let prompts: Set<AgentPromptAction> = (authorizeFolder == nil || pinnedFolder == nil) ? [.skipUpdate, .skipFeedback] : [.skipUpdate, .skipFeedback, .trustFolder]
        let promptGuard = AgentResumePromptGuard()
        return try await AgentMessageAutoResume.waitForReady(
            instance,
            deadline: readyDeadline,
            validate: validateResumed,
            startupPrompts: prompts,
            handleStartup: { [weak self] pending in
                guard let self else { throw CancellationError() }
                return try await handleAutomaticResumePrompt(
                    instance, pending: pending, gate: gate, claim: claim, deadline: readyDeadline,
                    validate: validateResumed,
                    authorizeFolder: authorizeFolder,
                    verifyFolder: authorizeFolder,
                    checkFolder: checkFolder,
                    authorizeTrust: authorizeTrust,
                    promptGuard: promptGuard
                )
            },
            snapshot: { [weak self] in
                guard let self else { throw CancellationError() }
                return try await agentRuntimeCatalog?.snapshot(refresh: true) ?? []
            },
            inspect: { [weak self] candidate in
                guard let self else { throw CancellationError() }
                return try await inspectWorkflowInput(candidate)
            }
        )
    }
}
