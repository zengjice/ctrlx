import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AppCoordinator {
    package func automaticallyResumeWorkflowAgent(
        _ invocation: AgentWorkflowInvocation, instance: AgentWorkflowInstance,
        gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        authorizeTrust: @escaping AgentWorkflowAutoResume.AuthorizeTrust,
        authorizeFeedback: AgentPromptAction.AuthorizeWrite? = nil,
        validate: @escaping @Sendable () async throws -> Void
    ) async throws -> AgentWorkflowInstance {
        // Run any feedback-survey skip strictly BEFORE entering `gate.restart` so
        // `validateIdle` stays read-only and never re-enters `gate.workflow` on the same pane.
        _ = try await skipFeedbackBeforeAutoResumeIfPresent(
            instance: instance,
            gate: gate,
            claim: claim,
            deadline: ContinuousClock.now.advanced(by: .seconds(5)),
            authorize: authorizeFeedback,
            validateOwnership: { [weak self] in
                guard let self else { throw CancellationError() }
                try await validate()
                try gate.validate(claim)
                try await checkAgentMessageOccupancy(instance.agentID)
            }
        )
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
                } catch is AgentWorkflowCatalogChanged where ContinuousClock.now < deadline {
                    // Another pane's transient catalog change retries within the deadline.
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
        let prompts: Set<AgentPromptAction> = (authorizeFolder == nil || pinnedFolder == nil)
            ? [.skipUpdate, .skipFeedback, .skipHookReview]
            : [.skipUpdate, .skipFeedback, .skipHookReview, .trustFolder]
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
            inspectStartup: { [weak self] candidate in
                guard let self else { throw CancellationError() }
                let detailed = try await inspectWorkflowInputDetailed(candidate)
                return .init(instance: detailed.instance, isStartupSplashSkeleton: detailed.isStartupSplashSkeleton)
            }
        )
    }
}
