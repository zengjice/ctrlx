import CtrlxServerCore
import CtrlxNetworking
import Foundation

/// Only verified terminal failures are eligible. Missing receipts never authorize a resend.
package enum AgentWorkflowRetryPolicy {
    package static let delays: [TimeInterval] = [10, 30, 60]

    package struct Candidate: Equatable, Sendable {
        package let invocationIDs: Set<UUID>
        package let controlRevision: Int?
        package let delay: TimeInterval
        package let label: String
    }

    package enum Decision {
        case inactive
        case blocked(String)
        case eligible(Candidate)
    }

    package static func candidate(in run: AgentWorkflowRun, configuration: AgentWorkflowRetryConfiguration = .init()) -> Candidate? {
        guard case let .eligible(candidate) = decision(in: run, configuration: configuration) else { return nil }
        return candidate
    }

    package static func decision(in run: AgentWorkflowRun, configuration: AgentWorkflowRetryConfiguration) -> Decision {
        guard run.status == .paused, run.restartRecoveryPending != true, run.pendingApproval == nil, !run.hasUnresolvedApprovedAction, let issue = run.issue else { return .inactive }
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
        var labels: Set<String> = []
        var delay: TimeInterval = 0
        for failure in failures {
            guard let turn = failure.nativeTurnID, !turn.isEmpty, let reason = failure.issue else {
                return .blocked("Automatic retry requires a verified failed Agent turn.")
            }
            let pluginID = run.instance(for: failure)?.pluginID
            guard let rule = matchingRule(reason, pluginID: pluginID, configuration: configuration) else {
                if isTransient(reason, configuration: .init(enabledRules: Set(AgentWorkflowRetryRule.allCases))) {
                    return .blocked("The matching retry rule is disabled for this Agent on the Host.")
                }
                return .blocked("Automatic retry is unavailable for this failure. Check the Agent before continuing.")
            }
            let attempt = run.invocations.filter {
                $0.round == run.round && $0.nodeID == failure.nodeID && $0.status == .failed
                    && matchingRule($0.issue ?? "", pluginID: run.instance(for: $0)?.pluginID, configuration: configuration) == rule
            }.count
            let limit = configuration.retryLimit(for: rule)
            if let limit, attempt > limit {
                return .blocked("Automatic retry limit reached for \(rule.title) in this round. Continue manually.")
            }
            labels.insert("\(attempt)/\(limit.map(String.init) ?? "∞")")
            delay = max(delay, delays[(attempt - 1) % delays.count])
        }
        let label = labels.count == 1 ? "Automatic retry \(labels.first ?? "")" : "Automatic retry · \(failures.count) steps"
        return .eligible(Candidate(invocationIDs: Set(failures.map(\.id)), controlRevision: run.controlRevision, delay: delay, label: label))
    }

    package static func isTransient(_ reason: String, pluginID: String? = nil, configuration: AgentWorkflowRetryConfiguration = .init()) -> Bool {
        matchingRule(reason, pluginID: pluginID, configuration: configuration) != nil
    }

    package static func matchingRule(_ reason: String, pluginID: String? = nil, configuration: AgentWorkflowRetryConfiguration = .init()) -> AgentWorkflowRetryRule? {
        let enabledRules = configuration.enabledRules(for: pluginID)
        let text = reason.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let permanent = [
            "unauthorized", "unauthenticated", "forbidden", "authentication", "invalid api key", "incorrect api key", "token expired",
            "quota", "usage limit", "usage_limit",
            "billing", "credit balance", "payment required", "permission denied", "permission_denied", "not configured", "model not found",
            "context length", "context_length", "context window", "context_window",
            "invalid request", "invalid_request_error", "token limit",
            "aborted by user", "user cancelled", "user canceled",
        ]
        guard !permanent.contains(where: text.contains) else { return nil }
        let codeScanText = text.replacing(#/https?://[^"'\s)>]+/#, with: " ")
        let statusCodes = Set(codeScanText.matches(
            of: /\b(?:http(?:\/\d(?:\.\d)?(?:\s+|\s*[:=]\s*)|(?:[\s_]+status(?:[\s_]+code)?)?"?\s*[:=]?\s*)|(?:status|error)(?:[\s_]+code)?"?\s*[:=]?\s*)"?(\d{3})\b/
        ).compactMap { Int($0.output.1) })
        let genericCodes = Set(codeScanText.matches(
            of: /(?:\(\s*code\s*[:=]?\s*|\bcode"?\s*[:=]\s*)"?(\d{3})\b/
        ).compactMap { Int($0.output.1) })
        let exclusionCodes = statusCodes.union(genericCodes)
        if exclusionCodes.contains(404) {
            guard
                enabledRules.contains(.antigravityNotFound),
                !exclusionCodes.contains(where: { (400...499).contains($0) && $0 != 404 }),
                Self.matchesAntigravityNotFound(text) else {
                return nil
            }
            return .antigravityNotFound
        }
        let locationError = text.contains("failed_precondition (code 400): user location is not supported for the api use")
        let location = enabledRules.contains(.antigravityLocation) && locationError
        guard !exclusionCodes.contains(where: { (400...499).contains($0) && $0 != 408 && $0 != 429 && !($0 == 400 && location) }) else { return nil }
        if locationError {
            return location ? .antigravityLocation : nil
        }
        // agy displays its friendly network warning but reports a raw HTTP
        // transport error to Stop. A bare EOF can also be a local parse error.
        if text.contains(#/\b(?:get|post|put|patch|delete|head) "https?://[^"\s]+": (?:unexpected )?eof$/#) {
            let isAntigravityNetworkEOF = text.contains("generating and executing: request failed:")
                || ((pluginID == nil || pluginID == "antigravity") && text.contains("pre-invocation hook:") && text.contains("request failed:"))
                || (pluginID == "antigravity" && text.contains("request failed:"))
            let rule: AgentWorkflowRetryRule = isAntigravityNetworkEOF ? .antigravityNetwork : .connection
            return enabledRules.contains(rule) ? rule : nil
        }
        return AgentWorkflowRetryRule.allCases.first { rule in
            guard enabledRules.contains(rule) else { return false }
            return switch rule {
            case .connection:
                [
                    "connection failed", "error sending request", "connection reset", "connection refused",
                    "connection closed", "network is unreachable", "network error",
                    "stream disconnected before completion: response.failed event received",
                    "stream closed before response.completed",
                ].contains(where: text.contains)
            case .timeout:
                text.contains("timed out") || text.contains("timeout") || !statusCodes.isDisjoint(with: [408, 504])
            case .temporaryService:
                ["temporarily unavailable", "service unavailable", "server overloaded"].contains(where: text.contains) || !statusCodes.isDisjoint(with: [500, 502, 503])
            case .rateLimit:
                ["rate limit", "rate_limit", "too many requests"].contains(where: text.contains) || statusCodes.contains(429)
            case .antigravityNetwork:
                text.contains("there was a network issue connecting to the server")
            case .antigravityNotFound:
                false
            case .antigravityLocation:
                location
            }
        }
    }

    private static func matchesAntigravityNotFound(_ text: String) -> Bool {
        text.wholeMatch(
            of: /^(?:(?:\u{26A0}\u{FE0F}|\u{26A0}\u{FE0E}|\u{26A0}|\u{25B3})\s*)?(?:(?:agent executor error|generating and executing|pre-invocation hook:\s*context summarization|request failed|error sending request|http(?:\/\d(?:\.\d)?)?\s+404(?:\s+not found)?):\s*)*not_found \(code 404\): requested entity was not found\.?(?:\s+error id:\s*[a-z0-9][a-z0-9_-]*\.?)?$/
        ) != nil
    }
}
