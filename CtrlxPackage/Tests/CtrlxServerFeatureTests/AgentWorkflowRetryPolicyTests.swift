import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerFeature

struct AgentWorkflowRetryPolicyTests {
    static let agyEOF = #"generating and executing: request failed: Post "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse": EOF"#

    @Test
    func overlappingRulesUseTheFirstEnabledRuleInSettingsOrder() {
        let reason = "Network error: timed out"
        #expect(AgentWorkflowRetryPolicy.matchingRule(reason) == .connection)
        #expect(AgentWorkflowRetryPolicy.matchingRule(reason, configuration: .init(enabledRules: [.timeout])) == .timeout)
        #expect(AgentWorkflowRetryPolicy.matchingRule(Self.agyEOF) == .antigravityNetwork)
    }

    @Test(arguments: [
        "Error running remote compact task: Connection failed: error sending request",
        "Connection reset by peer", "Network error: timed out", "HTTP 429: Too many requests",
        "Error code: 503", "status code: 504", "Service temporarily unavailable", "rate_limit_exceeded",
        "There was a network issue connecting to the server, please try again.",
        "There was a network issue connecting to the server, please try\nagain.",
        agyEOF, agyEOF.replacingOccurrences(of: "EOF", with: "unexpected EOF"),
        #"request failed: Get "https://api.example.com/v1": unexpected EOF"#,
    ])
    func transientFailures(reason: String) {
        #expect(AgentWorkflowRetryPolicy.isTransient(reason))
    }

    @Test(arguments: [
        "Tests failed", "The Agent did not confirm task acceptance", "Model not configured",
        "HTTP 401: error sending request", "HTTP 403: Connection failed", "HTTP 400: request timed out",
        "HTTP 429: insufficient_quota", "HTTP 429: You exceeded your current quota", "Rate limit: billing quota exceeded", "Authentication timeout",
        "Permission denied", "Aborted by user after 30s", "The workflow changed. Reload before continuing.",
        "HTTP 401: There was a network issue connecting to the server, please try again.",
        "There was a network issue connecting to the server: quota exceeded",
        "EOF", "unexpected EOF", "request failed: EOF", "Reading workspace file: unexpected EOF",
        #"Post "file:///tmp/in": EOF"#, #"Parse "https://example.org": EOF"#,
        "HTTP 403: " + agyEOF, "permission denied: " + agyEOF, "quota exhausted: " + agyEOF,
        agyEOF + " while parsing JSON",
    ])
    func permanentAndUnknownFailures(reason: String) {
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason))
    }

    @Test(arguments: [
        (AgentWorkflowRetryRule.connection, "Connection failed: error sending request"),
        (.connection, #"Post "https://api.example.com/v1": EOF"#), (.antigravityNetwork, agyEOF),
        (.timeout, "HTTP 408"), (.timeout, "HTTP 504"), (.timeout, "Request timed out"),
        (.temporaryService, "HTTP 503"), (.temporaryService, "Service temporarily unavailable"),
        (.rateLimit, "HTTP 429: Too many requests"),
        (.antigravityNetwork, "There was a network issue connecting to the server, please try\nagain."),
    ])
    func disabledRulesDoNotMatch(rule: AgentWorkflowRetryRule, reason: String) {
        var enabled = AgentWorkflowRetryRule.defaultEnabled
        #expect(AgentWorkflowRetryPolicy.isTransient(reason, configuration: .init(enabledRules: [rule])))
        enabled.remove(rule)
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, configuration: .init(enabledRules: enabled)))
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, configuration: .init(enabledRules: [])))
    }

    @Test(arguments: [
        "FAILED_PRECONDITION (code 400): User location is not supported for\nthe API use.",
        "HTTP 400: FAILED_PRECONDITION (code 400): User location is not supported for the API use.",
        "Error sending request: FAILED_PRECONDITION (code 400): User location is not supported for the API use.",
    ])
    func antigravityLocationIsOptInWithAllTypesByDefault(reason: String) {
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, pluginID: "antigravity"))
        #expect(AgentWorkflowRetryPolicy.isTransient(reason, pluginID: "antigravity", configuration: .init(enabledRules: [.antigravityLocation])))
        #expect(AgentWorkflowRetryPolicy.isTransient(reason, pluginID: "codex", configuration: .init(enabledRules: [.antigravityLocation])))
        #expect(AgentWorkflowRetryPolicy.isTransient(reason, configuration: .init(enabledRules: [.antigravityLocation])))
    }

    @Test(arguments: [
        "HTTP 401: FAILED_PRECONDITION (code 400): User location is not supported for the API use.",
        "Authentication failed: FAILED_PRECONDITION (code 400): User location is not supported for the API use.",
        "HTTP 400: request timed out",
        "HTTP 403: connection failed",
        "HTTP 429: insufficient_quota",
    ])
    func enablingEveryRulePreservesPermanentFailureExclusions(reason: String) {
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, pluginID: "antigravity", configuration: .init(enabledRules: Set(AgentWorkflowRetryRule.allCases))))
    }

    @Test(arguments: [
        (AgentWorkflowRetryRule.connection, "Connection failed"),
        (.antigravityNetwork, agyEOF),
        (.timeout, "HTTP 408"), (.temporaryService, "HTTP 503"), (.rateLimit, "HTTP 429"),
        (.antigravityNetwork, "There was a network issue connecting to the server, please try again."),
        (.antigravityLocation, "FAILED_PRECONDITION (code 400): User location is not supported for the API use."),
    ])
    func everyRuleHonorsAllSpecificAndEmptyAgentScopes(rule: AgentWorkflowRetryRule, reason: String) {
        let all = AgentWorkflowRetryConfiguration(enabledRules: [rule])
        let selected = AgentWorkflowRetryConfiguration(enabledRules: [rule], agentTypesByRule: [rule.rawValue: ["antigravity"]])
        let none = AgentWorkflowRetryConfiguration(enabledRules: [rule], agentTypesByRule: [rule.rawValue: []])
        for pluginID in ["codex", "claude-code", "antigravity", "opencode", "pi", "traex", "omp", "future-plugin"] {
            #expect(AgentWorkflowRetryPolicy.isTransient(reason, pluginID: pluginID, configuration: all))
            #expect(AgentWorkflowRetryPolicy.isTransient(reason, pluginID: pluginID, configuration: selected) == (pluginID == "antigravity"))
            #expect(!AgentWorkflowRetryPolicy.isTransient(reason, pluginID: pluginID, configuration: none))
        }
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, configuration: selected))
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, pluginID: "antigravity", configuration: .init(enabledRules: [], agentTypesByRule: selected.agentTypesByRule)))
    }
}
