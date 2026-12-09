import Foundation

enum AgentWorkflowRetryRule: String, CaseIterable, Identifiable, Sendable {
    case connection
    case timeout
    case temporaryService
    case rateLimit
    case antigravityNetwork
    case antigravityLocation

    static let defaultEnabled = Set(allCases.filter(\.isEnabledByDefault))

    var id: String {
        rawValue
    }

    var isEnabledByDefault: Bool {
        self != .antigravityLocation
    }

    var title: String {
        switch self {
        case .connection: "Connection errors"
        case .timeout: "Request timeouts"
        case .temporaryService: "Temporary server failures"
        case .rateLimit: "Rate limiting"
        case .antigravityNetwork: "Antigravity: network issue"
        case .antigravityLocation: "Antigravity: unsupported location"
        }
    }

    var detail: String {
        switch self {
        case .connection: "Connection failed, error sending request, connection reset/refused/closed, network unreachable or network error."
        case .timeout: "Timed out, timeout, HTTP 408 or HTTP 504."
        case .temporaryService: "Temporarily unavailable, service unavailable, server overloaded, HTTP 500, HTTP 502 or HTTP 503."
        case .rateLimit: "Rate limit, rate_limit, too many requests or HTTP 429."
        case .antigravityNetwork: "There was a network issue connecting to the server, please try again."
        case .antigravityLocation: "FAILED_PRECONDITION (code 400): User location is not supported for the API use."
        }
    }
}

struct AgentWorkflowRetryConfiguration: Equatable, Sendable {
    var enabledRules: Set<AgentWorkflowRetryRule> = AgentWorkflowRetryRule.defaultEnabled
    /// Missing entries mean every current and future Agent type; an empty set means none.
    var agentTypesByRule: [String: Set<String>] = [:]

    func enabledRules(for pluginID: String?) -> Set<AgentWorkflowRetryRule> {
        Set(enabledRules.filter { rule in
            guard let types = agentTypesByRule[rule.rawValue] else { return true }
            guard let pluginID else { return false }
            return types.contains(pluginID)
        })
    }
}
