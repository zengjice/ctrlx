import CtrlxLoopbackTestSupport
import ConcurrencyExtras
import CryptoKit
import CSQLite
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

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

    private static func agyRecordBoundary(_ record: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes])
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        var boundary: [String: Any] = ["digest": digest]
        if let step = record["step_index"] {
            boundary["step"] = step
        }
        if let type = record["type"] {
            boundary["type"] = type
        }
        if let source = record["source"] {
            boundary["source"] = source
        }
        return boundary
    }

    private static func writeAgySummary(
        dbURL: URL,
        conversationID: String,
        status: String,
        notFullyIdle: Int32,
        stepCount: Int32,
        modified: String
    ) throws {
        var db: OpaquePointer?
        guard sqlite3_open(dbURL.path, &db) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw AgentWorkflowError("Could not open fixture summary database.")
        }
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE IF NOT EXISTS conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            status TEXT,
            not_fully_idle INTEGER,
            step_count INTEGER,
            last_modified_time TEXT
        );
        INSERT OR REPLACE INTO conversation_summaries (conversation_id, status, not_fully_idle, step_count, last_modified_time)
        VALUES ('\(conversationID)', '\(status)', \(notFullyIdle), \(stepCount), '\(modified)');
        """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw AgentWorkflowError("Could not update fixture summary database.")
        }
    }

    private static func writeAgyJSONL(_ rows: [[String: Any]], to url: URL) throws {
        var bytes = Data()
        for row in rows {
            bytes.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes]))
            bytes.append(10)
        }
        try bytes.write(to: url, options: .atomic)
    }

    @Test(
        "Queued manual input during an Antigravity step preserves Turn 1 handoff without clobbering Turn 2 live state",
        .timeLimit(.minutes(1)),
        arguments: [AgentWorkflowNode.Completion.explicit, .replyEnded]
    )
    func queuedManualInputDuringAntigravityStepHandsOffTurnOneWithoutClobberingLiveState(
        completion: AgentWorkflowNode.Completion
    ) async throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let pluginRoot = repository.appendingPathComponent("plugins/antigravity")
        let manifest = try PluginManifest.load(fromPluginRoot: pluginRoot)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-wf-queued-\(UUID())")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let stateDir = tempDir.appendingPathComponent("state")
        let logDir = tempDir.appendingPathComponent("logs")
        let conversationID = UUID().uuidString
        let agyBase = tempDir.appendingPathComponent("antigravity-cli")
        let artifactDir = agyBase.appendingPathComponent("brain/\(conversationID)")
        let transcriptDir = artifactDir.appendingPathComponent(".system_generated/logs")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: transcriptDir, withIntermediateDirectories: true)
        let transcriptURL = transcriptDir.appendingPathComponent("transcript.jsonl")
        let summaryDBURL = agyBase.appendingPathComponent("conversation_summaries.db")

        let hostID = UUID()
        let agentProcess = PluginIngressPeer.Process(processID: 301, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        func hookPeer(pid: Int32, startSeconds: UInt64) throws -> PluginIngressPeer {
            let hook = PluginIngressPeer.Process(processID: pid, parentProcessID: 301, userID: 501, startSeconds: startSeconds, startMicroseconds: 0)
            return try #require(PluginIngressPeer.capture(peerPID: pid, userID: 501) {
                $0 == pid ? hook : ($0 == 301 ? agentProcess : nil)
            })
        }

        let workspacePane = WorkspacePaneIdentity(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let store = AgentWorkflowStore(fileURL: tempDir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agent = try #require(await store.reconcile([.init(
            pluginID: "antigravity",
            processID: 301,
            processRuntimeID: agentProcess.runtimeID,
            workspacePane: workspacePane,
            paneID: "%1",
            conversationID: conversationID,
            displayName: "ctrlx · account dev",
            workingDirectory: "/fixture",
            capabilities: .init(maximumInputBytes: 262_144, mediaTypes: []),
            readiness: .ready
        )]).first)
        let step1 = AgentWorkflowNode(name: "Reproduce", agentInstanceID: agent.id, completion: completion)
        let step2 = AgentWorkflowNode(name: "Fix and retest", agentInstanceID: agent.id, completion: .replyEnded)
        let draft = AgentWorkflowDefinition(
            name: "Bugfix",
            hostID: hostID,
            nodes: [step1, step2],
            edges: [.init(source: step1.id, target: step2.id)],
            entryNodeID: step1.id,
            initialInput: .init(text: "Initial task")
        )
        let definition = try await store.saveDefinition(draft, expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: Date(),
            authorizationExpiresAt: Date().addingTimeInterval(3600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let invocation = try await store.update(runID: run.id) { execution in
            let next = try execution.prepareInvocation(nodeID: step1.id, now: Date())
            try execution.beginWriting(invocationID: next.id, instance: agent, now: Date())
            try execution.didWrite(invocationID: next.id)
        }.invocations[0]
        let submittedPrompt = invocation.submissionText(pluginID: "antigravity")

        let layout = PluginRootLayout(
            pluginRoot: pluginRoot,
            stateDir: stateDir,
            logDir: logDir,
            ingressSocketPath: stateDir.appendingPathComponent("ingress.sock").path,
            appVersion: "3.1.56"
        )
        let supervisor = SidecarSupervisor(manifest: manifest, layout: layout)
        let sidecarCore = SidecarPluginCore(manifest: manifest, layout: layout, supervisor: supervisor)
        let antigravityCore = AntigravityPluginCore(sidecar: sidecarCore, pluginVersion: manifest.version)
        try await antigravityCore.initialize(
            PluginEnv(pluginRoot: pluginRoot, stateDir: stateDir, appVersion: "3.1.56", settings: Data("{}".utf8), marketplaceSource: pluginRoot, otlpReceiverEndpoint: nil),
            host: MockPluginHost()
        )
        defer { Task { await antigravityCore.shutdown() } }

        let notifications = LockIsolated<[NotificationSpec]>([])
        let writes = LockIsolated<[AgentWorkflowInvocation]>([])
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in agentProcess.runtimeID }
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
                    workspaceIdentity: workspacePane
                )])
                _ = manager.reconcileDetectedAgentSessions(["%1": .init(path: "/fixture", pluginID: "antigravity", processIDs: ["301"])])
                return manager
            }
            let liveReadiness: @Sendable () async -> AgentWorkflowReadiness = {
                await MainActor.run {
                    manager.paneStates["%1"]?.agentSession?.state.isActiveWorking == true ? .busy : .ready
                }
            }
            let runner = AgentWorkflowRunner(
                store: store,
                transport: .init(inspect: { instance in
                    var current = instance
                    current.readiness = await liveReadiness()
                    return current
                }, prepare: { _, _ in }, write: { invocation, _ in
                    writes.withValue { $0.append(invocation) }
                }),
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            let monitor = AgentWorkflowCompletionMonitor(
                store: store,
                runner: runner,
                inspect: { $0 },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            let router = AgentWorkflowEventRouter(
                store: store,
                runner: runner,
                inspect: { $0 },
                provider: { _ in antigravityCore },
                onVerified: { context in
                    await monitor.verify(context, provider: antigravityCore)
                },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            let service = AgentWorkflowService(
                store: store,
                scan: { _ in
                    var observed = AgentWorkflowObservation(agent)
                    observed.readiness = await liveReadiness()
                    return [observed]
                },
                schedule: { await runner.schedule(runID: $0) },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            defer {
                Task {
                    await service.shutdown()
                    await router.shutdown()
                    await monitor.shutdown()
                    await runner.shutdown()
                }
            }
            let binding = try #require(await MainActor.run { manager.currentAgentBinding(forPane: "%1") })
            let dispatcher = PluginEventDispatcher(
                onState: { plugin, session, state, pane, path, permissionMode in
                    await manager.applyState(pluginID: plugin, sessionID: session, state: state, tmuxPane: pane, projectPath: path, permissionMode: permissionMode)
                },
                onNotification: { _, _, notification, _ in
                    notifications.withValue { $0.append(notification) }
                },
                onWorkflow: { event, peer in
                    do {
                        if let context = try await router.receive(event, peer: peer) {
                            await monitor.verify(context, provider: antigravityCore)
                        }
                    } catch {
                        Issue.record(Comment(rawValue: error.localizedDescription))
                    }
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

            func sendFrame(_ payload: [String: Any], peer: PluginIngressPeer) async throws {
                let frame = try IngressFrame(
                    pluginID: "antigravity",
                    context: ["TMUX_PANE": "%1", "CTRLX_INGRESS_ACK": "1", "CTRLX_WORKFLOW_VERSION": "1"],
                    payload: JSONSerialization.data(withJSONObject: payload)
                )
                let deferred = await PluginIngressPeer.$current.withValue(peer) {
                    await antigravityCore.deferIngress(frame, emit: { event in
                        await dispatcher.dispatch(event, ingressPeer: peer)
                    })
                }
                if !deferred {
                    if let event = await PluginIngressPeer.$current.withValue(peer, operation: {
                        await antigravityCore.handleIngress(frame)
                    }) {
                        await dispatcher.dispatch(event, ingressPeer: peer)
                    }
                }
            }

            // 1. Turn 1 starts (step-0) and is accepted by Workflow.
            let user1: [String: Any] = [
                "step_index": 0,
                "type": "USER_INPUT",
                "source": "USER_EXPLICIT",
                "created_at": "2026-12-26T03:04:40Z",
                "content": "<USER_REQUEST>\n\(submittedPrompt)\n</USER_REQUEST>",
            ]
            try Self.writeAgyJSONL([user1], to: transcriptURL)
            try Self.writeAgySummary(dbURL: summaryDBURL, conversationID: conversationID, status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: 1, stepCount: 1, modified: "2026-12-26T03:04:40Z")
            try await sendFrame([
                "hookEventName": "PreInvocation",
                "sourceSequence": UInt64(10),
                "conversationId": conversationID,
                "nativeTurnID": "step-0",
                "transcriptPath": transcriptURL.path,
                "artifactDirectoryPath": artifactDir.path,
                "input": submittedPrompt,
                "nativeSubmittedAt": "2026-12-26T03:04:40Z",
            ], peer: try hookPeer(pid: 401, startSeconds: 200))
            try await router.requireVerifiedSubmission(invocation.id)
            #expect(try await store.snapshot().runs[0].invocations[0].status == .running)

            if completion == .explicit {
                let agentService = AgentWorkflowAgentService(
                    store: store,
                    inspect: { $0 },
                    synchronizeEvents: { try await router.requireVerifiedSubmission($0) },
                    provider: { _ in antigravityCore }
                )
                let response = await agentService.handle(
                    JSONRPCRequest(id: "complete", method: "workflow.completeStep", params: ["invocationId": .string(invocation.id.uuidString)]),
                    peer: try hookPeer(pid: 402, startSeconds: 205)
                )
                #expect(response.ok)
                #expect(try await store.snapshot().runs[0].invocations[0].stepTurn?.completionRequested == true)
            }

            // 2. Turn 1 finishes (step-1) and fires Stop while summary is still RUNNING (waiting for hooks).
            let reply1: [String: Any] = [
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "source": "MODEL",
                "status": "DONE",
                "created_at": "2026-12-26T03:06:08Z",
                "content": "Turn 1 report",
            ]
            try Self.writeAgyJSONL([user1, reply1], to: transcriptURL)
            try Self.writeAgySummary(dbURL: summaryDBURL, conversationID: conversationID, status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: 1, stepCount: 2, modified: "2026-12-26T03:06:08Z")
            try await sendFrame([
                "hookEventName": "Stop",
                "sourceSequence": UInt64(20),
                "conversationId": conversationID,
                "nativeTurnID": "step-0",
                "transcriptPath": transcriptURL.path,
                "artifactDirectoryPath": artifactDir.path,
                "fullyIdle": true,
                "terminationReason": "NO_TOOL_CALL",
                "input": submittedPrompt,
                "answer": "Turn 1 report",
                "nativeTranscriptTail": try Self.agyRecordBoundary(reply1),
            ], peer: try hookPeer(pid: 403, startSeconds: 210))

            // 3. Queued manual input immediately starts Turn 2 (step-2) before summary ever goes IDLE.
            let user2: [String: Any] = [
                "step_index": 2,
                "type": "USER_INPUT",
                "source": "USER_EXPLICIT",
                "created_at": "2026-12-26T03:06:09Z",
                "content": "<USER_REQUEST>\nManual follow-up\n</USER_REQUEST>",
            ]
            try Self.writeAgyJSONL([user1, reply1, user2], to: transcriptURL)
            try Self.writeAgySummary(dbURL: summaryDBURL, conversationID: conversationID, status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: 1, stepCount: 3, modified: "2026-12-26T03:06:09Z")
            try await sendFrame([
                "hookEventName": "PreInvocation",
                "sourceSequence": UInt64(21),
                "conversationId": conversationID,
                "nativeTurnID": "step-2",
                "transcriptPath": transcriptURL.path,
                "artifactDirectoryPath": artifactDir.path,
                "input": "Manual follow-up",
                "nativeSubmittedAt": "2026-12-26T03:06:09Z",
            ], peer: try hookPeer(pid: 404, startSeconds: 211))

            // 4. Wait for Step 1 to verify and prepare Step 2 while Turn 2 is still RUNNING.
            for _ in 0..<60 {
                let currentRun = try await store.snapshot().runs[0]
                if currentRun.invocations[0].status == .succeeded, currentRun.issue != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            let waitingRun = try await store.snapshot().runs[0]
            #expect(waitingRun.status == .running)
            #expect(waitingRun.issue?.contains("Waiting for Agent") == true)
            #expect(waitingRun.issue?.contains("still working") == true)
            #expect(waitingRun.invocations[0].status == .succeeded)
            #expect(waitingRun.invocations[0].result?.text == "Turn 1 report")
            try #require(waitingRun.invocations.count == 2)
            #expect(waitingRun.invocations[1].nodeID == step2.id)
            #expect(waitingRun.invocations[1].status == .pending)
            #expect(writes.value.isEmpty)
            // Live pane must remain .working for Turn 2 with no spurious doneWorking notification.
            #expect(await MainActor.run { manager.paneStates["%1"]?.agentSession?.state } == .working)
            #expect(notifications.value.isEmpty)

            // 5. Turn 2 finishes answering the user's manual input (also verified with a 3 MiB GENERIC tool record for R4);
            // pane returns to idle and Step 2 hands off automatically using only Turn 1's verified result.
            let largeToolOutput: [String: Any] = [
                "step_index": 3,
                "type": "GENERIC",
                "created_at": "2026-12-26T03:06:15Z",
                "content": String(repeating: "x", count: 3 * 1024 * 1024),
            ]
            let reply2: [String: Any] = [
                "step_index": 4,
                "type": "PLANNER_RESPONSE",
                "source": "MODEL",
                "status": "DONE",
                "created_at": "2026-12-26T03:06:20Z",
                "content": "Manual answer",
            ]
            let turn2Rows: [[String: Any]] = completion == .explicit
                ? [user1, reply1, user2, largeToolOutput, reply2]
                : [user1, reply1, user2, [
                    "step_index": 3,
                    "type": "PLANNER_RESPONSE",
                    "source": "MODEL",
                    "status": "DONE",
                    "created_at": "2026-12-26T03:06:20Z",
                    "content": "Manual answer",
                ]]
            let finalTailRow = try #require(turn2Rows.last)
            try Self.writeAgyJSONL(turn2Rows, to: transcriptURL)
            try Self.writeAgySummary(
                dbURL: summaryDBURL,
                conversationID: conversationID,
                status: "CASCADE_RUN_STATUS_IDLE",
                notFullyIdle: 0,
                stepCount: Int32(turn2Rows.count),
                modified: "2026-12-26T03:06:20Z"
            )
            try await sendFrame([
                "hookEventName": "Stop",
                "sourceSequence": UInt64(30),
                "conversationId": conversationID,
                "nativeTurnID": "step-2",
                "transcriptPath": transcriptURL.path,
                "artifactDirectoryPath": artifactDir.path,
                "fullyIdle": true,
                "terminationReason": "NO_TOOL_CALL",
                "input": "Manual follow-up",
                "answer": "Manual answer",
                "nativeTranscriptTail": try Self.agyRecordBoundary(finalTailRow),
            ], peer: try hookPeer(pid: 405, startSeconds: 220))

            for _ in 0..<60 {
                if await MainActor.run(body: { manager.paneStates["%1"]?.agentSession?.state }) != .working {
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(await MainActor.run { manager.paneStates["%1"]?.agentSession?.state.isActiveWorking } == false)
            try await service.checkActiveRuns()
            for _ in 0..<60 {
                if !writes.value.isEmpty {
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            try await service.checkActiveRuns()
            try await Task.sleep(for: .milliseconds(50))
            try #require(writes.value.count == 1)
            #expect(writes.value[0].nodeID == step2.id)
            #expect(writes.value[0].delivery.input.text.contains("Turn 1 report"))
            #expect(!writes.value[0].delivery.input.text.contains("Manual answer"))
            let handedOffRun = try await store.snapshot().runs[0]
            #expect(handedOffRun.status == .running)
            #expect(handedOffRun.issue == nil)
            #expect(handedOffRun.invocations[0].result?.text == "Turn 1 report")
            #expect(handedOffRun.invocations[1].status == .awaitingAcceptance)

            await service.shutdown()
            await router.shutdown()
            await monitor.shutdown()
            await runner.shutdown()
        }

        await antigravityCore.shutdown()
    }

    @Test("Manual input before complete-step on explicit Antigravity step adopts Turn 2 and hands off Turn 2's reply", .timeLimit(.minutes(1)))
    func manualInputBeforeCompleteStepOnExplicitAntigravityStepHandsOffFollowUpTurn() async throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let pluginRoot = repository.appendingPathComponent("plugins/antigravity")
        let manifest = try PluginManifest.load(fromPluginRoot: pluginRoot)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-wf-explicit-cont-\(UUID())")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let stateDir = tempDir.appendingPathComponent("state")
        let logDir = tempDir.appendingPathComponent("logs")
        let conversationID = UUID().uuidString
        let agyBase = tempDir.appendingPathComponent("antigravity-cli")
        let artifactDir = agyBase.appendingPathComponent("brain/\(conversationID)")
        let transcriptDir = artifactDir.appendingPathComponent(".system_generated/logs")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: transcriptDir, withIntermediateDirectories: true)
        let transcriptURL = transcriptDir.appendingPathComponent("transcript.jsonl")
        let summaryDBURL = agyBase.appendingPathComponent("conversation_summaries.db")

        let hostID = UUID()
        let agentProcess = PluginIngressPeer.Process(processID: 311, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        func hookPeer(pid: Int32, startSeconds: UInt64) throws -> PluginIngressPeer {
            let hook = PluginIngressPeer.Process(processID: pid, parentProcessID: 311, userID: 501, startSeconds: startSeconds, startMicroseconds: 0)
            return try #require(PluginIngressPeer.capture(peerPID: pid, userID: 501) {
                $0 == pid ? hook : ($0 == 311 ? agentProcess : nil)
            })
        }

        let workspacePane = WorkspacePaneIdentity(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let store = AgentWorkflowStore(fileURL: tempDir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agent = try #require(await store.reconcile([.init(
            pluginID: "antigravity",
            processID: 311,
            processRuntimeID: agentProcess.runtimeID,
            workspacePane: workspacePane,
            paneID: "%1",
            conversationID: conversationID,
            displayName: "ctrlx · account dev",
            workingDirectory: "/fixture",
            capabilities: .init(maximumInputBytes: 262_144, mediaTypes: []),
            readiness: .ready
        )]).first)
        let step1 = AgentWorkflowNode(name: "Reproduce", agentInstanceID: agent.id, completion: .explicit)
        let step2 = AgentWorkflowNode(name: "Fix and retest", agentInstanceID: agent.id, completion: .replyEnded)
        let draft = AgentWorkflowDefinition(
            name: "Bugfix",
            hostID: hostID,
            nodes: [step1, step2],
            edges: [.init(source: step1.id, target: step2.id)],
            entryNodeID: step1.id,
            initialInput: .init(text: "Initial task")
        )
        let definition = try await store.saveDefinition(draft, expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: Date(),
            authorizationExpiresAt: Date().addingTimeInterval(3600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let invocation = try await store.update(runID: run.id) { execution in
            let next = try execution.prepareInvocation(nodeID: step1.id, now: Date())
            try execution.beginWriting(invocationID: next.id, instance: agent, now: Date())
            try execution.didWrite(invocationID: next.id)
        }.invocations[0]
        let submittedPrompt = invocation.submissionText(pluginID: "antigravity")

        let layout = PluginRootLayout(
            pluginRoot: pluginRoot,
            stateDir: stateDir,
            logDir: logDir,
            ingressSocketPath: stateDir.appendingPathComponent("ingress.sock").path,
            appVersion: "3.1.56"
        )
        let supervisor = SidecarSupervisor(manifest: manifest, layout: layout)
        let sidecarCore = SidecarPluginCore(manifest: manifest, layout: layout, supervisor: supervisor)
        let antigravityCore = AntigravityPluginCore(sidecar: sidecarCore, pluginVersion: manifest.version)
        try await antigravityCore.initialize(
            PluginEnv(pluginRoot: pluginRoot, stateDir: stateDir, appVersion: "3.1.56", settings: Data("{}".utf8), marketplaceSource: pluginRoot, otlpReceiverEndpoint: nil),
            host: MockPluginHost()
        )
        defer { Task { await antigravityCore.shutdown() } }

        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { var b = $0; b.readiness = .busy; return b }, prepare: { _, _ in }, write: { _, _ in }),
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let monitor = AgentWorkflowCompletionMonitor(store: store, runner: runner, inspect: { $0 }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        let router = AgentWorkflowEventRouter(
            store: store,
            runner: runner,
            inspect: { $0 },
            provider: { _ in antigravityCore },
            onVerified: { context in
                await monitor.verify(context, provider: antigravityCore)
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        defer {
            Task {
                await router.shutdown()
                await monitor.shutdown()
                await runner.shutdown()
            }
        }

        let dispatcher = PluginEventDispatcher(
            onWorkflow: { event, peer in
                do {
                    if let context = try await router.receive(event, peer: peer) {
                        await monitor.verify(context, provider: antigravityCore)
                    }
                } catch {
                    Issue.record(Comment(rawValue: error.localizedDescription))
                }
            }
        )

        func sendFrame(_ payload: [String: Any], peer: PluginIngressPeer) async throws {
            let frame = try IngressFrame(
                pluginID: "antigravity",
                context: ["TMUX_PANE": "%1", "CTRLX_INGRESS_ACK": "1", "CTRLX_WORKFLOW_VERSION": "1"],
                payload: JSONSerialization.data(withJSONObject: payload)
            )
            let deferred = await PluginIngressPeer.$current.withValue(peer) {
                await antigravityCore.deferIngress(frame, emit: { event in
                    await dispatcher.dispatch(event, ingressPeer: peer)
                })
            }
            if !deferred {
                if let event = await PluginIngressPeer.$current.withValue(peer, operation: {
                    await antigravityCore.handleIngress(frame)
                }) {
                    await dispatcher.dispatch(event, ingressPeer: peer)
                }
            }
        }

        // Turn 1 starts without calling complete-step.
        let user1: [String: Any] = [
            "step_index": 0,
            "type": "USER_INPUT",
            "source": "USER_EXPLICIT",
            "created_at": "2026-12-26T03:04:40Z",
            "content": "<USER_REQUEST>\n\(submittedPrompt)\n</USER_REQUEST>",
        ]
        try Self.writeAgyJSONL([user1], to: transcriptURL)
        try Self.writeAgySummary(dbURL: summaryDBURL, conversationID: conversationID, status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: 1, stepCount: 1, modified: "2026-12-26T03:04:40Z")
        try await sendFrame([
            "hookEventName": "PreInvocation",
            "sourceSequence": UInt64(10),
            "conversationId": conversationID,
            "nativeTurnID": "step-0",
            "transcriptPath": transcriptURL.path,
            "artifactDirectoryPath": artifactDir.path,
            "input": submittedPrompt,
            "nativeSubmittedAt": "2026-12-26T03:04:40Z",
        ], peer: try hookPeer(pid: 411, startSeconds: 200))
        try await router.requireVerifiedSubmission(invocation.id)

        // Turn 1 finishes without complete-step; queued manual input starts Turn 2 (step-2).
        let reply1: [String: Any] = [
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "source": "MODEL",
            "status": "DONE",
            "created_at": "2026-12-26T03:05:00Z",
            "content": "Need clarification",
        ]
        let user2: [String: Any] = [
            "step_index": 2,
            "type": "USER_INPUT",
            "source": "USER_EXPLICIT",
            "created_at": "2026-12-26T03:05:01Z",
            "content": "<USER_REQUEST>\nCheck edge case B\n</USER_REQUEST>",
        ]
        try Self.writeAgyJSONL([user1, reply1], to: transcriptURL)
        try Self.writeAgySummary(dbURL: summaryDBURL, conversationID: conversationID, status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: 1, stepCount: 2, modified: "2026-12-26T03:05:00Z")
        try await sendFrame([
            "hookEventName": "Stop",
            "sourceSequence": UInt64(20),
            "conversationId": conversationID,
            "nativeTurnID": "step-0",
            "transcriptPath": transcriptURL.path,
            "artifactDirectoryPath": artifactDir.path,
            "fullyIdle": true,
            "terminationReason": "NO_TOOL_CALL",
            "input": submittedPrompt,
            "answer": "Need clarification",
            "nativeTranscriptTail": try Self.agyRecordBoundary(reply1),
        ], peer: try hookPeer(pid: 412, startSeconds: 205))

        try Self.writeAgyJSONL([user1, reply1, user2], to: transcriptURL)
        try Self.writeAgySummary(dbURL: summaryDBURL, conversationID: conversationID, status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: 1, stepCount: 3, modified: "2026-12-26T03:05:01Z")
        try await sendFrame([
            "hookEventName": "PreInvocation",
            "sourceSequence": UInt64(21),
            "conversationId": conversationID,
            "nativeTurnID": "step-2",
            "transcriptPath": transcriptURL.path,
            "artifactDirectoryPath": artifactDir.path,
            "input": "Check edge case B",
            "nativeSubmittedAt": "2026-12-26T03:05:01Z",
        ], peer: try hookPeer(pid: 413, startSeconds: 206))
        try await router.requireVerifiedSubmission(invocation.id)
        #expect(try await store.snapshot().runs[0].invocations[0].stepTurn?.id == "step-2")

        // Turn 2 calls complete-step and finishes cleanly.
        let agentService = AgentWorkflowAgentService(
            store: store,
            inspect: { $0 },
            synchronizeEvents: { try await router.requireVerifiedSubmission($0) },
            provider: { _ in antigravityCore }
        )
        let response = await agentService.handle(
            JSONRPCRequest(id: "complete", method: "workflow.completeStep", params: ["invocationId": .string(invocation.id.uuidString)]),
            peer: try hookPeer(pid: 414, startSeconds: 210)
        )
        #expect(response.ok)

        let reply2: [String: Any] = [
            "step_index": 3,
            "type": "PLANNER_RESPONSE",
            "source": "MODEL",
            "status": "DONE",
            "created_at": "2026-12-26T03:06:00Z",
            "content": "Turn 2 final report",
        ]
        try Self.writeAgyJSONL([user1, reply1, user2, reply2], to: transcriptURL)
        try Self.writeAgySummary(dbURL: summaryDBURL, conversationID: conversationID, status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: 0, stepCount: 4, modified: "2026-12-26T03:06:00Z")
        try await sendFrame([
            "hookEventName": "Stop",
            "sourceSequence": UInt64(30),
            "conversationId": conversationID,
            "nativeTurnID": "step-2",
            "transcriptPath": transcriptURL.path,
            "artifactDirectoryPath": artifactDir.path,
            "fullyIdle": true,
            "terminationReason": "NO_TOOL_CALL",
            "input": "Check edge case B",
            "answer": "Turn 2 final report",
            "nativeTranscriptTail": try Self.agyRecordBoundary(reply2),
        ], peer: try hookPeer(pid: 415, startSeconds: 215))

        for _ in 0..<150 {
            let currentRun = try await store.snapshot().runs[0]
            if currentRun.invocations[0].status == .succeeded {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let finalRun = try await store.snapshot().runs[0]
        #expect(finalRun.invocations[0].status == .succeeded)
        #expect(finalRun.invocations[0].result?.text == "Turn 2 final report")

        await router.shutdown()
        await monitor.shutdown()
        await runner.shutdown()
        await antigravityCore.shutdown()
    }

    @Test("Unrelated turn Stop after complete-step does not pollute continuationCompletions")
    func unrelatedTurnStopAfterCompleteStepDoesNotPolluteContinuationCompletions() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-wf-nopol-\(UUID())")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let transcriptURL = tempDir.appendingPathComponent("transcript.jsonl")
        let hostID = UUID()
        let conversationID = UUID().uuidString
        let agentProcess = PluginIngressPeer.Process(processID: 321, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        let hook = PluginIngressPeer.Process(processID: 421, parentProcessID: 321, userID: 501, startSeconds: 200, startMicroseconds: 0)
        let peer = try #require(PluginIngressPeer.capture(peerPID: 421, userID: 501) {
            $0 == 421 ? hook : ($0 == 321 ? agentProcess : nil)
        })
        let store = AgentWorkflowStore(fileURL: tempDir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agent = try #require(await store.reconcile([.init(
            pluginID: "antigravity",
            processID: 321,
            processRuntimeID: agentProcess.runtimeID,
            workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: conversationID,
            displayName: "ctrlx · account dev",
            workingDirectory: "/fixture",
            capabilities: .init(maximumInputBytes: 262_144, mediaTypes: []),
            readiness: .ready
        )]).first)
        let step1 = AgentWorkflowNode(name: "Reproduce", agentInstanceID: agent.id, completion: .explicit)
        let draft = AgentWorkflowDefinition(
            name: "Bugfix",
            hostID: hostID,
            nodes: [step1],
            edges: [],
            entryNodeID: step1.id,
            initialInput: .init(text: "Task")
        )
        let definition = try await store.saveDefinition(draft, expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: Date(),
            authorizationExpiresAt: Date().addingTimeInterval(3600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let invocation = try await store.update(runID: run.id) { execution in
            let next = try execution.prepareInvocation(nodeID: step1.id, now: Date())
            try execution.beginWriting(invocationID: next.id, instance: agent, now: Date())
            try execution.didWrite(invocationID: next.id)
        }.invocations[0]
        let submittedPrompt = invocation.submissionText(pluginID: "antigravity")
        try Self.writeAgyJSONL([[
            "step_index": 0,
            "type": "USER_INPUT",
            "source": "USER_EXPLICIT",
            "created_at": "2026-12-26T03:04:40Z",
            "content": "<USER_REQUEST>\n\(submittedPrompt)\n</USER_REQUEST>",
        ]], to: transcriptURL)
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let runner = AgentWorkflowRunner(store: store, transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }), onFailure: { Issue.record(Comment(rawValue: $0)) })
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: { $0 }, provider: { _ in core }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        defer {
            Task {
                await router.shutdown()
                await runner.shutdown()
                await core.shutdown()
            }
        }
        _ = try await router.receive(.init(
            pluginID: "antigravity",
            sessionID: conversationID,
            tmuxPane: "%1",
            workflow: .init(kind: .submitted, nativeTurnID: "step-0", transcriptPath: transcriptURL.path, text: submittedPrompt),
            workflowBridgeVersion: PluginWorkflowHook.bridgeVersion
        ), peer: peer)
        try await router.requireVerifiedSubmission(invocation.id)
        let service = AgentWorkflowAgentService(store: store, inspect: { $0 }, synchronizeEvents: { try await router.requireVerifiedSubmission($0) }, provider: { _ in core })
        #expect(await service.handle(JSONRPCRequest(id: "complete", method: "workflow.completeStep", params: ["invocationId": .string(invocation.id.uuidString)]), peer: peer).ok)

        let unrelatedStop = PluginEvent(
            pluginID: "antigravity",
            sessionID: conversationID,
            tmuxPane: "%1",
            workflow: .init(kind: .stopCandidate, nativeTurnID: "step-2", transcriptPath: transcriptURL.path, text: "Manual follow-up answer"),
            workflowBridgeVersion: PluginWorkflowHook.bridgeVersion
        )
        #expect(try await router.bufferPendingCompletion(unrelatedStop, peer: peer) == false)
        let receipt = try await store.snapshot().pendingReceipts?[invocation.id]
        #expect(receipt?.continuationCompletions?.contains(where: { $0.event.nativeTurnID == "step-2" }) != true)

        await router.shutdown()
        await runner.shutdown()
        await core.shutdown()
    }

    @Test(
        "R1/R2: Missing step gap and truncated content or tool_calls produce zero handoff end-to-end while thinking-only truncation hands off",
        .timeLimit(.minutes(1)),
        arguments: ["missing-step-gap", "truncated-content", "truncated-tool-calls", "truncated-thinking"]
    )
    func corruptedGapOrTruncatedAntigravityTranscriptProducesZeroHandoff(scenario: String) async throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let pluginRoot = repository.appendingPathComponent("plugins/antigravity")
        let manifest = try PluginManifest.load(fromPluginRoot: pluginRoot)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-wf-integrity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let stateDir = tempDir.appendingPathComponent("state")
        let logDir = tempDir.appendingPathComponent("logs")
        let conversationID = UUID().uuidString
        let agyBase = tempDir.appendingPathComponent("antigravity-cli")
        let artifactDir = agyBase.appendingPathComponent("brain/\(conversationID)")
        let transcriptDir = artifactDir.appendingPathComponent(".system_generated/logs")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: transcriptDir, withIntermediateDirectories: true)
        let transcriptURL = transcriptDir.appendingPathComponent("transcript.jsonl")
        let summaryDBURL = agyBase.appendingPathComponent("conversation_summaries.db")

        let hostID = UUID()
        let agentProcess = PluginIngressPeer.Process(processID: 331, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        func hookPeer(pid: Int32, startSeconds: UInt64) throws -> PluginIngressPeer {
            let hook = PluginIngressPeer.Process(processID: pid, parentProcessID: 331, userID: 501, startSeconds: startSeconds, startMicroseconds: 0)
            return try #require(PluginIngressPeer.capture(peerPID: pid, userID: 501) {
                $0 == pid ? hook : ($0 == 331 ? agentProcess : nil)
            })
        }

        let workspacePane = WorkspacePaneIdentity(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let store = AgentWorkflowStore(fileURL: tempDir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agent = try #require(await store.reconcile([.init(
            pluginID: "antigravity",
            processID: 331,
            processRuntimeID: agentProcess.runtimeID,
            workspacePane: workspacePane,
            paneID: "%1",
            conversationID: conversationID,
            displayName: "ctrlx · account dev",
            workingDirectory: "/fixture",
            capabilities: .init(maximumInputBytes: 262_144, mediaTypes: []),
            readiness: .ready
        )]).first)
        let step1 = AgentWorkflowNode(name: "Fix and retest", agentInstanceID: agent.id, completion: .replyEnded)
        let step2 = AgentWorkflowNode(name: "Review", agentInstanceID: agent.id, completion: .replyEnded)
        let definition = try await store.saveDefinition(.init(
            name: "Integrity",
            hostID: hostID,
            nodes: [step1, step2],
            edges: [.init(source: step1.id, target: step2.id)],
            entryNodeID: step1.id,
            initialInput: .init(text: "Initial task")
        ), expectedRevision: nil)
        let run = try await store.start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            now: Date(),
            authorizationExpiresAt: Date().addingTimeInterval(3600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let invocation = try await store.update(runID: run.id) { execution in
            let next = try execution.prepareInvocation(nodeID: step1.id, now: Date())
            try execution.beginWriting(invocationID: next.id, instance: agent, now: Date())
            try execution.didWrite(invocationID: next.id)
        }.invocations[0]
        let submittedPrompt = invocation.submissionText(pluginID: "antigravity")

        let layout = PluginRootLayout(
            pluginRoot: pluginRoot,
            stateDir: stateDir,
            logDir: logDir,
            ingressSocketPath: stateDir.appendingPathComponent("ingress.sock").path,
            appVersion: "3.1.56"
        )
        let supervisor = SidecarSupervisor(manifest: manifest, layout: layout)
        let sidecarCore = SidecarPluginCore(manifest: manifest, layout: layout, supervisor: supervisor)
        let antigravityCore = AntigravityPluginCore(sidecar: sidecarCore, pluginVersion: manifest.version)
        try await antigravityCore.initialize(
            PluginEnv(pluginRoot: pluginRoot, stateDir: stateDir, appVersion: "3.1.56", settings: Data("{}".utf8), marketplaceSource: pluginRoot, otlpReceiverEndpoint: nil),
            host: MockPluginHost()
        )
        defer { Task { await antigravityCore.shutdown() } }

        let writes = LockIsolated<[AgentWorkflowInvocation]>([])
        let runner = AgentWorkflowRunner(
            store: store,
            transport: .init(inspect: { $0 }, prepare: { _, _ in }, write: { call, _ in
                writes.withValue { $0.append(call) }
            }),
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let monitor = AgentWorkflowCompletionMonitor(
            store: store,
            runner: runner,
            inspect: { $0 },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        let router = AgentWorkflowEventRouter(
            store: store,
            runner: runner,
            inspect: { $0 },
            provider: { _ in antigravityCore },
            onVerified: { context in
                await monitor.verify(context, provider: antigravityCore)
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        defer {
            Task {
                await router.shutdown()
                await monitor.shutdown()
                await runner.shutdown()
            }
        }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in agentProcess.runtimeID }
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
                    workspaceIdentity: workspacePane
                )])
                _ = manager.reconcileDetectedAgentSessions(["%1": .init(path: "/fixture", pluginID: "antigravity", processIDs: ["331"])])
                return manager
            }
            let binding = try #require(await MainActor.run { manager.currentAgentBinding(forPane: "%1") })
            let dispatcher = PluginEventDispatcher(
                onState: { plugin, session, state, pane, path, permissionMode in
                    await manager.applyState(pluginID: plugin, sessionID: session, state: state, tmuxPane: pane, projectPath: path, permissionMode: permissionMode)
                },
                onNotification: { _, _, _, _ in },
                onWorkflow: { event, peer in
                    do {
                        if let context = try await router.receive(event, peer: peer) {
                            await monitor.verify(context, provider: antigravityCore)
                        }
                    } catch {
                        Issue.record(Comment(rawValue: error.localizedDescription))
                    }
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

            func sendFrame(_ payload: [String: Any], peer: PluginIngressPeer) async throws {
                let frame = try IngressFrame(
                    pluginID: "antigravity",
                    context: ["TMUX_PANE": "%1", "CTRLX_INGRESS_ACK": "1", "CTRLX_WORKFLOW_VERSION": "1"],
                    payload: JSONSerialization.data(withJSONObject: payload)
                )
                let deferred = await PluginIngressPeer.$current.withValue(peer) {
                    await antigravityCore.deferIngress(frame, emit: { event in
                        await dispatcher.dispatch(event, ingressPeer: peer)
                    })
                }
                if !deferred {
                    if let event = await PluginIngressPeer.$current.withValue(peer, operation: {
                        await antigravityCore.handleIngress(frame)
                    }) {
                        await dispatcher.dispatch(event, ingressPeer: peer)
                    }
                }
            }

            let user0: [String: Any] = [
                "step_index": 0,
                "type": "USER_INPUT",
                "source": "USER_EXPLICIT",
                "created_at": "2026-12-26T04:00:00Z",
                "content": "<USER_REQUEST>\n\(submittedPrompt)\n</USER_REQUEST>",
            ]
            try Self.writeAgyJSONL([user0], to: transcriptURL)
            try Self.writeAgySummary(dbURL: summaryDBURL, conversationID: conversationID, status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: 1, stepCount: 1, modified: "2026-12-26T04:00:00Z")
            try await sendFrame([
                "hookEventName": "PreInvocation",
                "sourceSequence": UInt64(10),
                "conversationId": conversationID,
                "nativeTurnID": "step-0",
                "transcriptPath": transcriptURL.path,
                "artifactDirectoryPath": artifactDir.path,
                "input": submittedPrompt,
                "nativeSubmittedAt": "2026-12-26T04:00:00Z",
            ], peer: try hookPeer(pid: 601, startSeconds: 200))
            try await router.requireVerifiedSubmission(invocation.id)

            let tailRow: [String: Any]
            let claimedAnswer: String
            let nextUser: [String: Any]
            let stepCount: Int
            switch scenario {
            case "missing-step-gap":
                let reply1: [String: Any] = [
                    "step_index": 1,
                    "type": "PLANNER_RESPONSE",
                    "source": "MODEL",
                    "status": "DONE",
                    "created_at": "2026-12-26T04:00:05Z",
                    "content": "Original reply",
                ]
                tailRow = [
                    "step_index": 3,
                    "type": "PLANNER_RESPONSE",
                    "source": "MODEL",
                    "status": "DONE",
                    "created_at": "2026-12-26T04:00:10Z",
                    "content": "Follow-up answer",
                ]
                nextUser = [
                    "step_index": 4,
                    "type": "USER_INPUT",
                    "source": "USER_EXPLICIT",
                    "created_at": "2026-12-26T04:00:11Z",
                    "content": "<USER_REQUEST>\nLater\n</USER_REQUEST>",
                ]
                claimedAnswer = "Follow-up answer"
                stepCount = 5
                try Self.writeAgyJSONL([user0, reply1, tailRow, nextUser], to: transcriptURL)
            default:
                let field = switch scenario {
                case "truncated-content": "content"
                case "truncated-tool-calls": "tool_calls"
                default: "thinking"
                }
                claimedAnswer = scenario == "truncated-thinking" ? "Complete answer" : "Partial"
                tailRow = [
                    "step_index": 1,
                    "type": "PLANNER_RESPONSE",
                    "source": "MODEL",
                    "status": "DONE",
                    "created_at": "2026-12-26T04:00:05Z",
                    "content": claimedAnswer,
                    "tool_calls": [],
                    "truncated_fields": [field],
                ]
                nextUser = [
                    "step_index": 2,
                    "type": "USER_INPUT",
                    "source": "USER_EXPLICIT",
                    "created_at": "2026-12-26T04:00:06Z",
                    "content": "<USER_REQUEST>\nFollow up\n</USER_REQUEST>",
                ]
                stepCount = 3
                try Self.writeAgyJSONL([user0, tailRow, nextUser], to: transcriptURL)
            }
            try Self.writeAgySummary(dbURL: summaryDBURL, conversationID: conversationID, status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: 1, stepCount: Int32(stepCount), modified: "2026-12-26T04:00:11Z")
            try await sendFrame([
                "hookEventName": "Stop",
                "sourceSequence": UInt64(20),
                "conversationId": conversationID,
                "nativeTurnID": "step-0",
                "transcriptPath": transcriptURL.path,
                "artifactDirectoryPath": artifactDir.path,
                "fullyIdle": true,
                "terminationReason": "NO_TOOL_CALL",
                "input": submittedPrompt,
                "answer": claimedAnswer,
                "nativeTranscriptTail": try Self.agyRecordBoundary(tailRow),
            ], peer: try hookPeer(pid: 602, startSeconds: 210))
            try await sendFrame([
                "hookEventName": "PreInvocation",
                "sourceSequence": UInt64(21),
                "conversationId": conversationID,
                "nativeTurnID": "step-\(nextUser["step_index"] as? Int ?? 2)",
                "transcriptPath": transcriptURL.path,
                "artifactDirectoryPath": artifactDir.path,
                "input": "Follow up",
                "nativeSubmittedAt": "2026-12-26T04:00:11Z",
            ], peer: try hookPeer(pid: 603, startSeconds: 211))

            if scenario == "truncated-thinking" {
                for _ in 0..<60 {
                    if try await store.snapshot().runs[0].invocations[0].status == .succeeded {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                let passed = try await store.snapshot().runs[0]
                #expect(passed.invocations[0].status == .succeeded)
                #expect(passed.invocations[0].result?.text == "Complete answer")
                #expect(passed.invocations.count == 2)
            } else {
                // Allow the 500 ms deferred settle window plus verification margin to elapse.
                try await Task.sleep(for: .milliseconds(800))
                let blocked = try await store.snapshot().runs[0]
                #expect(blocked.invocations[0].status == .running)
                #expect(blocked.invocations[0].result == nil)
                #expect(blocked.invocations.count == 1)
                #expect(writes.value.isEmpty)
            }
        }

        await router.shutdown()
        await monitor.shutdown()
        await runner.shutdown()
        await antigravityCore.shutdown()
    }
}
