import Foundation

package enum AgentWorkflowRetryRule: String, CaseIterable, Identifiable, Sendable {
    case connection
    case timeout
    case temporaryService
    case rateLimit
    case antigravityNetwork
    case antigravityNotFound
    case antigravityLocation

    package static let defaultEnabled = Set(allCases.filter(\.isEnabledByDefault))

    package var id: String {
        rawValue
    }

    package var isEnabledByDefault: Bool {
        self != .antigravityLocation
    }

    package var title: String {
        switch self {
        case .connection: "Connection errors"
        case .timeout: "Request timeouts"
        case .temporaryService: "Temporary server failures"
        case .rateLimit: "Rate limiting"
        case .antigravityNetwork: "Network issue"
        case .antigravityNotFound: "Entity not found"
        case .antigravityLocation: "Unsupported location"
        }
    }

    package var detail: String {
        switch self {
        case .connection: "Connection failed, reset, refused or closed, network unavailable, request send failure, HTTP request EOF, or stream disconnected before completion (response.failed or closed before response.completed)."
        case .timeout: "Timed out, timeout, HTTP 408 or HTTP 504."
        case .temporaryService: "Temporarily unavailable, service unavailable, server overloaded, HTTP 500, HTTP 502 or HTTP 503."
        case .rateLimit: "Rate limit, rate_limit, too many requests or HTTP 429."
        case .antigravityNetwork: "Antigravity network issue connecting to the server, including HTTP requests ending in EOF or unexpected EOF."
        case .antigravityNotFound: "NOT_FOUND (code 404): Requested entity was not found."
        case .antigravityLocation: "FAILED_PRECONDITION (code 400): User location is not supported for the API use."
        }
    }
}

package struct AgentWorkflowRetryConfiguration: Equatable, Sendable {
    package static let defaultLimit = 3

    package var enabledRules: Set<AgentWorkflowRetryRule> = AgentWorkflowRetryRule.defaultEnabled
    /// Missing entries mean every current and future Agent type; an empty set means none.
    package var agentTypesByRule: [String: Set<String>] = [:]
    /// Zero means unlimited. Missing or invalid values retain the default limit.
    package var limitsByRule: [String: Int] = [:]

    package init(
        enabledRules: Set<AgentWorkflowRetryRule> = AgentWorkflowRetryRule.defaultEnabled,
        agentTypesByRule: [String: Set<String>] = [:],
        limitsByRule: [String: Int] = [:]
    ) {
        self.enabledRules = enabledRules
        self.agentTypesByRule = agentTypesByRule
        self.limitsByRule = limitsByRule
    }

    package func retryLimit(for rule: AgentWorkflowRetryRule) -> Int? {
        let value = limitsByRule[rule.rawValue] ?? Self.defaultLimit
        return value == 0 ? nil : value > 0 ? value : Self.defaultLimit
    }

    package func enabledRules(for pluginID: String?) -> Set<AgentWorkflowRetryRule> {
        Set(enabledRules.filter { rule in
            guard let types = agentTypesByRule[rule.rawValue] else { return true }
            guard let pluginID else { return false }
            return types.contains(pluginID)
        })
    }
}
