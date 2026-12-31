@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentWorkflowRetryPolicyTests {
    static let agyEOF = #"generating and executing: request failed: Post "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse": EOF"#
    static let agyPreInvocationEOF = #"pre-invocation hook: context summarization: request failed: Post "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse": EOF"#
    static let agyNotFound = "NOT_FOUND (code 404): Requested entity was not found."
    static let streamResponseFailed = "stream disconnected before completion: response.failed event received"
    static let streamClosedBeforeCompleted = "stream disconnected before completion: stream closed before response.completed"

    @Test
    func overlappingRulesUseTheFirstEnabledRuleInSettingsOrder() {
        let reason = "Network error: timed out"
        #expect(AgentWorkflowRetryPolicy.matchingRule(reason) == .connection)
        #expect(AgentWorkflowRetryPolicy.matchingRule(reason, configuration: .init(enabledRules: [.timeout])) == .timeout)
        #expect(AgentWorkflowRetryPolicy.matchingRule(Self.agyEOF) == .antigravityNetwork)
        #expect(AgentWorkflowRetryPolicy.matchingRule("HTTP/1.1 503: " + Self.streamResponseFailed) == .connection)
        #expect(AgentWorkflowRetryPolicy.matchingRule("HTTP/1.1 503: " + Self.streamResponseFailed, configuration: .init(enabledRules: [.temporaryService])) == .temporaryService)
        #expect(AgentWorkflowRetryPolicy.matchingRule("status_code: 408: " + Self.streamResponseFailed) == .connection)
        #expect(AgentWorkflowRetryPolicy.matchingRule("status_code: 408: " + Self.streamResponseFailed, configuration: .init(enabledRules: [.timeout])) == .timeout)
        #expect(AgentWorkflowRetryPolicy.matchingRule("status_code: 429: " + Self.streamClosedBeforeCompleted) == .connection)
        #expect(AgentWorkflowRetryPolicy.matchingRule("status_code: 429: " + Self.streamClosedBeforeCompleted, configuration: .init(enabledRules: [.rateLimit])) == .rateLimit)
        #expect(AgentWorkflowRetryPolicy.matchingRule(Self.streamClosedBeforeCompleted + #" {"http_status_code":503}"#) == .connection)
        #expect(AgentWorkflowRetryPolicy.matchingRule(Self.streamClosedBeforeCompleted + #" {"http_status_code":503}"#, configuration: .init(enabledRules: [.temporaryService])) == .temporaryService)
    }

    @Test(arguments: [
        "Error running remote compact task: Connection failed: error sending request",
        "Connection reset by peer", "Network error: timed out", "HTTP 429: Too many requests",
        "Error code: 503", "status code: 504", "Service temporarily unavailable", "rate_limit_exceeded",
        "There was a network issue connecting to the server, please try again.",
        "There was a network issue connecting to the server, please try\nagain.",
        agyEOF, agyEOF.replacingOccurrences(of: "EOF", with: "unexpected EOF"),
        #"request failed: Get "https://api.example.com/v1": unexpected EOF"#,
        #"request failed: Post "https://api.example.com/v1?code=401": unexpected EOF"#,
        #"request failed: Post "https://api.example.com/v1?status_code=403": unexpected EOF"#,
        streamResponseFailed,
        "Stream disconnected before completion:\nresponse.failed event received.",
        "Error running remote compact task: " + streamResponseFailed,
        streamClosedBeforeCompleted,
        "stream closed before response.completed",
        "HTTP/1.1 503: Service unavailable",
        "status_code: 504",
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
        "stream disconnected before completion",
        "response.failed event received",
        "stream disconnected before completion: invalid_request_error",
        "stream disconnected before completion: Your input exceeds the context window",
        "\(streamResponseFailed) (HTTP/1.1 400 Bad Request)",
        "\(streamResponseFailed) (HTTP/2 403)",
        "\(streamResponseFailed) (status_code: 403)",
        #"\#(streamResponseFailed) {"status_code": 403}"#,
        "\(streamResponseFailed) (error_code: 400)",
        "\(streamClosedBeforeCompleted) (HTTP/1.1 400 Bad Request)",
        "\(streamResponseFailed): invalid_request_error",
        "\(streamResponseFailed): invalid request",
        "\(streamResponseFailed): Your input exceeds the context window of this model",
        "\(streamResponseFailed): context_length_exceeded",
        "\(streamResponseFailed): context_window_exceeded",
        "\(streamResponseFailed): insufficient_quota",
        "\(streamResponseFailed): unauthorized",
        "\(streamResponseFailed): permission denied",
        "\(streamResponseFailed): aborted by user",
        "HTTP 401: \(streamResponseFailed)",
        "UNAUTHENTICATED (code 401): \(streamResponseFailed)",
        "PERMISSION_DENIED (code 403): \(streamClosedBeforeCompleted)",
        #"\#(streamClosedBeforeCompleted) {"http_status_code":403}"#,
        "UNKNOWN_ERROR (code 403): \(streamClosedBeforeCompleted)",
        "UNKNOWN_ERROR (code 400): \(streamResponseFailed)",
        "code=401: \(streamResponseFailed)",
        "Error fetching (https://api.example.com/v1?code=401): (code 403) \(streamClosedBeforeCompleted)",
        "Failed to compile code 500 lines",
        "Failed to compile code: 500 errors",
        "Failed to parse file (code 500)",
        #"Reading workspace file: unexpected EOF (line 1: {"code":429})"#,
    ])
    func streamDisconnectPermanentAndUnknownExclusions(reason: String) {
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason))
    }

    @Test(arguments: [
        (AgentWorkflowRetryRule.connection, "Connection failed: error sending request"),
        (.connection, #"Post "https://api.example.com/v1": EOF"#), (.antigravityNetwork, agyEOF),
        (.connection, streamResponseFailed), (.connection, streamClosedBeforeCompleted),
        (.timeout, "HTTP 408"), (.timeout, "HTTP 504"), (.timeout, "Request timed out"),
        (.temporaryService, "HTTP 503"), (.temporaryService, "Service temporarily unavailable"),
        (.rateLimit, "HTTP 429: Too many requests"),
        (.antigravityNetwork, "There was a network issue connecting to the server, please try\nagain."),
        (.antigravityNotFound, agyNotFound),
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
        "HTTP/1.1 400: FAILED_PRECONDITION (code 400): User location is not supported for the API use.",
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
        "UNAUTHENTICATED (code 401): FAILED_PRECONDITION (code 400): User location is not supported for the API use.",
        "status_code: 403: FAILED_PRECONDITION (code 400): User location is not supported for the API use.",
        "Authentication failed: FAILED_PRECONDITION (code 400): User location is not supported for the API use.",
        "HTTP 400: request timed out",
        "HTTP/1.1 400 Bad Request: " + streamResponseFailed,
        "HTTP 403: connection failed",
        "HTTP 429: insufficient_quota",
    ])
    func enablingEveryRulePreservesPermanentFailureExclusions(reason: String) {
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, pluginID: "antigravity", configuration: .init(enabledRules: Set(AgentWorkflowRetryRule.allCases))))
    }

    @Test(arguments: [
        (AgentWorkflowRetryRule.connection, "Connection failed"),
        (.connection, streamResponseFailed),
        (.connection, streamClosedBeforeCompleted),
        (.antigravityNetwork, agyEOF),
        (.timeout, "HTTP 408"), (.temporaryService, "HTTP 503"), (.rateLimit, "HTTP 429"),
        (.antigravityNetwork, "There was a network issue connecting to the server, please try again."),
        (.antigravityNotFound, agyNotFound),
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

    @Test("D5: Antigravity pre-invocation hook & generic request-failed EOF map exclusively to antigravityNetwork without falling back to connection")
    func antigravityRequestFailedEOFUnifiesUnderAntigravityNetworkWithoutFallbackToConnection() {
        let variants = [
            Self.agyPreInvocationEOF,
            Self.agyPreInvocationEOF.replacingOccurrences(of: "EOF", with: "unexpected EOF"),
            Self.agyEOF,
            Self.agyEOF.replacingOccurrences(of: "EOF", with: "unexpected EOF"),
        ]
        var withoutAgyNetwork = AgentWorkflowRetryRule.defaultEnabled
        withoutAgyNetwork.remove(.antigravityNetwork)
        let onlyConnection = AgentWorkflowRetryConfiguration(enabledRules: [.connection])
        let withoutAgyConfig = AgentWorkflowRetryConfiguration(enabledRules: withoutAgyNetwork)

        for reason in variants {
            #expect(AgentWorkflowRetryPolicy.matchingRule(reason) == .antigravityNetwork)
            #expect(AgentWorkflowRetryPolicy.matchingRule(reason, pluginID: "antigravity") == .antigravityNetwork)
            #expect(AgentWorkflowRetryPolicy.isTransient(reason, pluginID: "antigravity"))
            // Disabling antigravityNetwork must NOT fall back to connection.
            #expect(AgentWorkflowRetryPolicy.matchingRule(reason, pluginID: "antigravity", configuration: withoutAgyConfig) == nil)
            #expect(AgentWorkflowRetryPolicy.matchingRule(reason, pluginID: "antigravity", configuration: onlyConnection) == nil)
            #expect(!AgentWorkflowRetryPolicy.isTransient(reason, pluginID: "antigravity", configuration: withoutAgyConfig))
        }

        // Generic Antigravity request-failed EOF with pluginID="antigravity" also maps to antigravityNetwork with no fallback.
        let genericRequestEOF = #"request failed: Post "https://api.example.com/v1": EOF"#
        #expect(AgentWorkflowRetryPolicy.matchingRule(genericRequestEOF, pluginID: "antigravity") == .antigravityNetwork)
        #expect(AgentWorkflowRetryPolicy.matchingRule(genericRequestEOF, pluginID: "antigravity", configuration: withoutAgyConfig) == nil)
        // Non-Antigravity agents keep .connection classification for both generic and pre-invocation hook EOF.
        #expect(AgentWorkflowRetryPolicy.matchingRule(genericRequestEOF, pluginID: "codex") == .connection)
        #expect(AgentWorkflowRetryPolicy.isTransient(genericRequestEOF, pluginID: "codex", configuration: onlyConnection))
        #expect(AgentWorkflowRetryPolicy.matchingRule(Self.agyPreInvocationEOF, pluginID: "codex") == .connection)
        #expect(AgentWorkflowRetryPolicy.matchingRule(Self.agyPreInvocationEOF, pluginID: "codex", configuration: onlyConnection) == .connection)
        #expect(AgentWorkflowRetryPolicy.isTransient(Self.agyPreInvocationEOF, pluginID: "codex", configuration: withoutAgyConfig))
        #expect(AgentWorkflowRetryPolicy.matchingRule(Self.agyPreInvocationEOF, pluginID: nil, configuration: withoutAgyConfig) == nil)
        #expect(AgentWorkflowRetryPolicy.matchingRule(Self.agyPreInvocationEOF, pluginID: "antigravity", configuration: withoutAgyConfig) == nil)

        // Permanent exclusions stay blocked even when paired with pre-invocation hook EOF.
        for blocked in [
            "HTTP 401: " + Self.agyPreInvocationEOF,
            "HTTP 403: " + Self.agyPreInvocationEOF,
            "insufficient_quota: " + Self.agyPreInvocationEOF,
            "aborted by user: " + Self.agyPreInvocationEOF,
        ] {
            #expect(!AgentWorkflowRetryPolicy.isTransient(blocked, pluginID: "antigravity", configuration: .init(enabledRules: Set(AgentWorkflowRetryRule.allCases))))
        }
    }

    @Test("AC1 / D1: Antigravity NOT_FOUND (code 404) matches strict target variants by default and never falls back")
    func antigravityNotFoundMatchesStrictTargetVariantsAndNeverFallsBack() {
        let variants = [
            Self.agyNotFound,
            "NOT_FOUND (code 404): Requested entity was not found",
            "NOT_FOUND (code 404): Requested entity\nwas not found.",
            "⚠ NOT_FOUND (code 404): Requested entity was not found.\nError ID: 29945f17-9ab5-4d5c-8886-22bcf8d73299-5099",
            "⚠️ NOT_FOUND (code 404): Requested entity was not found.\nError ID: 29945f17-9ab5-4d5c-8886-22bcf8d73299-5099",
            "⚠︎ NOT_FOUND (code 404): Requested entity was not found.",
            "△ NOT_FOUND (code 404): Requested entity was not found.\nError ID: req_42",
            "HTTP 404: NOT_FOUND (code 404): Requested entity was not found.",
            "HTTP/1.1 404: NOT_FOUND (code 404): Requested entity was not found.",
            "HTTP/2 404 Not Found: NOT_FOUND (code 404): Requested entity was not found.",
            "Error sending request: NOT_FOUND (code 404): Requested entity was not found.",
            "generating and executing: NOT_FOUND (code 404): Requested entity was not found.",
            "agent executor error: generating and executing: request failed: NOT_FOUND (code 404): Requested entity was not found.",
            "pre-invocation hook: context summarization: request failed: NOT_FOUND (code 404): Requested entity was not found.",
        ]
        var allExceptNotFound = Set(AgentWorkflowRetryRule.allCases)
        allExceptNotFound.remove(.antigravityNotFound)
        let withoutNotFound = AgentWorkflowRetryConfiguration(enabledRules: allExceptNotFound)
        let onlyNotFound = AgentWorkflowRetryConfiguration(enabledRules: [.antigravityNotFound])

        for reason in variants {
            #expect(AgentWorkflowRetryPolicy.matchingRule(reason) == .antigravityNotFound)
            #expect(AgentWorkflowRetryPolicy.matchingRule(reason, pluginID: "antigravity") == .antigravityNotFound)
            #expect(AgentWorkflowRetryPolicy.matchingRule(reason, pluginID: "codex") == .antigravityNotFound)
            #expect(AgentWorkflowRetryPolicy.matchingRule(reason, pluginID: "antigravity", configuration: onlyNotFound) == .antigravityNotFound)
            #expect(AgentWorkflowRetryPolicy.matchingRule(reason, pluginID: "antigravity", configuration: withoutNotFound) == nil)
            #expect(AgentWorkflowRetryPolicy.matchingRule(reason, pluginID: nil, configuration: withoutNotFound) == nil)
        }
    }

    @Test("AC2 / D1: 404 counterexamples stay excluded even when every retry rule is enabled", arguments: [
        // Mixed 408 / 429 / location 400 / other 4xx / 5xx codes.
        "HTTP 408: NOT_FOUND (code 404): Requested entity was not found.",
        "HTTP 429: NOT_FOUND (code 404): Requested entity was not found.",
        "status_code: 408: NOT_FOUND (code 404): Requested entity was not found.",
        "status_code: 429: NOT_FOUND (code 404): Requested entity was not found.",
        "FAILED_PRECONDITION (code 400): User location is not supported for the API use. NOT_FOUND (code 404): Requested entity was not found.",
        "HTTP 400: NOT_FOUND (code 404): Requested entity was not found.",
        "HTTP 401: NOT_FOUND (code 404): Requested entity was not found.",
        "UNAUTHENTICATED (code 401): NOT_FOUND (code 404): Requested entity was not found.",
        "status_code: 403: NOT_FOUND (code 404): Requested entity was not found.",
        "HTTP 503: NOT_FOUND (code 404): Requested entity was not found.",
        // Different error identifiers and generic 404s.
        "INVALID_ARGUMENT (code 404): Requested entity was not found.",
        "OTHER_NOT_FOUND (code 404): Requested entity was not found.",
        "NOT_FOUND (code 404): File not found.",
        "NOT_FOUND (code 404): Model not found.",
        "HTTP 404: Connection failed",
        "HTTP 404: Model not found",
        "status_code: 404: request timed out",
        // Extended copy, unexpected prefixes, trailing text, empty Error ID.
        "NOT_FOUND (code 404): Requested entity was not found. Model gemini-3-pro does not exist.",
        "NOT_FOUND (code 404): Requested entity was not found in project demo.",
        "NOT_FOUND (code 404): Requested entity was not found. Error ID: 29945f17-9ab5-4d5c-8886-22bcf8d73299-5099 trailing",
        "NOT_FOUND (code 404): Requested entity was not found. Error ID:",
        "Tests failed: NOT_FOUND (code 404): Requested entity was not found.",
        "Command failed: NOT_FOUND (code 404): Requested entity was not found.",
        "Connection failed: NOT_FOUND (code 404): Requested entity was not found.",
        // JSON quotes and raw JSON payloads.
        #"{"error": "NOT_FOUND (code 404): Requested entity was not found."}"#,
        #"{"error": {"code": 404, "message": "Requested entity was not found.", "status": "NOT_FOUND"}}"#,
        // Permanent exclusions paired with target phrase.
        "Authentication failed: NOT_FOUND (code 404): Requested entity was not found.",
        "insufficient_quota: NOT_FOUND (code 404): Requested entity was not found.",
        "Permission denied: NOT_FOUND (code 404): Requested entity was not found.",
        "Aborted by user: NOT_FOUND (code 404): Requested entity was not found.",
    ])
    func antigravityNotFoundRejectsMixedCodesDifferentErrorsExtendedCopyAndJSON(reason: String) {
        let allRules = AgentWorkflowRetryConfiguration(enabledRules: Set(AgentWorkflowRetryRule.allCases))
        #expect(AgentWorkflowRetryPolicy.matchingRule(reason, pluginID: "antigravity", configuration: allRules) == nil)
        #expect(!AgentWorkflowRetryPolicy.isTransient(reason, pluginID: "antigravity", configuration: allRules))
    }

    @Test("AC1 / AC2: Decision reports disabled rule for target 404 and unavailable for non-matching 404")
    func antigravityNotFoundDecisionBlockedReasons() throws {
        func makePausedRun(issue: String) throws -> AgentWorkflowRun {
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let hostID = UUID()
            let instance = AgentWorkflowInstance(
                id: UUID(), hostID: hostID, pluginID: "antigravity", processID: 100, processRuntimeID: "501:100:1:0",
                workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%1", conversationID: UUID().uuidString, displayName: "Antigravity",
                workingDirectory: "/tmp/work", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            let node = AgentWorkflowNode(name: "Step", agentInstanceID: instance.id)
            let definition = AgentWorkflowDefinition(name: "Flow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var execution = try AgentWorkflowExecution(validating: AgentWorkflowRun(
                definition: definition, instances: [instance], createdAt: now, authorizationExpiresAt: now.addingTimeInterval(3_600)
            ))
            let call = try execution.prepareInvocation(nodeID: node.id, now: now)
            try execution.beginWriting(invocationID: call.id, instance: instance, now: now)
            try execution.accept(invocationID: call.id, instance: instance, nativeTurnID: "step-0")
            try execution.fail(invocationID: call.id, instance: instance, nativeTurnID: "step-0", reason: issue)
            return execution.run
        }

        let targetRun = try makePausedRun(issue: "⚠ NOT_FOUND (code 404): Requested entity was not found.\nError ID: 29945f17-9ab5-4d5c-8886-22bcf8d73299-5099")
        var withoutNotFound = AgentWorkflowRetryRule.defaultEnabled
        withoutNotFound.remove(.antigravityNotFound)
        if case let .blocked(message) = AgentWorkflowRetryPolicy.decision(in: targetRun, configuration: .init(enabledRules: withoutNotFound)) {
            #expect(message == "The matching retry rule is disabled for this Agent on the Host.")
        } else {
            Issue.record("Expected blocked decision when antigravityNotFound is disabled")
        }

        let narrowedScope = AgentWorkflowRetryConfiguration(agentTypesByRule: [AgentWorkflowRetryRule.antigravityNotFound.rawValue: ["codex"]])
        if case let .blocked(message) = AgentWorkflowRetryPolicy.decision(in: targetRun, configuration: narrowedScope) {
            #expect(message == "The matching retry rule is disabled for this Agent on the Host.")
        } else {
            Issue.record("Expected blocked decision when antigravity is excluded from agent scope")
        }

        let unknown404Run = try makePausedRun(issue: "NOT_FOUND (code 404): Requested entity was not found. Model missing.")
        if case let .blocked(message) = AgentWorkflowRetryPolicy.decision(in: unknown404Run, configuration: .init(enabledRules: Set(AgentWorkflowRetryRule.allCases))) {
            #expect(message == "Automatic retry is unavailable for this failure. Check the Agent before continuing.")
        } else {
            Issue.record("Expected unavailable decision for non-matching 404")
        }
    }
}
