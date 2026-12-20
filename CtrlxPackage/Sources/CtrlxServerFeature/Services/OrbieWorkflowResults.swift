import CtrlxNetworking
import Foundation

/// A bounded projection of the run ledger. Results remain authoritative in the Workflow.
struct OrbieWorkflowReport: Codable, Equatable, Sendable {
    let revision: Int?
    let confirmed: Bool
    let text: String
    let finished: Bool
    let attention: Bool

    init(run: AgentWorkflowRun) {
        self.revision = run.revision
        self.confirmed = true
        var seen = Set<UUID>()
        let calls = run.invocations.reversed().filter { $0.round == run.round && seen.insert($0.nodeID).inserted }.reversed()
        let results = calls.filter { $0.status == .succeeded && $0.approval == nil }.compactMap(\.result)
        let terminal = run.status.isTerminal
        self.finished = terminal
        self.attention = run.status == .paused || run.status == .ended || (terminal && results.isEmpty)
            || calls.contains { $0.approval.map { $0.approved == nil } == true || (!terminal && $0.status != .succeeded && $0.hasAskedQuestion == true) || $0.status == .failed || $0.status == .uncertain }
        let status = run.status == .completed ? "Completed · verify the outcome" : run.status.rawValue.capitalized
        var lines = ["Workflow \(OrbieAgentCatalog.bounded(run.definition.name, bytes: 160)) · \(status)"]
        if let issue = run.issue {
            lines.append(OrbieAgentCatalog.bounded(issue, bytes: 1_024))
        }
        for call in calls.prefix(12) where call.approval.map({ $0.approved == nil }) == true || (!terminal && call.status != .succeeded && call.hasAskedQuestion == true) || call.issue != nil {
            lines.append(OrbieAgentCatalog.bounded(call.issue ?? "Open the Workflow to answer the question or review approval.", bytes: 512))
        }
        if terminal {
            for result in results.prefix(12) {
                lines.append(OrbieAgentCatalog.replyExcerpt(result.text))
            }
            if results.count > 12 {
                lines.append("Additional results are available in the Workflow run.")
            }
            if results.isEmpty {
                lines.append("No verified result. Open the Workflow to inspect its execution.")
            }
        }
        self.text = OrbieAgentCatalog.replyExcerpt(lines.joined(separator: "\n"))
    }

    init(unconfirmed: String) {
        self.revision = nil
        self.confirmed = false
        self.text = unconfirmed
        self.finished = true
        self.attention = true
    }
}

extension AgentMessageStore {
    func reconcileWorkflowResults(_ archive: AgentWorkflowArchive, recovering: Bool = false) throws {
        _ = try recoverableReplies()
        for id in trackedParents {
            guard let parent = try message(id), parent.agentID.hostID == archive.hostID else { continue }
            for link in parent.delegations ?? [] where link.workflowDefinitionID != nil {
                let report: OrbieWorkflowReport
                if let run = archive.runs.first(where: { $0.id == link.requestID && $0.definition.id == link.workflowDefinitionID }) {
                    report = .init(run: run)
                } else if link.issue != nil || recovering {
                    report = .init(unconfirmed: link.issue ?? "Workflow start was interrupted before a run was confirmed. Check before starting again.")
                } else {
                    // A start can be in flight. Missing runs remain pending until a start result is recorded.
                    continue
                }
                if let old = link.workflowReport?.revision, let new = report.revision, new < old {
                    continue
                }
                if link.workflowReport != report {
                    try changeLink(parentID: id, messageID: link.messageID) { $0.workflowReport = report }
                }
            }
        }
    }
}

extension AgentMessageStore {
    func reserveWorkflow(parentID: UUID, caller: AgentWorkflowInstance, request: OrbieDelegation, existingRun: Bool = false) throws -> OrbieDelegation {
        if let parent = try message(parentID), let saved = parent.delegations?.first(where: { $0.requestID == request.requestID }) {
            guard
                parent.instance.matchesBinding(caller), parent.instance.workingDirectory == caller.workingDirectory,
                saved.fingerprint == request.fingerprint, saved.workflowDefinitionID == request.workflowDefinitionID else {
                throw AgentWorkflowError("The Workflow request or its originating conversation changed.")
            }
            if !existingRun {
                _ = try checkParent(parentID, caller: caller)
                var preparing = saved
                preparing.issue = nil
                preparing.workflowReport = nil
                preparing.alerted = false
                try changeLink(parentID: parentID, messageID: saved.messageID) { [preparing] in $0 = preparing }
                return preparing
            }
            return saved
        }
        return try reserveDelegation(parentID: parentID, caller: caller, request: request)
    }
}
