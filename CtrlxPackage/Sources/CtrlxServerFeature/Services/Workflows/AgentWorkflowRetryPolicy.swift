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

    enum Decision {
        case inactive
        case blocked(String)
        case eligible(Candidate)
    }

    static func candidate(in run: AgentWorkflowRun, configuration: AgentWorkflowRetryConfiguration = .init()) -> Candidate? {
        guard case let .eligible(candidate) = decision(in: run, configuration: configuration) else { return nil }
        return candidate
    }

    static func decision(in run: AgentWorkflowRun, configuration: AgentWorkflowRetryConfiguration) -> Decision {
        guard run.status == .paused, let issue = run.issue else { return .inactive }
        var latest: [UUID: AgentWorkflowInvocation] = [:]
        for call in run.invocations where call.round == run.round && run.activeNodeIDs.contains(call.nodeID) {
            latest[call.nodeID] = call
        }
        let failures = latest.values.filter { $0.status == .failed }
        guard failures.contains(where: { $0.issue == issue }) else { return .inactive }
        guard run.automaticRetrySuppressed != true else { return .blocked("Automatic retry paused. Continue manually.") }
        guard !latest.values.contains(where: { [.writing, .awaitingAcceptance, .uncertain].contains($0.status) }) else {
            return .blocked("Automatic retry requires confirmed submissions for all active steps.")
        }
        for failure in failures {
            guard let turn = failure.nativeTurnID, !turn.isEmpty, let reason = failure.issue else {
                return .blocked("Automatic retry requires a verified failed Agent turn.")
            }
            let pluginID = run.instance(for: failure)?.pluginID
            guard isTransient(reason, pluginID: pluginID, configuration: configuration) else {
                if isTransient(reason, configuration: .init(enabledRules: Set(AgentWorkflowRetryRule.allCases))) {
                    return .blocked("The matching retry rule is disabled for this Agent on the Host.")
                }
                return .blocked("Automatic retry is unavailable for this failure. Check the Agent before continuing.")
            }
        }
        let attempt = failures.map { failure in
            run.invocations.filter { $0.round == run.round && $0.nodeID == failure.nodeID && $0.status == .failed }.count
        }.max() ?? 0
        guard delays.indices.contains(attempt - 1) else {
            return .blocked("Automatic retry limit reached for this round. Continue manually.")
        }
        return .eligible(Candidate(invocationIDs: Set(failures.map(\.id)), controlRevision: run.controlRevision, attempt: attempt))
    }

    static func isTransient(_ reason: String, pluginID: String? = nil, configuration: AgentWorkflowRetryConfiguration = .init()) -> Bool {
        let enabledRules = configuration.enabledRules(for: pluginID)
        let text = reason.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let permanent = [
            "unauthorized", "forbidden", "authentication", "invalid api key", "incorrect api key", "token expired",
            "quota", "usage limit", "usage_limit",
            "billing", "credit balance", "payment required", "permission denied", "not configured", "model not found",
            "context length", "token limit", "aborted by user", "user cancelled", "user canceled",
        ]
        guard !permanent.contains(where: text.contains) else { return false }
        let statusCodes = Set(text.matches(of: /\b(?:http(?:\s+status)?|status(?:\s+code)?|error(?:\s+code)?)\s*[:=]?\s*(\d{3})\b/).compactMap { Int($0.output.1) })
        let locationError = text.contains("failed_precondition (code 400): user location is not supported for the api use")
        let location = enabledRules.contains(.antigravityLocation) && locationError
        guard !statusCodes.contains(where: { (400...499).contains($0) && $0 != 408 && $0 != 429 && !($0 == 400 && location) }) else { return false }
        if locationError {
            return location
        }
        // agy displays its friendly network warning but reports a raw HTTP
        // transport error to Stop. A bare EOF can also be a local parse error.
        if text.contains(#/\b(?:get|post|put|patch|delete|head) "https?://[^"\s]+": (?:unexpected )?eof$/#) {
            return enabledRules.contains(text.contains("generating and executing: request failed:") ? .antigravityNetwork : .connection)
        }
        return enabledRules.contains { rule in
            switch rule {
            case .connection:
                ["connection failed", "error sending request", "connection reset", "connection refused", "connection closed", "network is unreachable", "network error"].contains(where: text.contains)
            case .timeout:
                text.contains("timed out") || text.contains("timeout") || !statusCodes.isDisjoint(with: [408, 504])
            case .temporaryService:
                ["temporarily unavailable", "service unavailable", "server overloaded"].contains(where: text.contains) || !statusCodes.isDisjoint(with: [500, 502, 503])
            case .rateLimit:
                ["rate limit", "rate_limit", "too many requests"].contains(where: text.contains) || statusCodes.contains(429)
            case .antigravityNetwork:
                text.contains("there was a network issue connecting to the server")
            case .antigravityLocation:
                location
            }
        }
    }
}
