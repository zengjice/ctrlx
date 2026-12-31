import CtrlxServerCore
import CtrlxNetworking
import Foundation

extension AgentWorkflowRun {
    /// Includes round-1 pre-loop baseline steps (when looping beyond round 1) plus
    /// the latest attempt per step in the current round, preserving chronological order.
    package var reportedInvocations: [AgentWorkflowInvocation] {
        var latestBySlot: [String: AgentWorkflowInvocation] = [:]
        var slotOrder: [String] = []
        let repeated = round > 1 && definition.loop != nil ? definition.activeNodeIDs(round: 2) : []
        let afterLoop = definition.afterLoopNodeIDs
        for call in invocations {
            let includeRound1Baseline = round > 1 && call.round == 1 && !repeated.contains(call.nodeID) && !afterLoop.contains(call.nodeID)
            guard call.round == round || includeRound1Baseline else { continue }
            let slot = "\(call.round):\(call.nodeID.uuidString)"
            if latestBySlot[slot] == nil {
                slotOrder.append(slot)
            }
            latestBySlot[slot] = call
        }
        return slotOrder.compactMap { latestBySlot[$0] }
    }
}

/// A bounded projection of the run ledger. Results remain authoritative in the Workflow.
package struct OrbieWorkflowReport: Codable, Equatable, Sendable {
    package let revision: Int?
    package let confirmed: Bool
    package let text: String
    package let finished: Bool
    package let attention: Bool

    package init(run: AgentWorkflowRun) {
        self.revision = run.revision
        self.confirmed = true
        let nodesByID = Dictionary(uniqueKeysWithValues: run.definition.nodes.map { ($0.id, $0) })
        let currentCalls = run.reportedInvocations.filter { $0.round == run.round }
        let reported = run.reportedInvocations.compactMap { call -> (id: UUID, name: String, round: Int, text: String, isAgent: Bool, completedAt: Date)? in
            guard call.status == .succeeded, call.approval == nil, let result = call.result else { return nil }
            let node = nodesByID[call.nodeID]
            return (call.id, node?.name ?? "Step", call.round, result.text, node?.kind == .agent, result.completedAt)
        }
        let awaiting = run.awaitingStepCompletionCalls
        let terminal = run.status.isTerminal
        self.finished = terminal
        self.attention = run.status == .paused || run.status == .ended || (terminal && reported.isEmpty)
            || !awaiting.isEmpty
            || currentCalls.contains { $0.approval.map { $0.approved == nil } == true || (!terminal && $0.status != .succeeded && $0.hasAskedQuestion == true) || $0.status == .failed || $0.status == .uncertain }
        let status = run.status == .completed ? "Completed · verify the outcome" : (!awaiting.isEmpty ? "Waiting for reply" : run.status.rawValue.capitalized)
        var lines = ["Workflow \(OrbieAgentCatalog.bounded(run.definition.name, bytes: 160)) · \(status)"]
        if let issue = run.issue {
            lines.append(OrbieAgentCatalog.bounded(issue, bytes: 1_024))
        }
        for call in awaiting.prefix(6) {
            let stepName = nodesByID[call.nodeID]?.name ?? "Step"
            lines.append("[\(stepName)] stopped and is waiting for user reply or step completion.")
        }
        for call in currentCalls.prefix(12) where call.approval.map({ $0.approved == nil }) == true || (!terminal && call.status != .succeeded && call.hasAskedQuestion == true) || call.issue != nil {
            lines.append(OrbieAgentCatalog.bounded(call.issue ?? "Open the Workflow to answer the question or review approval.", bytes: 512))
        }
        if terminal {
            let finalIndex: Int? = if reported.isEmpty {
                nil
            } else if let finishID = run.finishRequest?.invocationID, let match = reported.firstIndex(where: { $0.id == finishID }) {
                match
            } else {
                {
                    let currentRoundIndices = reported.indices.filter { reported[$0].round == run.round }
                    let candidates = currentRoundIndices.isEmpty ? Array(reported.indices) : currentRoundIndices
                    let agentIndices = candidates.filter { reported[$0].isAgent }
                    let pool = agentIndices.isEmpty ? candidates : agentIndices
                    return pool.max { lhs, rhs in
                        let a = reported[lhs].completedAt
                        let b = reported[rhs].completedAt
                        return a == b ? lhs < rhs : a < b
                    }
                }()
            }
            if let finalIndex {
                func format(_ item: (id: UUID, name: String, round: Int, text: String, isAgent: Bool, completedAt: Date)) -> String {
                    let label = run.round > 1 ? "[\(item.name) · round \(item.round)]" : "[\(item.name)]"
                    return "\(label)\n\(item.text)"
                }
                var remainingItems = reported
                let finalItem = remainingItems.remove(at: finalIndex)
                let finalSection = format(finalItem)
                let earlierSections = remainingItems.prefix(11).map(format)
                let overflowNotice = reported.count > 12 ? ["Additional results are available in the Workflow run."] : []
                let allSections = earlierSections + [finalSection] + overflowNotice
                let combined = (lines + allSections).joined(separator: "\n")
                if combined.utf8.count <= 6_000 {
                    lines += allSections
                } else {
                    let maximumBytes = 6_000
                    let headerBytes = lines.joined(separator: "\n").utf8.count
                    let noticeBytes = overflowNotice.isEmpty ? 0 : 1 + overflowNotice[0].utf8.count
                    // Reserve budget for the true final deliverable first; preserve head and tail if long.
                    let available = max(0, maximumBytes - headerBytes - noticeBytes - 1)
                    let earlierTotalBytes = earlierSections.reduce(0) { $0 + $1.utf8.count + 1 }
                    let earlierReserve = earlierSections.isEmpty ? 0 : min(1_200, earlierTotalBytes)
                    let finalBudget = min(available, max(2_400, available - earlierReserve))
                    let finalExcerpt = OrbieAgentCatalog.excerpt(finalSection, maximumBytes: finalBudget)
                    var remaining = max(0, available - finalExcerpt.utf8.count)
                    for (offset, section) in earlierSections.enumerated() where remaining > 64 {
                        let left = earlierSections.count - offset
                        let share = max(160, (remaining - left) / left)
                        let stepBudget = min(share, remaining - 1)
                        guard stepBudget >= 64 else { break }
                        let excerpted = OrbieAgentCatalog.excerpt(section, maximumBytes: stepBudget)
                        lines.append(excerpted)
                        remaining -= excerpted.utf8.count + 1
                    }
                    lines.append(finalExcerpt)
                    lines += overflowNotice
                }
            } else {
                lines.append("No verified result. Open the Workflow to inspect its execution.")
            }
        }
        self.text = OrbieAgentCatalog.replyExcerpt(lines.joined(separator: "\n"))
    }

    package init(unconfirmed: String) {
        self.revision = nil
        self.confirmed = false
        self.text = unconfirmed
        self.finished = true
        self.attention = true
    }
}

extension AgentMessageStore {
    package func reconcileWorkflowResults(_ archive: AgentWorkflowArchive, recovering: Bool = false) throws {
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
    package func reserveWorkflow(parentID: UUID, caller: AgentWorkflowInstance, request: OrbieDelegation, existingRun: Bool = false) throws -> OrbieDelegation {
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
