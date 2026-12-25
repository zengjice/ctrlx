import ConcurrencyExtras
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore
@testable import CtrlxServerFeature

private actor IntegrationPermissionSidecar: PluginCore {
    func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
        let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
        let conversation = payload?["conversationId"] as? String ?? "conversation"
        let sequence = payload?["sourceSequence"] as? UInt64
        return .init(
            pluginID: "antigravity",
            sessionID: conversation,
            state: .working,
            tmuxPane: frame.context["TMUX_PANE"],
            workflowBridgeVersion: 1,
            sourceSequence: sequence
        )
    }

    func initialize(_: PluginEnv, host _: any PluginHost) { }
    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
    func refreshProjects() { }
    func commandForLaunch(projectPath _: String) -> LaunchCommand? {
        nil
    }

    func install(configRoot _: String?) -> InstallResult {
        .alreadyInstalled
    }

    func uninstall(configRoot _: String?) { }
    func installStatus(configRoot _: String?) -> PluginInstallStatus {
        .notInstalled
    }

    func applySettings(_: Data) -> SettingsResult {
        .applied
    }

    func shutdown() { }
}

private extension AntigravityPluginCore {
    func attachIntegrationHost(_ host: any PluginHost) {
        self.host = host
    }
}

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

    @Test("Follow-up confirmation after YOLO auto-approve passes LivePluginHost and AgentConversationEvidence to publish a manual approval form and notification", .timeLimit(.minutes(1)))
    func followUpConfirmationReachesHostStateAndNotificationAfterYoloAutoApprove() async throws {
        let conversation = UUID().uuidString
        let callID = "call-seq-1"
        let agentProcess = PluginIngressPeer.Process(processID: 101, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        let hookProcess = PluginIngressPeer.Process(processID: 202, parentProcessID: 101, userID: 501, startSeconds: 200, startMicroseconds: 0)
        let observedPeer = try #require(PluginIngressPeer.capture(peerPID: 101, userID: 501, inspect: { $0 == 101 ? agentProcess : nil }))
        let hookPeer = try #require(PluginIngressPeer.capture(peerPID: 202, userID: 501, inspect: {
            $0 == 202 ? hookProcess : ($0 == 101 ? agentProcess : nil)
        }))

        let firstLines = [
            "Reason: Auto-review safety check",
            "Requesting permission for:",
            "   git status",
            "Run this command?",
            "> 1. Yes, run command",
            "2. Allow conversation",
            "3. Always allow",
            "4. No, cancel",
            "↑/↓ Navigate",
        ]
        let secondLines = [
            "Reason: Second manual confirmation",
            "Requesting permission for:",
            "   git push --force",
            "Run this command?",
            "> 1. Yes, run command",
            "2. Allow conversation",
            "3. Always allow",
            "4. No, cancel",
            "↑/↓ Navigate",
        ]
        let terminalLines = LockIsolated(firstLines)
        let generation = LockIsolated(0)
        let autoReview = LockIsolated(true)
        let permissionKeys = LockIsolated<[[PluginTmuxKey]]>([])
        let manualKeys = LockIsolated<[[PluginTmuxKey]]>([])
        let notifications = LockIsolated<[NotificationSpec]>([])
        let firstDispatched = AsyncStream<Void>.makeStream()
        let secondNotified = AsyncStream<NotificationSpec>.makeStream()
        defer {
            firstDispatched.continuation.finish()
            secondNotified.continuation.finish()
        }
        let logDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("agy-host-followup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: logDirectory) }
        try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in agentProcess.runtimeID }
            $0[AntigravityNativePermissionClient.self].isAutoReview = { _, _ in autoReview.value }
            $0[AntigravityNativePermissionClient.self].isSettled = { _ in false }
            $0[AntigravityNativePermissionClient.self].stepState = { _, _ in .pending(generation: generation.value, visiblePrompt: .matched) }
        } operation: {
            let manager = await MainActor.run { () -> MirrorWindowManager in
                let tmux = TmuxService()
                let manager = MirrorWindowManager(
                    settings: AppSettings(),
                    tmuxService: tmux,
                    paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                    editorSessionManager: EditorSessionManager()
                )
                manager.setPaneStatesForPreview([.init(
                    paneId: "%1",
                    sessionName: "work",
                    tmuxWindowId: "@1",
                    workspaceIdentity: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                )])
                _ = manager.reconcileDetectedAgentSessions(["%1": .init(path: "/fixture", pluginID: "antigravity", processIDs: ["101"])])
                manager.setYoloMode(enabled: true, for: "%1")
                return manager
            }
            let binding = try #require(await MainActor.run { manager.currentAgentBinding(forPane: "%1") })
            let core = AntigravityPluginCore(sidecar: IntegrationPermissionSidecar())
            let dispatcher = PluginEventDispatcher(
                onState: { plugin, session, state, pane, path, permissionMode in
                    await manager.applyState(pluginID: plugin, sessionID: session, state: state, tmuxPane: pane, projectPath: path, permissionMode: permissionMode)
                },
                onNotification: { _, _, notification, _ in
                    notifications.withValue { $0.append(notification) }
                    secondNotified.continuation.yield(notification)
                },
                onAutoApprove: { _, pane, requestID in
                    await core.autoApprovePermission(sessionID: pane, requestID: requestID)
                },
                isYoloModeEnabled: { pane in
                    await MainActor.run { manager.isYoloModeEnabled(for: pane) }
                },
                withCurrentEvent: { event, peer, recordSequence, operation in
                    guard let peer else { return false }
                    let context = await MainActor.run {
                        manager.acceptCurrentEvent(event, binding: binding, peer: peer, nativeConversationID: nil, recordSequence: recordSequence)
                    }
                    guard let context else { return false }
                    await AgentEventContext.$current.withValue(context) { await operation() }
                    return true
                }
            )
            let liveHost = LivePluginHost(
                pluginID: "antigravity",
                dispatcher: dispatcher,
                logSink: PluginLogSink(logFileURL: logDirectory.appendingPathComponent("antigravity.log")),
                onNativeFormKeys: { _, _, keys in
                    manualKeys.withValue { $0.append(keys) }
                    return .delivered
                },
                onPermissionKeys: { _, _, keys in
                    permissionKeys.withValue { $0.append(keys) }
                    return true
                },
                onAgentPanes: { _ in ["%1"] },
                captureObservedPeer: { _ in observedPeer },
                captureTerminal: { _ in terminalLines.value },
                captureOrigin: { pane in
                    await MainActor.run {
                        guard
                            let recorded = manager.recordedAgentBinding(forPane: pane),
                            recorded.pluginID == "antigravity",
                            let sessionID = manager.paneStates[pane]?.claudeSessionID else { return nil }
                        return PluginEventOrigin(
                            pluginID: "antigravity",
                            paneID: pane,
                            workspacePane: recorded.workspacePane,
                            conversationID: sessionID,
                            processID: recorded.processID,
                            runtimeID: recorded.runtimeID
                        )
                    }
                }
            )
            await core.attachIntegrationHost(liveHost)

            let prePayload: [String: Any] = [
                "hookEventName": "PreToolUse",
                "sourceSequence": UInt64(10),
                "conversationId": conversation,
                "nativeTurnID": "step-0",
                "artifactDirectoryPath": "/private/fixture/brain/\(conversation)",
                "stepIdx": 2,
                "toolCall": ["id": callID, "name": "run_command", "args": ["CommandLine": "git status"]],
            ]
            let preFrame = try IngressFrame(
                pluginID: "antigravity",
                context: ["TMUX_PANE": "%1"],
                payload: JSONSerialization.data(withJSONObject: prePayload)
            )
            let handledPre = await core.deferIngress(preFrame, emit: { event in
                await dispatcher.dispatch(event, ingressPeer: hookPeer)
                firstDispatched.continuation.yield()
            })
            #expect(handledPre)

            // Wait for Prompt #1 full dispatch (auto-approve + onState + notification suppression) before asserting or mutating state.
            var firstIterator = firstDispatched.stream.makeAsyncIterator()
            #expect(await firstIterator.next() != nil)
            #expect(permissionKeys.value == [[.enter]])
            #expect(await MainActor.run { manager.paneStates["%1"]?.agentSession?.state } == .working)
            #expect(notifications.value.isEmpty)

            // Advance the same tool call to a second confirmation (56 + 147).
            autoReview.setValue(false)
            terminalLines.setValue(secondLines)
            generation.setValue(1)

            // Wait for Prompt #2 notification (emitted after onState completes in PluginEventDispatcher).
            let expectedSecondID = "\(conversation):step-0:\(callID):1"
            var secondIterator = secondNotified.stream.makeAsyncIterator()
            let notification = try #require(await secondIterator.next())

            let secondState = await MainActor.run { manager.paneStates["%1"]?.agentSession?.state }
            guard case let .awaitingPermission(secondPermission, secondRequestID) = secondState else {
                Issue.record("Expected Host pane to enter manual awaitingPermission for follow-up confirmation")
                await core.shutdown()
                return
            }
            #expect(secondRequestID == expectedSecondID)
            #expect(secondPermission.isAutoApprovable == false)
            #expect(secondPermission.description.contains("git push --force"))
            #expect(notifications.value.count == 1)
            #expect(notification.kind == .approval)

            // Stale Prompt #1 requestID is rejected while Prompt #2 manual Deny succeeds.
            let firstRequestID = "\(conversation):step-0:\(callID)"
            #expect(await core.autoApprovePermission(sessionID: "%1", requestID: firstRequestID) == false)
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: secondRequestID, .permission(decision: .deny, appliedSuggestionID: nil))
            #expect(manualKeys.value == [[.down, .delay(50), .down, .delay(50), .down, .delay(50), .enter]])

            // Subsequent PostToolUse from hookPeer (sequence 11 > 10) must remain accepted and return pane to .working.
            let postPayload: [String: Any] = [
                "hookEventName": "PostToolUse",
                "sourceSequence": UInt64(11),
                "conversationId": conversation,
                "nativeTurnID": "step-0",
                "toolCall": ["id": callID, "name": "run_command"],
            ]
            let postFrame = try IngressFrame(
                pluginID: "antigravity",
                context: ["TMUX_PANE": "%1"],
                payload: JSONSerialization.data(withJSONObject: postPayload)
            )
            let handledPost = await core.deferIngress(postFrame, emit: { event in
                await dispatcher.dispatch(event, ingressPeer: hookPeer)
            })
            #expect(handledPost)
            #expect(await MainActor.run { manager.paneStates["%1"]?.agentSession?.state } == .working)
            await core.shutdown()
        }
    }
}
