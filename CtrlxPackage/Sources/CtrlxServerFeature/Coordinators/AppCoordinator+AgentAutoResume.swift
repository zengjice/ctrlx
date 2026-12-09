import CtrlxNetworking
import Foundation

extension AppCoordinator {
    func ownsAutomaticResumeMessage(_ message: AgentMessage, paths: CtrlxPaths) async throws -> Bool {
        guard
            let saved = try await agentMessages?.store.message(message.id), !saved.isPending,
            saved.nativeEvent == message.nativeEvent, saved.instance.matchesBinding(message.instance) else { return false }
        let orbie = try await OrbieStore(paths: paths, hostID: message.instance.hostID).load()
        let orbiters = try await OrbiterStore(paths: paths, hostID: message.instance.hostID).load()
        return AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: orbie, orbiters: orbiters)
    }

    func automaticallyResumeAgent(_ message: AgentMessage, paths: CtrlxPaths, gate: AgentWorkflowInputGate) async throws {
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
    }
}
