import Foundation

/// A small run presentation carried in pane snapshots; it does not grant task authority.
public struct AgentWorkflowPaneStatus: Codable, Equatable, Sendable {
    public let hostID: UUID
    public let runID: UUID
    public let name: String
    public let status: AgentWorkflowRunStatus
    public let round: Int
    public let nodeName: String?
    /// Executing Agent display names for currently active invocations in this round.
    /// `nil` indicates a legacy Host payload (fall back to `name`); `[]` indicates an
    /// updated Host with no currently executing Agent.
    public let activeAgentNames: [String]?
    public let issue: String?
    public let verifying: Bool
    public let needsAttention: Bool
    public let canContinueInterruptedStep: Bool?
    public let awaitingStepCompletion: Bool?
    public let stalled: Bool?
    public let waitingForBackgroundWork: Bool?
    public let requiresApproval: Bool?
    public let canCheckStalledProgress: Bool?
    public let isRestartRecovering: Bool?

    public init(
        run: AgentWorkflowRun,
        hostID: UUID,
        needsAttention: Bool = false,
        paneID: UUID? = nil,
        backgroundWaitingInvocationIDs: Set<UUID> = []
    ) {
        self.hostID = hostID
        self.runID = run.id
        self.name = run.definition.name
        self.status = run.status
        self.round = run.round
        self.issue = run.issue
        let awaiting = run.awaitingStepCompletionCalls.contains { call in
            paneID == nil || run.instance(for: call)?.workspacePane.paneID == paneID
        }
        let matchingStalled = run.stalledCalls.filter { call in
            paneID == nil || run.instance(for: call)?.workspacePane.paneID == paneID
        }
        let isStalled = !awaiting && !matchingStalled.isEmpty
        self.awaitingStepCompletion = awaiting ? true : nil
        self.stalled = isStalled ? true : nil
        let isWaitingForBackground = [.running, .finishing].contains(run.status) && run.invocations.contains { call in
            call.round == run.round
                && call.status == .running
                && call.stepTurn?.stopped != true
                && backgroundWaitingInvocationIDs.contains(call.id)
                && (paneID == nil || run.instance(for: call)?.workspacePane.paneID == paneID)
        }
        self.waitingForBackgroundWork = (!awaiting && !isStalled && isWaitingForBackground) ? true : nil
        self.requiresApproval = isStalled && matchingStalled.allSatisfy { run.definition.requiresApproval($0.nodeID) } ? true : nil
        self.canCheckStalledProgress = isStalled
            ? matchingStalled.contains(where: { run.canCheckProgress(for: $0) })
            : nil
        let isRecovering = run.status == .paused && run.restartRecoveryPending == true
        self.isRestartRecovering = isRecovering ? true : nil
        self.needsAttention = isRecovering ? false : (needsAttention || awaiting || isStalled)
        let current = run.invocations.filter { $0.round == run.round }
        self.canContinueInterruptedStep = run.status == .paused && !isRecovering && current.contains { call in
            !run.definition.requiresApproval(call.nodeID)
                && call.status == .running && call.interruptedTurnID != nil && call.interruptionResumeRequested != true
                && (paneID == nil || run.instance(for: call)?.workspacePane.paneID == paneID)
        } ? true : nil
        let active = current.filter { [.writing, .running, .awaitingAcceptance, .uncertain].contains($0.status) }
        let calls = active.isEmpty ? Array(current.suffix(1)) : active
        let names = calls.compactMap { call in run.definition.nodes.first { $0.id == call.nodeID }?.name }
        self.nodeName = names.isEmpty ? nil : names.joined(separator: ", ")
        var seenAgents: Set<String> = []
        var executingAgents: [String] = []
        for call in active {
            guard
                let raw = Self.liveDisplayInstance(for: call, in: run)?.displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                !raw.isEmpty,
                seenAgents.insert(raw).inserted else { continue }
            executingAgents.append(raw)
        }
        self.activeAgentNames = executingAgents
        self.verifying = active.contains { [.awaitingAcceptance, .uncertain].contains($0.status) }
    }

    public var title: String {
        switch status {
        case .running,
             .finishing:
            if awaitingStepCompletion == true {
                "Waiting for reply"
            } else if stalled == true {
                "May be stuck"
            } else if needsAttention {
                "Needs attention"
            } else if waitingForBackgroundWork == true {
                "Waiting on background"
            } else if verifying {
                "Verifying"
            } else {
                status == .finishing ? "Finishing" : "Running"
            }
        case .paused:
            if isRestartRecovering == true {
                "Recovering"
            } else {
                needsAttention ? "Needs attention" : "Paused"
            }
        case .completed: "Completed"
        case .ended: "Ended"
        }
    }

    public var detail: String {
        ([name, "Round \(round)"] + (nodeName.map { [$0] } ?? [])).joined(separator: " · ")
    }

    private static func liveDisplayInstance(
        for invocation: AgentWorkflowInvocation,
        in run: AgentWorkflowRun
    ) -> AgentWorkflowInstance? {
        if let bound = invocation.instance {
            if
                let live = run.instances.first(where: { candidate in
                    bound.conversationID.isEmpty ? candidate.matchesProcess(bound) : candidate.matchesBinding(bound)
                }) {
                return live
            }
            return bound
        }
        return run.instances.first { $0.id == invocation.delivery.toAgentID }
    }

    public static func presentations(
        runs: [AgentWorkflowRun],
        hostID: UUID,
        attentionRunIDs: Set<UUID>,
        backgroundWaitingInvocationIDs: Set<UUID> = []
    ) -> [WorkspacePaneIdentity: Self] {
        var statuses: [WorkspacePaneIdentity: Self] = [:]
        for run in runs.sorted(by: { $0.createdAt > $1.createdAt }) {
            for instance in run.instances where instance.hostID == hostID {
                guard !statuses.keys.contains(where: { $0.isSamePane(as: instance.workspacePane) }) else { continue }
                statuses[instance.workspacePane] = .init(
                    run: run,
                    hostID: hostID,
                    needsAttention: attentionRunIDs.contains(run.id),
                    paneID: instance.workspacePane.paneID,
                    backgroundWaitingInvocationIDs: backgroundWaitingInvocationIDs
                )
            }
        }
        return statuses
    }
}
