import CtrlxServerCore
import CtrlxNetworking
import Foundation

package struct FeishuMessageSnapshot: Sendable {
    package var message: AgentMessage
    package var reports: [OrbieDelegationReport] = []
    package var recoveryPending = false
    package var recoveryFailed = false
    package var summaryPending = false
    package var summaryFailed = false
}

extension AgentMessageStore {
    /// Read the parent, verified retry and summary in one store turn.
    package func feishuSnapshot(_ id: UUID, ids: [UUID], expected: AgentWorkflowInstance) throws -> FeishuMessageSnapshot {
        guard
            ids.contains(id), let original = try message(id),
            original.instance.matchesConversation(expected),
            original.instance.workingDirectory == expected.workingDirectory else { throw FeishuError.invalidState }

        func resolve(_ item: AgentMessage) throws -> (message: AgentMessage, pending: Bool, failed: Bool) {
            if checkingRecovery.contains(item.id) {
                return (item, true, false)
            }
            guard item.recovery != nil else { return (item, false, false) }
            let chain = try verifiedRetryChain(of: item)
            guard chain.hops.allSatisfy({ ids.contains($0.id) }) else {
                return (item, false, true)
            }
            if chain.inProgress {
                return (chain.latest, true, false)
            }
            if chain.failedLink || [.failed, .interrupted].contains(chain.latest.recovery?.phase) {
                return (chain.latest, false, true)
            }
            return (chain.latest, checkingRecovery.contains(chain.latest.id), false)
        }

        let resolved = try resolve(original), parent = resolved.message
        var result = try FeishuMessageSnapshot(
            message: parent,
            reports: delegationReports(parent),
            recoveryPending: resolved.pending,
            recoveryFailed: resolved.failed
        )
        guard !resolved.pending, !resolved.failed else { return result }
        if let summaryID = parent.delegationSummaryID {
            guard
                ids.contains(summaryID), let summary = try message(summaryID),
                summary.summaryOf == parent.id, summary.instance.matchesConversation(parent.instance),
                summary.instance.workingDirectory == parent.instance.workingDirectory else {
                result.summaryPending = parent.delegationNotified != true
                result.summaryFailed = !result.summaryPending
                return result
            }
            let resolvedSummary = try resolve(summary)
            result.summaryPending = resolvedSummary.pending || (!resolvedSummary.failed && resolvedSummary.message.isPending)
            result.summaryFailed = resolvedSummary.failed || (!result.summaryPending && (resolvedSummary.message.status != .succeeded || resolvedSummary.message.authenticationFailed))
            if !result.summaryPending, !result.summaryFailed {
                result.message = resolvedSummary.message
            }
        } else if
            parent.status == .succeeded, !parent.authenticationFailed,
            let links = parent.delegations,
            zip(links, result.reports).contains(where: { $0.summarize && !$1.attention }) {
            // The delegation monitor reserves the summary on a separate wake-up.
            result.summaryPending = parent.delegationNotified != true
            result.summaryFailed = !result.summaryPending
        }
        return result
    }
}
