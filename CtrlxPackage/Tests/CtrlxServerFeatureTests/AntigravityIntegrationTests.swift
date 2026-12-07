import AntigravityPluginCore
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

struct AntigravityIntegrationTests {
    @Test(arguments: ["PostToolUse", "PreInvocation", "Stop", "pendingStop"]) @MainActor
    func realSidecarQuestionsReachPaneAttentionAndRecoverAfterRestart(ending: String) async throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = """
        import importlib.machinery, importlib.util, json, sys
        def fresh():
            loader = importlib.machinery.SourceFileLoader('agy_fixture', sys.argv[1])
            spec = importlib.util.spec_from_loader(loader.name, loader)
            module = importlib.util.module_from_spec(spec)
            loader.exec_module(module)
            module.respond = lambda i, result: results.append(result)
            return module
        results = []
        module = fresh()
        payload = dict(conversationId='native', nativeTurnID='step-0', transcriptPath='/private/native.jsonl',
                       input='Fixture task', fullyIdle=sys.argv[2] != 'pendingStop', terminationReason='NO_TOOL_CALL', answer='Final',
                       toolCall=dict(id='question-1', name='ask_question', args=dict(questions=[dict(question='Which approach?')])))
        for sequence, hook in enumerate(('PreToolUse', 'Stop' if sys.argv[2] == 'pendingStop' else sys.argv[2]), start=10):
            if hook != 'PreToolUse' and sys.argv[2] != 'PostToolUse':
                module = fresh()  # PostToolUse was lost while the sidecar restarted.
                assert not module.QUESTIONS
                module.settled_stop = lambda p: True
            module.handle_translate_event(1, dict(context={'TMUX_PANE':'%7','CTRLX_INGRESS_ACK':'1','CTRLX_WORKFLOW_VERSION':'1'},
                                                 payload=dict(payload, hookEventName=hook, sourceSequence=sequence)))
        print(json.dumps(results))
        """
        let output = try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            try await ProcessRunner.liveValue.run("/usr/bin/env", ["python3", "-c", script, repository.appendingPathComponent("plugins/antigravity/bin/sidecar").path, ending], nil, 10)
        }
        #expect(output.isSuccess)
        let events = try JSONDecoder().decode([PluginEvent].self, from: output.stdout)
        #expect(events.count == 2)
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
        } operation: {
            let tmux = TmuxService()
            let manager = MirrorWindowManager(
                settings: AppSettings(), tmuxService: tmux,
                paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                editorSessionManager: EditorSessionManager()
            )
            manager.applyState(pluginID: "antigravity", sessionID: "native", state: .working, tmuxPane: "%7", projectPath: nil)
            for (plugin, pane) in [("codex", "%8"), ("antigravity", "%9")] {
                manager.applyQuestions(.init(pluginID: plugin, sessionID: "unrelated", notification: .init(title: "Question", body: "Other?", isQuestion: true, questionID: "unrelated:question"), tmuxPane: pane))
            }
            let dispatcher = PluginEventDispatcher(onQuestions: { await manager.applyQuestions($0) })
            await dispatcher.dispatch(events[0])
            #expect(events[0].notification?.kind == .question)
            #expect(events[0].workflowBridgeVersion == 1)
            #expect(events[0].state == nil)
            #expect(manager.paneStates["%7"]?.agentSession?.pendingQuestionIDs == ["native:step-0:question-1"])
            #expect(manager.paneStates["%7"]?.displayedState == .waiting)
            await dispatcher.dispatch(events[1])
            #expect(manager.paneStates["%7"]?.agentSession?.hasPendingQuestions == (ending == "pendingStop"))
            #expect(manager.paneStates["%7"]?.displayedState == (ending == "pendingStop" ? .waiting : .working))
            for pane in ["%8", "%9"] {
                #expect(manager.paneStates[pane]?.agentSession?.pendingQuestionIDs == ["unrelated:question"])
            }
        }
    }

    @Test
    func nativeFlatInputSurvivesMetadataFilteringAndLocatesOriginalDelivery() async throws {
        let line = Data(#"{"step_index":12,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","created_at":"2026-12-01T09:27:26Z","content":"<USER_REQUEST>\nExact task\n</USER_REQUEST>\n<ADDITIONAL_METADATA>private</ADDITIONAL_METADATA>"}"#.utf8)
        var record = AgentWorkflowTranscriptRecord(turnMetadataOnly: true, retainSubmissionText: true)
        try record.append(line[...])
        var parser = AntigravityWorkflowTranscript(nativeTurnID: "step-12")
        #expect(try parser.submittedTurnID(in: record.finish()) == "step-12")
        #expect(try parser.submittedInput(in: record.finish()) == "Exact task")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try (line + Data([10])).write(to: file)
        let reader = try AgentWorkflowTranscriptFile(path: file.path, parser: parser)
        let proof = try #require(await reader.findSubmission(prompt: "Exact task", notBefore: Date(timeIntervalSince1970: 0), path: file.path))
        #expect(proof.turn.nativeTurnID == "step-12")
        #expect(proof.nativeStart?.timestamp == AgentTurnActivity.parseTimestamp("2026-12-01T09:27:26Z"))
    }

    @Test @MainActor
    func registryReservesBundledAntigravityIdentity() throws {
        let registry = PluginRegistry()
        let manifest = try #require(registry.manifests["antigravity"])
        #expect(manifest.processNames == ["agy"])
        #expect(manifest.displayName == "Antigravity CLI")
    }
}
