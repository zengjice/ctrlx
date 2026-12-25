import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

private actor FormHost: PluginHost {
    var lines: [String]
    var batches: [[PluginTmuxKey]] = []
    var acceptsPermissionKeys = true
    var nativeFormResults: [PluginKeyDeliveryResult] = []
    init(_ lines: [String]) {
        self.lines = lines
    }

    func terminalSnapshot(paneID: String) -> [String]? {
        lines
    }

    func setLines(_ lines: [String]) {
        self.lines = lines
    }

    func setNativeFormResults(_ results: [PluginKeyDeliveryResult]) {
        nativeFormResults = results
    }

    func sendKeys(sessionID: String, _ keys: [PluginTmuxKey]) {
        batches.append(keys)
    }

    func sendNativeFormKeys(sessionID: String, _ keys: [PluginTmuxKey]) -> PluginKeyDeliveryResult {
        let outcome = nativeFormResults.isEmpty ? .delivered : nativeFormResults.removeFirst()
        if outcome != .notWritten {
            batches.append(keys)
        }
        return outcome
    }

    func sendPermissionKeys(sessionID _: String, _ keys: [PluginTmuxKey]) -> Bool {
        guard acceptsPermissionKeys else { return false }
        batches.append(keys)
        return true
    }

    func rejectPermissionKeys() {
        acceptsPermissionKeys = false
    }

    func setProjects(_: [AgentProject]) { }
    func emit(_: PluginEvent) { }
    func sendText(sessionID: String, _: String) { }
    func log(_: LogLine) { }
}

private extension AntigravityPluginCore {
    func seed(_ form: AntigravityNativeForm, host: any PluginHost) {
        self.host = host
        nativeForms["%1"] = form
    }
}

struct AntigravityFormDeliveryTests {
    @Test(arguments: ["current", "missingEvidence", "replaced", "amended", "policyChanged", "navigated", "alreadyNavigated", "deliveryRefused", "revokedDuringVerification"], [false, true])
    func automaticFallbackRechecksNativeEvidenceAndTheMenu(scenario: String, reviewed: Bool) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let lines = reviewed ? AntigravityNativePermissionFixtures.reviewedLines : AntigravityNativePermissionFixtures.lines
        let command = reviewed ? AntigravityNativePermissionFixtures.reviewedCommand : AntigravityNativePermissionFixtures.command
        let host = FormHost(lines)
        if scenario == "alreadyNavigated" {
            await host.setLines(lines.map { $0 == "> 1. Yes, run command" ? "1. Yes, run command" : $0 == "3. Always allow" ? "> 3. Always allow" : $0 })
        }
        if scenario == "deliveryRefused" {
            await host.rejectPermissionKeys()
        }
        let native = try #require(AntigravityNativePermissionContext(payload: [
            "conversationId": AntigravityNativePermissionFixtures.conversationID,
            "artifactDirectoryPath": "/private/fixture/brain/\(AntigravityNativePermissionFixtures.conversationID)", "stepIdx": 2,
        ], callID: AntigravityNativePermissionFixtures.callID))
        let form = AntigravityNativeForm(requestID: "request", conversationID: "conversation", sequence: 1, callID: "call", nativeTool: "run_command", permission: true, questions: .init(questions: []), permissionSignature: AntigravityPluginCore.permissionSignature(lines, tool: "run_command"), nativePermission: native, autoReview: true)
        await core.seed(form, host: host)
        await withDependencies {
            $0[AntigravityNativePermissionClient.self].isAutoReview = { _, _ in
                if scenario == "replaced" {
                    await core.seed(.init(requestID: "replacement", conversationID: "conversation", sequence: 2, callID: "replacement", nativeTool: "run_command", permission: true, questions: .init(questions: [])), host: host)
                } else if scenario == "amended" {
                    await host.setLines(lines.map { $0 == "  " + command ? "  printf amended" : $0 })
                } else if scenario == "policyChanged" {
                    await host.setLines(lines.map { $0.hasPrefix("Reason:") ? "Reason: explicit Ask rule" : $0 })
                } else if scenario == "navigated" {
                    await host.setLines(lines.map { $0 == "> 1. Yes, run command" ? "1. Yes, run command" : $0 == "4. No, cancel" ? "> 4. No, cancel" : $0 })
                } else if scenario == "revokedDuringVerification" {
                    await host.rejectPermissionKeys()
                }
                return scenario != "missingEvidence"
            }
        } operation: {
            #expect(await core.autoApprovePermission(sessionID: "%1", requestID: "request") == (scenario == "current"))
            #expect(await core.autoApprovePermission(sessionID: "%1", requestID: "request") == false)
        }
        #expect(await host.batches == (scenario == "current" ? [[.enter]] : []))
        if scenario == "deliveryRefused" {
            #expect(await core.deliverNativeForm(sessionID: "%1", requestID: "request", .permission(decision: .allow, appliedSuggestionID: nil)))
            #expect(await host.batches == [[.enter]])
        }
        await core.shutdown()
    }

    @Test
    func visibleFallbackTextAloneCannotAuthorizeAForm() async {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let host = FormHost(["Reason: the auto-run safety check did not reach a decision", "Run this command?", "> 1. Yes, run command", "4. No, cancel"])
        await core.seed(.init(requestID: "request", conversationID: "conversation", sequence: 1, callID: "call", nativeTool: "run_command", permission: true, questions: .init(questions: [])), host: host)
        #expect(await core.autoApprovePermission(sessionID: "%1", requestID: "request") == false)
        #expect(await host.batches.isEmpty)
        await core.shutdown()
    }

    @Test
    func concurrentViewerAnswersCannotSubmitTheQuestionTwice() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let questions = try #require(AntigravityPluginCore.questions([["question": "Which?", "options": ["One", "Two"]]]))
        let host = FormHost(["> Old task", "Question", "Question 1/1: Which?", "> 1. One", " 2. Two", "↑/↓ Navigate · esc Skip"])
        await core.seed(.init(requestID: "request", conversationID: "conversation", sequence: 1, callID: "call", nativeTool: "ask_question", permission: false, questions: questions), host: host)
        let answer = AgentResponse.askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o1"])])
        async let first: Void = core.deliverResponse(sessionID: "%1", requestID: "request", answer)
        async let second: Void = core.deliverResponse(sessionID: "%1", requestID: "request", answer)
        _ = await (first, second)
        #expect(await host.batches.count == 1)
        #expect(await host.batches.first?.first == .down)
        await core.shutdown()
    }

    @Test
    func mixedMultipleChoiceAndCustomTextUseTheNativeWriteInOption() throws {
        let request = try #require(AntigravityPluginCore.questions([["question": "Which?", "options": ["One", "Two"], "is_multi_select": true]]))
        let question = try #require(request.questions.first)
        #expect(AntigravityPluginCore.answerKeys(.init(questionID: "q0", selectedOptionIDs: ["q0-o0"], freeText: "Custom"), question: question) == [.space, .down, .down, .enter, .text("Custom"), .enter])
    }

    private func permission(_ command: String = "printf fixture", rule: String = "printf", cursor: Int = 1) -> [String] {
        [
            "Requesting permission for:",
            command,
            "Run this command?",
            "1. Yes, run command",
            "2. Yes, and always allow in this conversation for commands that start with '\(rule)'",
            "3. Yes, and always allow for commands that start with '\(rule)' (Persist to settings.json)",
            "4. No, cancel",
            "↑/↓ Navigate · tab Amend",
        ].enumerated().map { index, line in
            (3...6).contains(index) ? (index == cursor + 2 ? "> " : "  ") + line : line
        }
    }

    @Test("Native rule choices preserve semantic whitespace and tolerate cursor movement", arguments: [nil, "native-choice-2", "native-choice-3", "unknown"] as [String?], [1, 3])
    func permissionRules(_ suggestion: String?, cursor: Int) async {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let lines = permission("printf '%s' 'alpha  beta'", rule: "printf alpha  beta")
        let host = FormHost(permission("printf '%s' 'alpha  beta'", rule: "printf alpha  beta", cursor: cursor))
        await core.seed(.init(requestID: "request", conversationID: "conversation", sequence: 1, callID: "call", nativeTool: "run_command", permission: true, questions: .init(questions: []), permissionSignature: AntigravityPluginCore.permissionSignature(lines, tool: "run_command"), permissionSuggestions: AntigravityPluginCore.permissionSuggestions(lines, tool: "run_command")), host: host)
        await core.deliverResponse(sessionID: "%1", requestID: "request", .permission(decision: .allow, appliedSuggestionID: suggestion))
        let keys = await host.batches.flatMap { $0 }
        if suggestion == "unknown" {
            #expect(keys.isEmpty)
        } else {
            #expect(keys.last == .enter)
            #expect(keys.filter { $0 == .up }.count == cursor - 1)
            #expect(keys.filter { $0 == .down }.count == (suggestion == nil ? 0 : suggestion == "native-choice-2" ? 1 : 2))
        }
        await core.shutdown()
    }

    @Test("Amending command or rule whitespace invalidates an old persistent approval", arguments: ["command", "command-space", "command-tab", "rule-space", "rule-tab", "command-marker"])
    func amendedPermissionIsNotApproved(_ change: String) async {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        var original = permission("printf '%s' 'alpha  beta'", rule: "printf alpha  beta")
        if change == "command-marker" {
            original[1] = "> fixture"
        }
        var current = original
        switch change {
        case "command-space": current[1] = "printf '%s' 'alpha beta'"
        case "command-tab": current[1] = "printf '%s' 'alpha\tbeta'"
        case "rule-space": current[5] = current[5].replacingOccurrences(of: "alpha  beta", with: "alpha beta")
        case "rule-tab": current[5] = current[5].replacingOccurrences(of: "alpha  beta", with: "alpha\tbeta")
        case "command-marker": current[1] = "fixture"
        default: current[1] = "different-command"
        }
        let host = FormHost(current)
        await core.seed(.init(requestID: "request", conversationID: "conversation", sequence: 1, callID: "call", nativeTool: "run_command", permission: true, questions: .init(questions: []), permissionSignature: AntigravityPluginCore.permissionSignature(original, tool: "run_command"), permissionSuggestions: AntigravityPluginCore.permissionSuggestions(original, tool: "run_command")), host: host)
        await core.deliverResponse(sessionID: "%1", requestID: "request", .permission(decision: .allow, appliedSuggestionID: "native-choice-3"))
        #expect(await host.batches.isEmpty)
        await core.shutdown()
    }

    private func filePermission(_ contents: String, cursor: Int = 1, tool: String = "write_file") -> [String] {
        [
            "Create file",
            "──────────",
            "fixture.txt",
            contents,
            tool == "edit_file" ? "Accept this file edit?" : "Allow creation of this file?",
            cursor == 1 ? (tool == "edit_file" ? "> 1. Yes, accept this change" : "> 1. Yes, allow creation") : (tool == "edit_file" ? "  1. Yes, accept this change" : "  1. Yes, allow creation"),
            cursor == 2 ? (tool == "edit_file" ? "> 2. No, reject this change" : "> 2. No, deny creation") : (tool == "edit_file" ? "  2. No, reject this change" : "  2. No, deny creation"),
            "↑/↓ Navigate",
        ]
    }

    @Test("File-content whitespace changes reject an old approval", arguments: [" alpha  beta", "  alpha beta"], ["write_file", "edit_file"])
    func amendedFileWhitespaceIsNotApproved(_ contents: String, tool: String) async {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let original = filePermission("  alpha  beta", tool: tool)
        let host = FormHost(filePermission(contents, tool: tool))
        await core.seed(.init(requestID: "request", conversationID: "conversation", sequence: 1, callID: "call", nativeTool: tool, permission: true, questions: .init(questions: []), permissionSignature: AntigravityPluginCore.permissionSignature(original, tool: tool)), host: host)
        await core.deliverResponse(sessionID: "%1", requestID: "request", .permission(decision: .allow, appliedSuggestionID: nil))
        #expect(await host.batches.isEmpty)
        await core.shutdown()
    }

    @Test("Unchanged file permissions still allow or deny after cursor movement", arguments: [PermissionDecision.allow, .deny], ["write_file", "edit_file"])
    func filePermissionDecisions(_ decision: PermissionDecision, tool: String) async {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let original = filePermission("  alpha  beta", tool: tool)
        let host = FormHost(filePermission("  alpha  beta", cursor: 2, tool: tool))
        await core.seed(.init(requestID: "request", conversationID: "conversation", sequence: 1, callID: "call", nativeTool: tool, permission: true, questions: .init(questions: []), permissionSignature: AntigravityPluginCore.permissionSignature(original, tool: tool)), host: host)
        await core.deliverResponse(sessionID: "%1", requestID: "request", .permission(decision: decision, appliedSuggestionID: nil))
        let keys = await host.batches.flatMap { $0 }
        #expect(keys.first == .up && keys.last == .enter)
        #expect(keys.filter { $0 == .down }.count == (decision == .allow ? 0 : 1))
        await core.shutdown()
    }

    @Test("Verified question rejects multiline and oversized custom text without blocking a valid retry")
    func verifiedQuestionRejectsInvalidCustomTextAndAllowsEdit() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let questions = try #require(AntigravityPluginCore.questions([["question": "Which?", "options": ["One", "Two"]]]))
        let host = FormHost(["Question", "Question 1/1: Which?", "> 1. One", "  2. Two", "↑/↓ Navigate · esc Skip"])
        await core.seed(.init(requestID: "request", conversationID: "conversation", sequence: 1, callID: "call", nativeTool: "ask_question", permission: false, questions: questions), host: host)

        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "request", .askUserQuestion(answers: [
                .init(questionID: "q0", selectedOptionIDs: [], freeText: "first line\nsecond line"),
            ]))
            Issue.record("Expected multiline freeText rejection")
        } catch {
            #expect(error.localizedDescription.contains("single line"))
        }

        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "request", .askUserQuestion(answers: [
                .init(questionID: "q0", selectedOptionIDs: [], freeText: String(repeating: "a", count: 4_097)),
            ]))
            Issue.record("Expected oversized freeText rejection")
        } catch {
            #expect(error.localizedDescription.contains("4,096"))
        }

        #expect(await host.batches.isEmpty)

        try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "request", .askUserQuestion(answers: [
            .init(questionID: "q0", selectedOptionIDs: [], freeText: "valid single line"),
        ]))
        #expect(await host.batches == [[.down, .delay(50), .down, .delay(50), .enter, .delay(50), .text("valid single line"), .delay(50), .enter]])
        await core.shutdown()
    }

    @Test("Verified question allows retry after notWritten and locks after uncertain delivery")
    func verifiedQuestionDeliveryNotWrittenRetriesAndUncertainLocks() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let questions = try #require(AntigravityPluginCore.questions([["question": "Which?", "options": ["One", "Two"]]]))
        let host = FormHost(["Question", "Question 1/1: Which?", "> 1. One", "  2. Two", "↑/↓ Navigate · esc Skip"])
        await core.seed(.init(requestID: "req-retry", conversationID: "conversation", sequence: 1, callID: "call-1", nativeTool: "ask_question", permission: false, questions: questions), host: host)
        await host.setNativeFormResults([.notWritten, .delivered])
        let answer = AgentResponse.askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o1"])])

        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "req-retry", answer)
            Issue.record("Expected retryable delivery failure on notWritten")
        } catch {
            #expect(error.localizedDescription.contains("Try submitting again"))
        }
        #expect(await host.batches.isEmpty)

        try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "req-retry", answer)
        #expect(await host.batches == [[.down, .delay(50), .enter]])

        // Uncertain delivery must keep the dedupe latch and reject retries without sending more keys.
        await core.seed(.init(requestID: "req-uncertain", conversationID: "conversation", sequence: 2, callID: "call-2", nativeTool: "ask_question", permission: false, questions: questions), host: host)
        await host.setNativeFormResults([.uncertain, .delivered])
        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "req-uncertain", answer)
            Issue.record("Expected uncertain delivery failure")
        } catch {
            #expect(error.localizedDescription.contains("Check Terminal"))
        }
        let batchCountAfterUncertain = await host.batches.count
        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "req-uncertain", answer)
            Issue.record("Expected repeated attempt after uncertain delivery to fail")
        } catch {
            #expect(error.localizedDescription.contains("Check Terminal"))
        }
        #expect(await host.batches.count == batchCountAfterUncertain)
        await core.shutdown()
    }

    @Test("Multi-question failure after question 1 locks as uncertain instead of replaying question 1")
    func verifiedMultiQuestionPartialFailureLocksAsUncertain() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let questions = try #require(AntigravityPluginCore.questions([
            ["question": "First?", "options": ["A", "B"]],
            ["question": "Second?", "options": ["C", "D"]],
        ]))
        let host = FormHost(["Question", "Question 1/2: First?", "> 1. A", "  2. B", "↑/↓ Navigate · esc Skip"])
        await core.seed(.init(requestID: "req-multi", conversationID: "conversation", sequence: 1, callID: "call", nativeTool: "ask_question", permission: false, questions: questions), host: host)
        await host.setNativeFormResults([.delivered, .notWritten])
        let answer = AgentResponse.askUserQuestion(answers: [
            .init(questionID: "q0", selectedOptionIDs: ["q0-o0"]),
            .init(questionID: "q1", selectedOptionIDs: ["q1-o1"]),
        ])
        // Simulate terminal advancing to question 2 after question 1's keys are sent.
        let watcher = Task {
            while await host.batches.isEmpty {
                try? await Task.sleep(for: .milliseconds(10))
            }
            await host.setLines(["Question", "Question 2/2: Second?", "> 1. C", "  2. D", "↑/↓ Navigate · esc Skip"])
        }
        defer { watcher.cancel() }

        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "req-multi", answer)
            Issue.record("Expected partial multi-question delivery error")
        } catch {
            #expect(error.localizedDescription.contains("earlier answers"))
        }
        #expect(await host.batches.count == 1)

        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "req-multi", answer)
            Issue.record("Expected subsequent retry after partial delivery to stay locked")
        } catch {
            #expect(error.localizedDescription.contains("Check Terminal"))
        }
        #expect(await host.batches.count == 1)
        await core.shutdown()
    }

    @Test("Verified manual permission handles feedback rejection, notWritten retry, and uncertain lock")
    func verifiedManualPermissionDeliveryOutcomes() async {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let lines = permission()
        let host = FormHost(lines)
        let signature = AntigravityPluginCore.permissionSignature(lines, tool: "run_command")
        let suggestions = AntigravityPluginCore.permissionSuggestions(lines, tool: "run_command")
        await core.seed(.init(requestID: "perm-1", conversationID: "conversation", sequence: 1, callID: "call-1", nativeTool: "run_command", permission: true, questions: .init(questions: []), permissionSignature: signature, permissionSuggestions: suggestions), host: host)

        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "perm-1", .permission(decision: .denyWithFeedback("no"), appliedSuggestionID: nil))
            Issue.record("Expected denyWithFeedback rejection")
        } catch {
            #expect(error.localizedDescription.contains("custom deny feedback"))
        }
        #expect(await host.batches.isEmpty)

        await host.setNativeFormResults([.notWritten, .delivered])
        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "perm-1", .permission(decision: .allow, appliedSuggestionID: nil))
            Issue.record("Expected notWritten failure")
        } catch {
            #expect(error.localizedDescription.contains("Try submitting again"))
        }
        #expect(await host.batches.isEmpty)

        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "perm-1", .permission(decision: .allow, appliedSuggestionID: nil))
        } catch {
            Issue.record("Expected retry after notWritten to succeed: \(error)")
        }
        #expect(await host.batches == [[.enter]])

        await core.seed(.init(requestID: "perm-2", conversationID: "conversation", sequence: 2, callID: "call-2", nativeTool: "run_command", permission: true, questions: .init(questions: []), permissionSignature: signature, permissionSuggestions: suggestions), host: host)
        await host.setNativeFormResults([.uncertain, .delivered])
        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "perm-2", .permission(decision: .deny, appliedSuggestionID: nil))
            Issue.record("Expected uncertain failure")
        } catch {
            #expect(error.localizedDescription.contains("Check Terminal"))
        }
        let countAfterUncertain = await host.batches.count
        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "perm-2", .permission(decision: .deny, appliedSuggestionID: nil))
            Issue.record("Expected second attempt after uncertain to stay locked")
        } catch {
            #expect(error.localizedDescription.contains("Check Terminal"))
        }
        #expect(await host.batches.count == countAfterUncertain)
        await core.shutdown()
    }

    @Test("Delivered form rejects conflicting responses and keeps identical retries idempotent")
    func verifiedDeliveredFormRejectsConflictingResponsesAndKeepsIdenticalIdempotent() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let questions = try #require(AntigravityPluginCore.questions([["question": "Which?", "options": ["One", "Two"]]]))
        let host = FormHost(["Question", "Question 1/1: Which?", "> 1. One", "  2. Two", "↑/↓ Navigate · esc Skip"])
        await core.seed(.init(requestID: "req-conflict", conversationID: "conversation", sequence: 1, callID: "call-1", nativeTool: "ask_question", permission: false, questions: questions), host: host)

        let optionA = AgentResponse.askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o0"])])
        let optionB = AgentResponse.askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o1"])])
        try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "req-conflict", optionA)
        #expect(await host.batches == [[.enter]])

        // Even after the terminal menu advances before PostToolUse, identical retry stays idempotent.
        await host.setLines(["Working..."])
        try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "req-conflict", optionA)
        #expect(await host.batches.count == 1)

        // A conflicting answer from a second Viewer must fail without sending more keys.
        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "req-conflict", optionB)
            Issue.record("Expected conflict error for a different answer on an already-delivered question")
        } catch {
            #expect(error.localizedDescription.contains("already answered with a different response"))
        }
        #expect(await host.batches.count == 1)

        // An invalid answer must also fail rather than reporting idempotent success.
        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "req-conflict", .askUserQuestion(answers: [
                .init(questionID: "q0", selectedOptionIDs: [], freeText: "bad\nline"),
            ]))
            Issue.record("Expected validation error for malformed answer after delivery")
        } catch {
            #expect(error.localizedDescription.contains("single line"))
        }
        #expect(await host.batches.count == 1)

        // Manual permission: Allow delivered -> identical Allow is idempotent, Deny or different scope fails.
        let permLines = permission()
        await host.setLines(permLines)
        let signature = AntigravityPluginCore.permissionSignature(permLines, tool: "run_command")
        let suggestions = AntigravityPluginCore.permissionSuggestions(permLines, tool: "run_command")
        await core.seed(.init(requestID: "perm-conflict", conversationID: "conversation", sequence: 2, callID: "call-2", nativeTool: "run_command", permission: true, questions: .init(questions: []), permissionSignature: signature, permissionSuggestions: suggestions), host: host)

        try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "perm-conflict", .permission(decision: .allow, appliedSuggestionID: nil))
        let countAfterAllow = await host.batches.count
        await host.setLines(["Running..."])
        try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "perm-conflict", .permission(decision: .allow, appliedSuggestionID: nil))
        #expect(await host.batches.count == countAfterAllow)

        for conflicting in [
            AgentResponse.permission(decision: .deny, appliedSuggestionID: nil),
            AgentResponse.permission(decision: .allow, appliedSuggestionID: "native-choice-2"),
        ] {
            do {
                try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "perm-conflict", conflicting)
                Issue.record("Expected conflict error for opposing or differing permission decision")
            } catch {
                #expect(error.localizedDescription.contains("already answered with a different response"))
            }
        }
        #expect(await host.batches.count == countAfterAllow)

        // YOLO autoApprovePermission records (.allow, nil), so a conflicting manual Deny also fails.
        let autoLines = AntigravityNativePermissionFixtures.reviewedLines
        await host.setLines(autoLines)
        let native = try #require(AntigravityNativePermissionContext(payload: [
            "conversationId": AntigravityNativePermissionFixtures.conversationID,
            "artifactDirectoryPath": "/private/fixture/brain/\(AntigravityNativePermissionFixtures.conversationID)",
            "stepIdx": 2,
        ], callID: AntigravityNativePermissionFixtures.callID))
        await core.seed(.init(requestID: "perm-auto", conversationID: "conversation", sequence: 3, callID: "call-3", nativeTool: "run_command", permission: true, questions: .init(questions: []), permissionSignature: AntigravityPluginCore.permissionSignature(autoLines, tool: "run_command"), permissionSuggestions: AntigravityPluginCore.permissionSuggestions(autoLines, tool: "run_command"), nativePermission: native, autoReview: true), host: host)
        await withDependencies {
            $0[AntigravityNativePermissionClient.self].isAutoReview = { _, _ in true }
        } operation: {
            #expect(await core.autoApprovePermission(sessionID: "%1", requestID: "perm-auto"))
        }
        let countAfterAuto = await host.batches.count
        do {
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: "perm-auto", .permission(decision: .deny, appliedSuggestionID: nil))
            Issue.record("Expected conflict error for manual Deny after YOLO auto-allow")
        } catch {
            #expect(error.localizedDescription.contains("already answered with a different response"))
        }
        #expect(await host.batches.count == countAfterAuto)
        await core.shutdown()
    }
}
