import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CodexPluginCore

/// Drives the raw Codex hook payload → `PluginEvent` translation through the
/// real `CodexPluginCore.handleIngress`, using realistic hook JSON shapes. Codex
/// routes through the SAME `/api/hooks` → `HookAction.from` path with
/// `agent=codex`, so the payloads parse into the same `HookAction` enum; the
/// notification copy differs (Codex-flavored). Asserts the working / attention /
/// notification / responseRequest / appActions fields the dispatcher fans out.
struct CodexTranslatorTests {
    // MARK: - Helpers

    /// Builds an initialized core wired to a fresh mock host. The pane↔session
    /// correlation store is pointed at a throwaway temp dir so tests never touch
    /// the real `~/.ctrlx/codex-sessions/`.
    private func makeCore() async throws -> (CodexPluginCore, MockPluginHost) {
        let host = MockPluginHost()
        let correlationRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-cx-corr-\(UUID().uuidString)")
        let core = CodexPluginCore(correlation: CodexSessionCorrelation(root: correlationRoot))
        let env = PluginEnv(
            pluginRoot: URL(fileURLWithPath: NSTemporaryDirectory()),
            stateDir: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("ctrlx-cx-test-\(UUID().uuidString)"),
            appVersion: "1.0",
            settings: Data(),
            marketplaceSource: URL(fileURLWithPath: "/")
        )
        try await core.initialize(env, host: host)
        return (core, host)
    }

    private func frame(
        _ json: String,
        pane: String = "%1"
    ) -> IngressFrame {
        let context = ["TMUX_PANE": pane]
        return IngressFrame(
            pluginID: CodexPluginCore.pluginID,
            context: context,
            payload: Data(json.utf8)
        )
    }

    @Test("Native permission hooks retain stable IDs and never deliver terminal approval keys", arguments: [
        "echo ok", "function demoHost { echo \"$@\"; }\ndemoHost resources\ndf -h .",
        "await tools.exec_command({cmd: \"echo nested\"})"
    ])
    func nativePermission(command: String) async throws {
        let (core, host) = try await makeCore()
        defer { Task { await core.shutdown() } }
        let token = UUID().uuidString
        let payload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PermissionRequest", "session_id": "native", "tool_name": "Bash",
            "tool_input": ["command": command], "cwd": "/fixture", "tool_use_id": "tool",
        ])
        let native = IngressFrame(pluginID: "codex", context: ["TMUX_PANE": "%1", "CTRLX_NATIVE_PERMISSION": "1", "CTRLX_PERMISSION_REQUEST_ID": token], payload: payload)
        let event = try #require(await core.handleIngress(native))
        guard case let .awaitingPermission(permission, requestID) = event.state else { Issue.record("Missing permission")
            return
        }
        #expect(permission.isAutoApprovable)
        #expect(requestID.contains(token))
        #expect(await core.handleIngress(native)?.state?.openForm?.requestID == requestID)
        await core.deliverResponse(sessionID: "%1", requestID: requestID, .permission(decision: .allow, appliedSuggestionID: nil))
        await core.deliverResponse(sessionID: "%1", requestID: requestID, .permission(decision: .allow, appliedSuggestionID: nil))
        #expect(await host.allSentKeys.isEmpty)
        #expect(await host.sentText.isEmpty)
    }

    @Test("Fresh native fallthrough retains a one-shot manual response; automatic allow retires keys", arguments: [false, true])
    func nativeManualFallback(allowed: Bool) async throws {
        let (core, host) = try await makeCore()
        let id = UUID().uuidString
        let raw = Data(#"{"hook_event_name":"PermissionRequest","session_id":"native","cwd":"/fixture","tool_name":"Bash","tool_input":{"command":"echo ok"}}"#.utf8)
        let event = try #require(await core.handleIngress(.init(pluginID: "codex", context: ["TMUX_PANE": "%1", "CTRLX_NATIVE_PERMISSION": "1", "CTRLX_PERMISSION_REQUEST_ID": id], payload: raw)))
        let request = try #require(event.state?.openForm?.requestID)
        await core.finishNativePermission(requestID: request, autoApproved: allowed)
        await core.deliverResponse(sessionID: "%1", requestID: request, .permission(decision: .allow, appliedSuggestionID: nil))
        await core.deliverResponse(sessionID: "%1", requestID: request, .permission(decision: .allow, appliedSuggestionID: nil))
        #expect(await host.allSentKeys == (allowed ? [] : [.text("1")]))
        await core.shutdown()
    }

    // MARK: - Subagent event filtering

    @Test("a subagent hook event (agent_id set) is dropped, except PermissionRequest")
    func subagentEventsDropped() async throws {
        let (core, _) = try await makeCore()

        // Codex's bridge forwards SubagentStart/SubagentStop. A trailing
        // SubagentStop carries an agent_id and maps to isWorking=true; if applied it
        // would flip the just-stopped main session back to "Working". The legacy
        // shared HookServerService dropped these for every agent — so must we.
        let subagentStop = """
        {
            "hook_event_name": "SubagentStop",
            "session_id": "sess-1",
            "agent_id": "sub-123"
        }
        """
        #expect(await core.handleIngress(frame(subagentStop)) == nil)

        // A subagent's permission prompt still needs a user response — NOT dropped.
        let subagentPermission = """
        {
            "hook_event_name": "PermissionRequest",
            "session_id": "sess-1",
            "agent_id": "sub-123",
            "cwd": "/Users/test/MyProject",
            "tool_name": "Bash",
            "tool_input": { "command": "ls", "description": "list" }
        }
        """
        #expect(await core.handleIngress(frame(subagentPermission)) != nil)

        // A main-agent Stop (no agent_id) is processed normally → not working.
        let mainStop = """
        {
            "hook_event_name": "Stop",
            "session_id": "sess-1"
        }
        """
        let event = try #require(await core.handleIngress(frame(mainStop)))
        #expect(event.state == .doneWorking(summary: nil))
    }

    @Test("a top-level SubagentStop without agent_id never flips the session to working")
    func topLevelSubagentStopDoesNotWork() async throws {
        let (core, _) = try await makeCore()

        // Defense-in-depth for the case the agent_id drop can't see: a SubagentStop
        // with no agent_id. The .subagentStart/.subagentStop cases map to
        // isWorking=nil, so the event carries no state change and the translator
        // drops it — it can never flip the main session back to "Working".
        let subagentStop = """
        {
            "hook_event_name": "SubagentStop",
            "session_id": "sess-1"
        }
        """
        #expect(await core.handleIngress(frame(subagentStop)) == nil)
    }

    // MARK: - Plain permission request

    @Test("plain permissionRequest opens a .permission form and needs attention")
    func plainPermission() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "PermissionRequest",
            "session_id": "sess-1",
            "cwd": "/Users/test/MyProject",
            "tool_name": "Bash",
            "tool_input": { "command": "rm -rf build", "description": "clean" }
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))

        #expect(event.sessionID == "sess-1")
        // A permission request awaits the user (needsAttention derives true).
        #expect(event.state?.needsAttention == true)
        #expect(event.state?.isActiveWorking == false)
        #expect(event.tmuxPane == "%1")
        #expect(event.projectPath == "/Users/test/MyProject")

        let form = try #require(event.state?.openForm)
        guard case let .permission(permission) = form.request else {
            Issue.record("expected .permission, got \(form.request)")
            return
        }
        #expect(permission.title == "Bash")
        #expect(permission.description == "rm -rf build")
        #expect(permission.allowsCustomInstructions == true)
        #expect(permission.isAutoApprovable == false)
        // requestID is `<session>:<event>:<occurrenceID>` — the core mints a fresh
        // occurrenceID per ingress frame, so repeated same-type forms stay unique.
        #expect(form.requestID.hasPrefix("sess-1:PermissionRequest") == true)
    }

    @Test("two same-type forms in one session get distinct requestIDs (no timestamp collision)")
    func repeatedFormsGetDistinctRequestIDs() async throws {
        let (core, _) = try await makeCore()
        // Two AskUserQuestion forms, byte-identical payloads and NO timestamp —
        // exactly the production shape (Codex hooks carry no timestamp/sequence).
        // Before the per-occurrence id, both collapsed to the constant
        // "sess-q:PermissionRequest:" and iOS restored the first form's persisted
        // "All questions answered" state onto the brand-new second question.
        // Mirrors `ClaudeCodeTranslatorTests.repeatedFormsGetDistinctRequestIDs` so
        // the two cores' requestID schemes can't silently drift.
        let json = """
        {
            "hook_event_name": "PermissionRequest",
            "session_id": "sess-q",
            "tool_name": "AskUserQuestion",
            "tool_input": {
                "questions": [
                    {
                        "question": "Pick a fruit",
                        "header": "Fruit",
                        "options": [ {"label": "Apple", "description": ""} ],
                        "multiSelect": false
                    }
                ]
            }
        }
        """
        let first = try #require(await core.handleIngress(frame(json))?.state?.openForm?.requestID)
        let second = try #require(await core.handleIngress(frame(json))?.state?.openForm?.requestID)

        #expect(first != second)
        // Both still carry the readable `session:event` prefix for debuggability.
        #expect(first.hasPrefix("sess-q:PermissionRequest:"))
        #expect(second.hasPrefix("sess-q:PermissionRequest:"))
    }

    @Test("permissionRequest maps permission_suggestions to chips")
    func permissionSuggestions() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "PermissionRequest",
            "session_id": "sess-s",
            "tool_name": "Bash",
            "tool_input": { "command": "git status", "description": "status" },
            "permission_suggestions": [
                {
                    "type": "addRules",
                    "destination": "session",
                    "behavior": "allow",
                    "rules": [ { "toolName": "Bash", "ruleContent": "git status" } ]
                }
            ]
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        guard case let .permission(permission)? = event.state?.openForm?.request else {
            Issue.record("expected .permission")
            return
        }
        #expect(permission.suggestions.count == 1)
        #expect(permission.suggestions.first?.id == "suggestion-0")
        #expect(permission.suggestions.first?.label == "Allow for this session")
        #expect(permission.suggestions.first?.detail == "Bash git status")
    }

    // MARK: - AskUserQuestion

    @Test("permissionRequest + AskUserQuestion opens an .askUserQuestion form")
    func askUserQuestion() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "PermissionRequest",
            "session_id": "sess-aq",
            "tool_name": "AskUserQuestion",
            "tool_input": {
                "questions": [
                    {
                        "question": "What is your favorite fruit?",
                        "header": "Fruit",
                        "options": [
                            {"label": "Apple", "description": "Crisp"},
                            {"label": "Banana", "description": "Soft"}
                        ],
                        "multiSelect": false
                    }
                ]
            }
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        #expect(event.state?.needsAttention == true)

        let form = try #require(event.state?.openForm)
        guard case let .askUserQuestion(aq) = form.request else {
            Issue.record("expected .askUserQuestion, got \(form.request)")
            return
        }
        #expect(aq.questions.count == 1)
        let question = try #require(aq.questions.first)
        #expect(question.id == "q0")
        #expect(question.question == "What is your favorite fruit?")
        #expect(question.header == "Fruit")
        #expect(question.multiSelect == false)
        #expect(question.allowsFreeText == true)
        #expect(question.options.map(\.id) == ["q0-o0", "q0-o1"])
        #expect(question.options.map(\.label) == ["Apple", "Banana"])
    }

    @Test("AskUserQuestion notification copy is Codex-flavored")
    func askUserQuestionNotification() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "PermissionRequest",
            "session_id": "sess-aq2",
            "tool_name": "AskUserQuestion",
            "tool_input": {
                "questions": [
                    {
                        "question": "Pick one",
                        "header": "Pick",
                        "options": [ {"label": "A", "description": ""} ],
                        "multiSelect": false
                    }
                ]
            }
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        let notification = try #require(event.notification)
        // agent: .codex → "Codex wants answers" (not "Claude wants answers").
        #expect(notification.title == "Codex wants answers")
        #expect(notification.body.contains("Pick one"))
    }

    // MARK: - ExitPlanMode

    @Test("permissionRequest + ExitPlanMode opens an .approvePlan form")
    func exitPlanMode() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "PermissionRequest",
            "session_id": "sess-plan",
            "tool_name": "ExitPlanMode",
            "tool_input": { "plan": "# My Plan\\n1. Do the thing" }
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        let form = try #require(event.state?.openForm)
        guard case let .approvePlan(plan) = form.request else {
            Issue.record("expected .approvePlan, got \(form.request)")
            return
        }
        #expect(plan.plan == "# My Plan\n1. Do the thing")
        #expect(plan.allowsEdit == false)
        #expect(plan.title == "Plan Approval")
    }

    // MARK: - Stop

    @Test("stop leaves the loop and is doneWorking with the assistant message as summary")
    func stop() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "Stop",
            "session_id": "sess-stop",
            "last_assistant_message": "All done with the refactor."
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        #expect(event.state == .doneWorking(summary: "All done with the refactor."))
        #expect(event.state?.needsAttention == true)
        #expect(event.state?.isActiveWorking == false)

        let notification = try #require(event.notification)
        #expect(notification.body.contains("All done with the refactor."))
    }

    @Test("A Codex Stop without reply text attributes the alert without supplying a result", arguments: ["", nil] as [String?])
    func stopWithoutReply(reply: String?) async throws {
        let (core, _) = try await makeCore()
        let encodedReply = try String(decoding: JSONEncoder().encode(reply), as: UTF8.self)
        let json = """
        {
            "hook_event_name": "Stop",
            "session_id": "sess-stop",
            "turn_id": "turn-1",
            "transcript_path": "/fixture/native.jsonl",
            "last_assistant_message": \(encodedReply)
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        #expect(event.state == .doneWorking(summary: reply))
        #expect(event.notification != nil)
        #expect(event.workflow == nil)
        #expect(event.completionTurn == .init(nativeTurnID: "turn-1", transcriptPath: "/fixture/native.jsonl"))
    }

    // MARK: - SessionStart

    @Test("sessionStart initializes idle state without a notification", arguments: ["startup", "resume", "clear"])
    func sessionStart(source: String) async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "SessionStart",
            "session_id": "sess-start",
            "source": "\(source)"
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        // Initialization still reaches the Host, but produces no alert or form.
        #expect(event.state == .idle)
        #expect(event.state?.needsAttention == false)
        #expect(event.state?.openForm == nil)

        #expect(event.notification == nil)
        #expect(event.sessionID == "sess-start")
        #expect(event.tmuxPane == "%1")
    }

    @Test("Post-compaction SessionStart keeps the current turn state")
    func sessionStartAfterCompaction() async throws {
        let (core, _) = try await makeCore()
        let event = try #require(await core.handleIngress(frame("""
        {"hook_event_name":"SessionStart","session_id":"sess-start","source":"compact"}
        """)))
        #expect(event.conversationStarted == true)
        #expect(event.sessionID == "sess-start")
        #expect(event.tmuxPane == "%1")
        #expect(event.state == nil)
        #expect(event.notification == nil)
    }

    // MARK: - PostToolUse Write markdown

    @Test("PostToolUse Write of a .md path emits openFileSuggestion")
    func markdownWriteSuggestion() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "PostToolUse",
            "session_id": "sess-md",
            "cwd": "/Users/test/MyProject",
            "tool_name": "Write",
            "tool_input": { "file_path": "/tmp/notes/summary.md", "content": "hi" }
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        let action = try #require(event.appActions.first)
        guard case let .openFileSuggestion(sessionID, path, displayName, isPlan, projectDir) = action else {
            Issue.record("expected .openFileSuggestion, got \(action)")
            return
        }
        // appAction is keyed by PANE (so the app resolves a session name), not the agent session id.
        #expect(sessionID == "%1")
        #expect(path == "/tmp/notes/summary.md")
        #expect(displayName == "summary.md")
        #expect(isPlan == false)
        // The project dir (here the payload cwd) rides the action so the opened
        // tab roots at the project, not the file's immediate folder.
        #expect(projectDir == "/Users/test/MyProject")
    }

    @Test("PostToolUse Write of a plan file marks isPlan true")
    func markdownPlanSuggestion() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "PostToolUse",
            "session_id": "sess-plan-md",
            "cwd": "/Users/test/MyProject",
            "tool_name": "Write",
            "tool_input": { "file_path": "/tmp/plans/plan-xyz.md", "content": "steps" }
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        let action = try #require(event.appActions.first)
        guard case let .openFileSuggestion(_, _, _, isPlan, _) = action else {
            Issue.record("expected .openFileSuggestion")
            return
        }
        #expect(isPlan == true)
    }

    @Test("PostToolUse Write of a non-markdown path keeps working but no app action")
    func nonMarkdownWriteNoAction() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "PostToolUse",
            "session_id": "sess-code",
            "tool_name": "Write",
            "tool_input": { "file_path": "/tmp/main.swift", "content": "code" }
        }
        """
        // postToolUse has working == true, so it is NOT dropped, but it carries
        // no app action.
        let event = try #require(await core.handleIngress(frame(json)))
        #expect(event.appActions.isEmpty)
        #expect(event.state == .working)
    }

    // MARK: - UserPromptSubmit

    @Test("userPromptSubmit dismisses file suggestions")
    func userPromptSubmit() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "UserPromptSubmit",
            "session_id": "sess-ups",
            "prompt": "do the thing"
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        let action = try #require(event.appActions.first)
        guard case let .dismissFileSuggestions(sessionID) = action else {
            Issue.record("expected .dismissFileSuggestions, got \(action)")
            return
        }
        #expect(sessionID == "%1") // appAction keyed by pane
        #expect(event.state == .working)
    }

    // MARK: - SessionEnd

    @Test("sessionEnd with prompt_input_exit signals end; closePaneEligible follows pref (default off)")
    func sessionEndDefaultPref() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "SessionEnd",
            "session_id": "sess-end",
            "reason": "prompt_input_exit"
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        let action = try #require(event.appActions.first)
        guard case let .sessionEnded(sessionID, closePaneEligible) = action else {
            Issue.record("expected .sessionEnded, got \(action)")
            return
        }
        #expect(sessionID == "%1")
        // default pref (off) → not eligible even on clean exit
        #expect(closePaneEligible == false)
        // SessionEnd carries no state opinion (working=false → nil).
        #expect(event.state == nil)
    }

    // MARK: - SessionEnd × closePaneOnSessionEnd pref

    private func makeCore(closePaneOnSessionEnd: Bool) async throws -> (CodexPluginCore, MockPluginHost) {
        let host = MockPluginHost()
        let correlationRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-cx-corr-pref-\(UUID().uuidString)")
        let core = CodexPluginCore(correlation: CodexSessionCorrelation(root: correlationRoot))
        let settingsData = try JSONEncoder().encode(
            CodexSettings(closePaneOnSessionEnd: closePaneOnSessionEnd)
        )
        let env = PluginEnv(
            pluginRoot: URL(fileURLWithPath: NSTemporaryDirectory()),
            stateDir: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("ctrlx-cx-test-pref-\(UUID().uuidString)"),
            appVersion: "1.0",
            settings: settingsData,
            marketplaceSource: URL(fileURLWithPath: "/")
        )
        try await core.initialize(env, host: host)
        return (core, host)
    }

    @Test("clean prompt-exit + closePaneOnSessionEnd:true → closePaneEligible true")
    func sessionEndClosePrefOnCleanExit() async throws {
        let (core, _) = try await makeCore(closePaneOnSessionEnd: true)
        let json = """
        {
            "hook_event_name": "SessionEnd",
            "session_id": "sess-pref-on",
            "reason": "prompt_input_exit"
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        let action = try #require(event.appActions.first)
        guard case let .sessionEnded(_, closePaneEligible) = action else {
            Issue.record("expected .sessionEnded, got \(action)")
            return
        }
        // clean exit AND pref on → eligible
        #expect(closePaneEligible == true)
    }

    @Test("clean prompt-exit + closePaneOnSessionEnd:false → closePaneEligible false")
    func sessionEndClosePrefOffCleanExit() async throws {
        let (core, _) = try await makeCore(closePaneOnSessionEnd: false)
        let json = """
        {
            "hook_event_name": "SessionEnd",
            "session_id": "sess-pref-off",
            "reason": "prompt_input_exit"
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        let action = try #require(event.appActions.first)
        guard case let .sessionEnded(_, closePaneEligible) = action else {
            Issue.record("expected .sessionEnded, got \(action)")
            return
        }
        // pref off → not eligible even on clean exit
        #expect(closePaneEligible == false)
    }

    @Test("non-clean exit + closePaneOnSessionEnd:true → closePaneEligible false")
    func sessionEndClosePrefOnNonCleanExit() async throws {
        let (core, _) = try await makeCore(closePaneOnSessionEnd: true)
        let json = """
        {
            "hook_event_name": "SessionEnd",
            "session_id": "sess-pref-on-dirty",
            "reason": "user_quit"
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        let action = try #require(event.appActions.first)
        guard case let .sessionEnded(_, closePaneEligible) = action else {
            Issue.record("expected .sessionEnded, got \(action)")
            return
        }
        // non-clean exit → not eligible regardless of pref
        #expect(closePaneEligible == false)
    }

    // MARK: - Neutral / dropped events

    @Test("a neutral event (preToolUse) with working state is kept but form-less")
    func neutralPreToolUse() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "PreToolUse",
            "session_id": "sess-pre",
            "tool_name": "Read",
            "tool_input": { "file_path": "/tmp/x.txt" }
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        #expect(event.state == .working)
        #expect(event.state?.needsAttention == false)
        #expect(event.state?.openForm == nil)
        #expect(event.notification == nil)
        #expect(event.appActions.isEmpty)
    }

    @Test("permission_mode on a hook seeds the event's permissionMode (chip seed, issue #602)")
    func permissionModeSeededFromHook() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "PreToolUse",
            "session_id": "sess-mode",
            "tool_name": "Read",
            "tool_input": { "file_path": "/tmp/x.txt" },
            "permission_mode": "default"
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        #expect(event.permissionMode == "default")
    }

    @Test("an event without permission_mode leaves it nil (so it doesn't clobber a known mode)")
    func permissionModeAbsentLeavesNil() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "PreToolUse",
            "session_id": "sess-nomode",
            "tool_name": "Read",
            "tool_input": { "file_path": "/tmp/x.txt" }
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        #expect(event.permissionMode == nil)
    }

    @Test("PreCompact (neutral, no notification) is dropped")
    func preCompactDropped() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "PreCompact",
            "session_id": "sess-pc",
            "trigger": "auto"
        }
        """
        // preCompact has nil working, no attention/notification/form/appAction.
        let event = await core.handleIngress(frame(json))
        #expect(event == nil)
    }

    @Test("projectPath comes from the payload cwd (Codex has no project-dir env)")
    func projectPathFromCwd() async throws {
        let (core, _) = try await makeCore()
        let json = """
        {
            "hook_event_name": "Stop",
            "session_id": "sess-cwd",
            "cwd": "/Users/test/FromCwd",
            "last_assistant_message": "done"
        }
        """
        let event = try #require(await core.handleIngress(frame(json)))
        #expect(event.projectPath == "/Users/test/FromCwd")
    }

    @Test("unparseable payload is dropped and logged")
    func unparseableDropped() async throws {
        let (core, host) = try await makeCore()
        let event = await core.handleIngress(frame("{ not valid"))
        #expect(event == nil)
        let logs = await host.logLines
        #expect(logs.contains { $0.level == .warn })
    }

    // MARK: - Pane correlation (spec §12)

    @Test("sessionStart writes the pane↔session correlation, later events resolve by session id")
    func paneCorrelation() async throws {
        let (core, _) = try await makeCore()

        // SessionStart carries the pane → correlation persisted.
        let startJSON = """
        {
            "hook_event_name": "SessionStart",
            "session_id": "sess-corr",
            "cwd": "/Users/test/MyProject",
            "source": "startup"
        }
        """
        let startEvent = try #require(await core.handleIngress(frame(startJSON, pane: "%7")))
        #expect(startEvent.tmuxPane == "%7")

        // A later Stop with NO pane in context resolves the pane via the
        // correlation file written on session start.
        let stopJSON = """
        {
            "hook_event_name": "Stop",
            "session_id": "sess-corr",
            "last_assistant_message": "done"
        }
        """
        let stopFrame = IngressFrame(
            pluginID: CodexPluginCore.pluginID,
            context: [:], // no TMUX_PANE
            payload: Data(stopJSON.utf8)
        )
        let stopEvent = try #require(await core.handleIngress(stopFrame))
        #expect(stopEvent.tmuxPane == "%7")
    }
}
