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
}
