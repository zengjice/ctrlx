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
    init(_ lines: [String]) {
        self.lines = lines
    }

    func terminalSnapshot(paneID: String) -> [String]? {
        lines
    }

    func setLines(_ lines: [String]) {
        self.lines = lines
    }

    func sendKeys(sessionID: String, _ keys: [PluginTmuxKey]) {
        batches.append(keys)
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
}
