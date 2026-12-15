import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Logging

extension AppCoordinator {
    func ownsAutomaticResumeMessage(_ message: AgentMessage, paths: CtrlxPaths, afterResume: Bool = false) async throws -> Bool {
        guard
            let saved = try await agentMessages?.store.message(message.id), !saved.isPending,
            saved.nativeEvent == message.nativeEvent, saved.instance.matchesBinding(message.instance) else { return false }
        let orbie = try await OrbieStore(paths: paths, hostID: message.instance.hostID).load()
        let orbiters = try await OrbiterStore(paths: paths, hostID: message.instance.hostID).load()
        return AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: orbie, orbiters: orbiters, afterResume: afterResume)
    }

    func automaticallyResumeAgent(_ message: AgentMessage, retryID: UUID, paths: CtrlxPaths, gate: AgentWorkflowInputGate, resumed: @escaping @Sendable () async throws -> Void) async throws {
        let instance = message.instance
        let claim = gate.claim(paneID: instance.paneID)
        let validate: @MainActor @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            try await AgentMessageAutoResume.validateBeforeRestart(instance, validate: {
                try gate.validate(claim)
                guard try await ownsAutomaticResumeMessage(message, paths: paths) else {
                    throw AgentRestartError("The Orbie or Orbiter message changed. Its Agent was kept running.")
                }
                if let issue = try await agentMessages?.availability(instance.agentID) {
                    throw AgentRestartError(issue)
                }
                try gate.validate(claim)
            }, inspect: {
                guard let current = try await agentRuntimeCatalog?.snapshot(refresh: true).first(where: { $0.matchesBinding(instance) }) else {
                    throw AgentRestartError("The Agent process or conversation changed. Nothing was restarted.")
                }
                if await windowManager.reconcileAbortedOrFailedTurns(forPane: instance.paneID) {
                    await windowManager.onAgentProcessReconciliationChanged?()
                }
                return try await inspectWorkflowInput(current)
            })
        }
        try await validate()
        guard let state = windowManager.paneStates[instance.paneID], let source = AgentForkSource(pane: state) else {
            throw AgentRestartError("The Agent's original terminal is unavailable.")
        }
        let request = RestartAgentSession(requestID: message.id, source: source, runtimeID: instance.processRuntimeID)
        let service = makeAgentRestartService(inputClaim: claim, validate: validate)
        try await service.restart(request, expectedWorkspacePane: instance.workspacePane)
        let validateResumed: @MainActor @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            try gate.validate(claim)
            guard try await ownsAutomaticResumeMessage(message, paths: paths, afterResume: true) else {
                throw AgentRestartError("The Orbie or Orbiter message changed. Nothing was retried.")
            }
            if let issue = try await agentMessages?.availability(instance.agentID) {
                throw AgentRestartError(issue)
            }
        }
        var prompts: Set<AgentStartupPrompt> = [.skipUpdate]
        if instance.workingDirectory == paths.orbieDirectory.path, orbie?.record?.messageIDs.last == message.id {
            prompts.insert(.trustOrbieFolder)
        }
        let recovery = agentMessageAutoResume
        let live = try await AgentMessageAutoResume.waitForReady(instance, validate: validateResumed, startupPrompts: prompts, handleStartup: { [weak self] pending in
            guard let self else { throw CancellationError() }
            return try await handleAutomaticResumePrompt(instance, pending: pending, gate: gate, claim: claim, validate: validateResumed, authorizeFolder: { binding in
                let store = OrbieStore(paths: paths, hostID: instance.hostID)
                return try await recovery?.claimFolderTrust(for: message, process: binding, orbie: store) == true
            })
        }, snapshot: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await agentRuntimeCatalog?.snapshot(refresh: true) ?? []
        }, inspect: { [weak self] candidate in
            guard let self else { throw CancellationError() }
            return try await inspectWorkflowInput(candidate)
        })
        try await resumed()
        try gate.validate(claim)
        if let orbie, orbie.record?.messageIDs.last == message.id {
            try await orbie.send(text: message.text, id: retryID, expected: live, automaticRetryOf: message.id, inputClaim: claim)
        } else if let orbiters, let role = orbiters.agents.first(where: { $0.messageIDs.last == message.id }) {
            try await orbiters.send(role.id, text: message.text, messageID: retryID, expected: live, automaticRetryOf: message.id, inputClaim: claim)
        } else {
            throw AgentRestartError("The role or its latest message changed. Nothing was retried.")
        }
    }

    /// An old automatic restart may still be waiting in tmux. Only finish its
    /// folder prompt. Never restart the process or replay the failed message.
    func handleOrbieStartupFolderTrust() async {
        guard
            let recovery = agentMessageAutoResume, let startup = await recovery.takeStartupFolderTrust(),
            let paths = ctrlxPaths, let gate = tmuxService.workflowInputGate, let messages = agentMessages,
            let role = orbie, agentWorkflowStartupError == nil, agentWorkflowStore != nil else { return }
        let message = startup.message
        let claim = gate.claim(paneID: message.instance.paneID)
        let store = OrbieStore(paths: paths, hostID: message.instance.hostID)
        let validate: @MainActor @Sendable () async throws -> Void = { [weak self] in
            guard
                let self, agentMessageAutoResume === recovery, agentMessages === messages, orbie === role,
                tmuxService.workflowInputGate === gate, agentWorkflowStore != nil,
                !role.isBusy, !role.isRestoring, role.record?.messageIDs.last == message.id else { throw CancellationError() }
            try await startup.validate(gate: gate, claim: claim, messages: messages)
        }
        do {
            try await validate()
            let action = try await handleAutomaticResumePrompt(
                message.instance, pending: [.trustOrbieFolder], gate: gate, claim: claim, validate: validate,
                authorizeFolder: { process in
                    try await recovery.claimFolderTrust(for: message, process: process, orbie: store, startup: startup)
                }
            )
            if action == .trustOrbieFolder {
                await role.refresh()
            }
        } catch {
            Logger(label: "com.jicezeng.ctrlx.agent-auto-resume").debug("Left Orbie's startup prompt for manual review: \(error)")
        }
    }

    func handleAutomaticResumePrompt(
        _ original: AgentWorkflowInstance, pending: Set<AgentStartupPrompt>, gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        validate: @escaping @MainActor @Sendable () async throws -> Void, authorizeFolder: AgentStartupPrompt.AuthorizeFolder? = nil
    ) async throws -> AgentStartupPrompt? {
        guard let registry = pluginRegistry, let provider = registry.core(original.pluginID) as? any AgentWorkflowProviding else {
            throw AgentRestartError("The Agent plugin is unavailable.")
        }
        return try await AgentStartupPrompt.handleIfPresent(original: original, provider: provider, pending: pending, authorizeFolder: authorizeFolder, gate: gate, claim: claim, validate: validate, capture: { [weak self] in
            guard let self else { throw CancellationError() }
            guard let detected = await tmuxService.detectAgentPanesIfAvailable(processNamesByPlugin: registry.processNamesByPlugin, refreshSnapshot: true, onlyPaneID: original.paneID) else {
                throw AgentWorkflowInspectionUnavailable()
            }
            guard let current = detected[original.paneID], current.pluginID == original.pluginID else { return nil }
            let captured: (binding: AgentProcessBinding, info: PaneInfo)
            do { captured = try await captureAgentBinding(paneID: original.paneID, detected: current) }
            catch is AgentForkError { throw AgentWorkflowInspectionUnavailable() }
            let terminal = try await tmuxService.captureAgentTerminal(paneID: original.paneID, identity: captured.binding.workspacePane)
            return .init(binding: captured.binding, directory: captured.info.currentPath, terminal: terminal)
        }, send: { [weak self] action, snapshot, claim in
            guard let self else { throw CancellationError() }
            let commands = try action.commands(paneID: snapshot.binding.paneID, capture: snapshot.terminal)
            _ = try await tmuxService.runWorkspaceCommand(commands, target: snapshot.binding.paneID, identity: snapshot.binding.workspacePane) { launch in
                @Dependency(AgentSessionIdentityClient.self) var identities
                try Task.checkCancellation()
                try gate.perform(claim) {
                    guard identities.runtimeID(snapshot.binding.processID) == snapshot.binding.runtimeID else {
                        throw AgentRestartError("The Agent process changed before handling its startup prompt.")
                    }
                    try launch()
                }
            }
        })
    }
}
