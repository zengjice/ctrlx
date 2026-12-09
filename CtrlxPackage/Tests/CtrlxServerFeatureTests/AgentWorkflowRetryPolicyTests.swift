import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerFeature

struct AgentWorkflowRetryPolicyTests {
    @Test(arguments: [
        "Error running remote compact task: Connection failed: error sending request",
        "Connection reset by peer", "Network error: timed out", "HTTP 429: Too many requests",
        "Error code: 503", "status code: 504", "Service temporarily unavailable", "rate_limit_exceeded",
        "There was a network issue connecting to the server, please try again.",
        "There was a network issue connecting to the server, please try\nagain.",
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
    ])
    func permanentAndUnknownFailures(reason: String) {
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason))
    }

    @Test(arguments: [
        (AgentWorkflowRetryRule.connection, "Connection failed: error sending request"),
        (.timeout, "HTTP 408"), (.timeout, "HTTP 504"), (.timeout, "Request timed out"),
        (.temporaryService, "HTTP 503"), (.temporaryService, "Service temporarily unavailable"),
        (.rateLimit, "HTTP 429: Too many requests"),
        (.antigravityNetwork, "There was a network issue connecting to the server, please try\nagain."),
    ])
    func disabledRulesDoNotMatch(rule: AgentWorkflowRetryRule, reason: String) {
        var enabled = AgentWorkflowRetryRule.defaultEnabled
        #expect(AgentWorkflowRetryPolicy.isTransient(reason, enabledRules: [rule]))
        enabled.remove(rule)
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, enabledRules: enabled))
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, enabledRules: []))
    }

    @Test(arguments: [
        "FAILED_PRECONDITION (code 400): User location is not supported for\nthe API use.",
        "HTTP 400: FAILED_PRECONDITION (code 400): User location is not supported for the API use.",
        "Error sending request: FAILED_PRECONDITION (code 400): User location is not supported for the API use.",
    ])
    func antigravityLocationIsOptInAndAgentScoped(reason: String) {
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, pluginID: "antigravity"))
        #expect(AgentWorkflowRetryPolicy.isTransient(reason, pluginID: "antigravity", enabledRules: [.antigravityLocation]))
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, pluginID: "codex", enabledRules: [.antigravityLocation]))
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, enabledRules: [.antigravityLocation]))
    }

    @Test(arguments: [
        "HTTP 401: FAILED_PRECONDITION (code 400): User location is not supported for the API use.",
        "Authentication failed: FAILED_PRECONDITION (code 400): User location is not supported for the API use.",
        "HTTP 400: request timed out",
        "HTTP 403: connection failed",
        "HTTP 429: insufficient_quota",
    ])
    func enablingEveryRulePreservesPermanentFailureExclusions(reason: String) {
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, pluginID: "antigravity", enabledRules: Set(AgentWorkflowRetryRule.allCases)))
    }
}
