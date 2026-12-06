import CtrlxNetworking
import Foundation

/// Only verified terminal failures are eligible. Missing receipts never authorize a resend.
enum AgentWorkflowRetryPolicy {
    static let delays: [TimeInterval] = [10, 30, 60]

    struct Candidate: Equatable, Sendable {
        let invocationIDs: Set<UUID>
        let controlRevision: Int?
        let attempt: Int

        var delay: TimeInterval {
            delays[attempt - 1]
        }
    }

    static func candidate(in run: AgentWorkflowRun) -> Candidate? {
        guard run.status == .paused, run.automaticRetrySuppressed != true, let issue = run.issue else { return nil }
        var latest: [UUID: AgentWorkflowInvocation] = [:]
        for call in run.invocations where call.round == run.round && run.activeNodeIDs.contains(call.nodeID) {
            latest[call.nodeID] = call
        }
        guard !latest.values.contains(where: { [.writing, .awaitingAcceptance, .uncertain].contains($0.status) }) else { return nil }
        let failures = latest.values.filter { $0.status == .failed }
        guard
            !failures.isEmpty, failures.contains(where: { $0.issue == issue }),
            failures.allSatisfy({ $0.nativeTurnID != nil && $0.issue.map(isTransient) == true }) else { return nil }
        let attempt = failures.map { failure in
            run.invocations.filter { $0.round == run.round && $0.nodeID == failure.nodeID && $0.status == .failed }.count
        }.max() ?? 0
        guard delays.indices.contains(attempt - 1) else { return nil }
        return Candidate(invocationIDs: Set(failures.map(\.id)), controlRevision: run.controlRevision, attempt: attempt)
    }

    static func isTransient(_ reason: String) -> Bool {
        let text = reason.lowercased()
        let permanent = [
            "unauthorized", "forbidden", "authentication", "invalid api key", "incorrect api key", "token expired",
            "quota", "usage limit", "usage_limit",
            "billing", "credit balance", "payment required", "permission denied", "not configured", "model not found",
            "context length", "token limit", "aborted by user", "user cancelled", "user canceled",
        ]
        guard !permanent.contains(where: text.contains) else { return false }
        guard text.range(of: #"\b(?:http(?:\s+status)?|status(?:\s+code)?|error(?:\s+code)?)\s*[:=]?\s*(?!408\b|429\b)4\d{2}\b"#, options: .regularExpression) == nil else { return false }
        let transient = [
            "connection failed", "error sending request", "connection reset", "connection refused", "connection closed",
            "network is unreachable", "network error", "timed out", "timeout", "temporarily unavailable",
            "there was a network issue connecting to the server",
            "service unavailable", "server overloaded", "rate limit", "rate_limit", "too many requests",
        ]
        return transient.contains(where: text.contains)
            || text.range(of: #"\b(?:http(?:\s+status)?|status(?:\s+code)?|error(?:\s+code)?)\s*[:=]?\s*(?:408|429|500|502|503|504)\b"#, options: .regularExpression) != nil
    }
}
