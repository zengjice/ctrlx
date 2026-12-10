import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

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
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        let validate: @MainActor @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            while true {
                try Task.checkCancellation()
                try gate.validate(claim)
                guard try await ownsAutomaticResumeMessage(message, paths: paths) else {
                    throw AgentRestartError("The Orbie or Orbiter message changed. Its Agent was kept running.")
                }
                if let issue = try await agentMessages?.availability(instance.agentID) {
                    throw AgentRestartError(issue)
                }
                do {
                    guard let current = try await agentRuntimeCatalog?.snapshot(refresh: true).first(where: { $0.matchesBinding(instance) }) else {
                        throw AgentRestartError("The Agent process or conversation changed. Nothing was restarted.")
                    }
                    let live = try await inspectWorkflowInput(current)
                    guard live.matchesBinding(instance), live.capabilityIssue == nil else {
                        throw AgentRestartError(live.capabilityIssue ?? "The Agent conversation changed.")
                    }
                    if live.readiness == .ready {
                        guard try await ownsAutomaticResumeMessage(message, paths: paths) else {
                            throw AgentRestartError("The Orbie or Orbiter message changed. Its Agent was kept running.")
                        }
                        if let issue = try await agentMessages?.availability(instance.agentID) {
                            throw AgentRestartError(issue)
                        }
                        try gate.validate(claim)
                        return
                    }
                    guard [.busy, .unavailable].contains(live.readiness), ContinuousClock.now < deadline else {
                        throw AgentRestartError("The Agent is not idle or has unsent input. Its current work and draft were kept.")
                    }
                } catch is AgentWorkflowInspectionUnavailable where ContinuousClock.now < deadline {
                    // A native failure hook can precede the terminal's idle prompt.
                }
                try await Task.sleep(for: .milliseconds(100))
            }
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
        let live = try await AgentMessageAutoResume.waitForReady(instance, validate: validateResumed, skipStartupUpdate: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await skipAutomaticResumeUpdate(instance, gate: gate, claim: claim, validate: validateResumed)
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

    private func skipAutomaticResumeUpdate(
        _ original: AgentWorkflowInstance, gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        validate: @escaping @MainActor @Sendable () async throws -> Void
    ) async throws -> Bool {
        guard let registry = pluginRegistry, let provider = registry.core(original.pluginID) as? any AgentWorkflowProviding else {
            throw AgentRestartError("The Agent plugin is unavailable.")
        }
        return try await AgentStartupUpdateSkipper.skipIfPresent(original: original, provider: provider, gate: gate, claim: claim, validate: validate, capture: { [weak self] in
            guard let self else { throw CancellationError() }
            guard let detected = await tmuxService.detectAgentPanesIfAvailable(processNamesByPlugin: registry.processNamesByPlugin, refreshSnapshot: true) else {
                throw AgentWorkflowInspectionUnavailable()
            }
            guard let current = detected[original.paneID], current.pluginID == original.pluginID else { return nil }
            let captured: (binding: AgentProcessBinding, info: PaneInfo)
            do { captured = try await captureAgentBinding(paneID: original.paneID, detected: current) }
            catch is AgentForkError { throw AgentWorkflowInspectionUnavailable() }
            let terminal = try await tmuxService.captureAgentTerminal(paneID: original.paneID, identity: captured.binding.workspacePane)
            return .init(binding: captured.binding, directory: captured.info.currentPath, terminal: terminal)
        }, send: { [weak self] snapshot, claim in
            guard let self else { throw CancellationError() }
            let commands = try AgentStartupUpdateSkipper.commands(paneID: snapshot.binding.paneID, capture: snapshot.terminal)
            _ = try await tmuxService.runWorkspaceCommand(commands, target: snapshot.binding.paneID, identity: snapshot.binding.workspacePane) { launch in
                @Dependency(AgentSessionIdentityClient.self) var identities
                try Task.checkCancellation()
                try gate.perform(claim) {
                    guard identities.runtimeID(snapshot.binding.processID) == snapshot.binding.runtimeID else {
                        throw AgentRestartError("The Agent process changed before skipping its update.")
                    }
                    try launch()
                }
            }
        })
    }
}
