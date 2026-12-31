#if os(macOS)
    import ConcurrencyExtras
    import CtrlxCore
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows

    @MainActor
    @Suite
    struct AgentProcessReconciliationTests {
        @Test("Verified completion events retain their native turn for chat reads", arguments: ["stop", "failure", "empty"])
        func completionEventIdentity(kind: String) throws {
            let conversation = UUID().uuidString
            let process = PluginIngressPeer.Process(processID: 101, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            let peer = try #require(PluginIngressPeer.capture(peerPID: 101, userID: 501, inspect: { _ in process }))
            try withDependencies {
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in process.runtimeID }
            } operation: {
                let manager = makeWindowManager()
                var pane = try #require(manager.paneStates["%5"])
                pane.workspaceIdentity = .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                manager.setPaneStatesForPreview([pane])
                _ = manager.reconcileDetectedAgentSessions(detected())
                let binding = try #require(manager.currentAgentBinding(forPane: "%5"))
                let turn = PluginWorkflowTurn(nativeTurnID: UUID().uuidString, transcriptPath: "/fixture/rollout.jsonl")
                let workflow: PluginWorkflowEvent? = kind == "empty" ? nil : .init(kind: kind == "failure" ? .failed : .stopCandidate, nativeTurnID: turn.nativeTurnID, transcriptPath: turn.transcriptPath, text: "Finished")
                let state = AgentState.doneWorking(summary: "Finished")
                var event = PluginEvent(pluginID: "codex", sessionID: conversation, state: state, tmuxPane: "%5", workflow: workflow)
                event.emptyStopTurn = kind == "empty" ? turn : nil
                let context = try #require(manager.acceptCurrentEvent(event, binding: binding, peer: peer, nativeConversationID: nil))
                #expect(context.completionTurn == turn)
                manager.applyState(pluginID: "codex", sessionID: conversation, state: state, tmuxPane: "%5", projectPath: nil, completionTurn: context.completionTurn)
                #expect(manager.paneStates["%5"]?.agentSession?.completionTurn == turn)
                let status = AgentSessionStatusMessage(pairId: "", sessionId: "%5", pluginId: "codex", state: state, timestamp: Date(), completionTurn: turn).withPairId("office")
                #expect(try JSONDecoder().decode(AgentSessionStatusMessage.self, from: JSONEncoder().encode(status)).completionTurn == turn)
            }
        }

        @Test("Resolved questions clear attention without clearing another question or a replacement session", arguments: [false, true], [false, true])
        func reconcilesResolvedQuestion(replaced: Bool, allResolved: Bool) async throws {
            let conversation = UUID().uuidString, next = UUID().uuidString
            let process = PluginIngressPeer.Process(processID: 101, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            let peer = try #require(PluginIngressPeer.capture(peerPID: 101, userID: 501, inspect: { _ in process }))
            let duringRead = LockIsolated<(@MainActor @Sendable () -> Void)?>(nil)
            try await withDependencies {
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in process.runtimeID }
                $0[CodexTurnStateClient.self].resolvedQuestionIDs = { pid, runtime, session, pending in
                    #expect(pid == "101" && runtime == process.runtimeID && session == conversation)
                    #expect(pending == ["\(conversation):sync", "\(conversation):async"])
                    await duringRead.value?()
                    return allResolved ? pending : ["\(conversation):sync"]
                }
            } operation: {
                let manager = makeWindowManager()
                var pane = try #require(manager.paneStates["%5"])
                pane.workspaceIdentity = .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                manager.setPaneStatesForPreview([pane])
                _ = manager.reconcileDetectedAgentSessions(detected())
                let binding = try #require(manager.currentAgentBinding(forPane: "%5"))
                let submitted = PluginEvent(pluginID: "codex", sessionID: conversation, state: .working, tmuxPane: "%5", workflow: .init(kind: .submitted, nativeTurnID: UUID().uuidString, transcriptPath: "/fixture/rollout.jsonl", text: "Task"))
                #expect(manager.acceptCurrentEvent(submitted, binding: binding, peer: peer, nativeConversationID: nil) != nil)
                manager.applyState(pluginID: "codex", sessionID: conversation, state: .working, tmuxPane: "%5", projectPath: nil)
                for call in ["sync", "async"] {
                    manager.applyQuestions(.init(pluginID: "codex", sessionID: conversation, notification: .init(title: "Question", body: "Which?", isQuestion: true, questionID: "\(conversation):\(call)"), tmuxPane: "%5"))
                }
                if replaced {
                    duringRead.setValue {
                        manager.applyState(pluginID: "codex", sessionID: next, state: .working, tmuxPane: "%5", projectPath: nil)
                        manager.applyQuestions(.init(pluginID: "codex", sessionID: next, notification: .init(title: "New question", body: "Which?", isQuestion: true, questionID: "\(next):new"), tmuxPane: "%5"))
                    }
                }
                #expect(await manager.reconcileResolvedQuestions() == !replaced)
                let reconciled = try #require(manager.paneStates["%5"])
                #expect(reconciled.agentSession?.pendingQuestionIDs == (replaced ? ["\(next):new"] : (allResolved ? nil : ["\(conversation):async"])))
                #expect(reconciled.agentSession?.state == .working)
                #expect(reconciled.displayedState == (!replaced && allResolved ? .working : .waiting))
                #expect([reconciled].pendingSessionCount == (!replaced && allResolved ? 0 : 1))
            }
        }

        private func makeWindowManager(tmuxService: TmuxService? = nil) -> MirrorWindowManager {
            withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
            } operation: {
                let tmux = tmuxService ?? TmuxService()
                let control = TmuxControlClientManager()
                let streams = PaneStreamManager(tmuxService: tmux, controlClientManager: control)
                let manager = MirrorWindowManager(
                    settings: AppSettings(),
                    tmuxService: tmux,
                    paneStreamManager: streams,
                    editorSessionManager: EditorSessionManager()
                )
                manager.updatePaneStates(from: [
                    PaneInfo(
                        paneId: "%5",
                        target: "work:0.0",
                        sessionName: "work",
                        windowIndex: 0,
                        paneIndex: 0,
                        command: "zsh",
                        currentPath: "/tmp",
                        width: 80,
                        height: 24,
                        isActive: true
                    ),
                ])
                return manager
            }
        }

        private func detected(
            pluginID: String = "codex",
            path: String = "/tmp/project",
            processIDs: Set<String> = ["101"]
        ) -> [String: TmuxService.DetectedAgentPane] {
            ["%5": .init(path: path, pluginID: pluginID, processIDs: processIDs)]
        }

        @Test("PID reuse cannot combine a fresh kernel runtime with old conversation state")
        func bindingRequiresReconciledRuntime() throws {
            let runtime = LockIsolated("old")
            try withDependencies {
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in runtime.value }
            } operation: {
                let manager = makeWindowManager()
                var pane = try #require(manager.paneStates["%5"])
                pane.workspaceIdentity = .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                manager.setPaneStatesForPreview([pane])
                _ = manager.reconcileDetectedAgentSessions(detected())
                #expect(manager.currentAgentBinding(forPane: "%5")?.runtimeID == "old")
                runtime.setValue("new")
                #expect(manager.currentAgentBinding(forPane: "%5") == nil)
                #expect(manager.recordedAgentBinding(forPane: "%5")?.runtimeID == "old")
                _ = manager.reconcileDetectedAgentSessions(detected())
                #expect(manager.currentAgentBinding(forPane: "%5")?.runtimeID == "new")
            }
        }

        @Test("agent process reconciliation runs every ten seconds")
        func reconciliationInterval() {
            #expect(MirrorWindowManager.agentReconciliationInterval == .seconds(10))
        }

        @Test(
            "A verified abort or failure clears Working only if the same turn is still current",
            arguments: ["codex", "traex"], [false, true]
        )
        func reconcilesAbortedOrFailedTurn(pluginID: String, newSubmission: Bool) async throws {
            let turn = UUID(), nextTurn = UUID(), conversation = UUID().uuidString
            let process = PluginIngressPeer.Process(processID: 101, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            let peer = try #require(PluginIngressPeer.capture(peerPID: 101, userID: 501, inspect: { _ in process }))
            let duringRead = LockIsolated<(@MainActor @Sendable () -> Void)?>(nil)
            try await withDependencies {
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in process.runtimeID }
                $0[CodexTurnStateClient.self].wasAbortedOrFailed = { pid, runtime, session, submittedTurn in
                    #expect(pid == "101" && runtime == process.runtimeID && session == conversation)
                    #expect(submittedTurn == turn)
                    await duringRead.value?()
                    return true
                }
                $0[CodexTurnStateClient.self].turnEnded = { _, _, session, submittedTurn in
                    #expect(session == conversation && submittedTurn == turn)
                    await duringRead.value?()
                    return true
                }
            } operation: {
                let manager = makeWindowManager()
                var pane = try #require(manager.paneStates["%5"])
                pane.workspaceIdentity = .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                manager.setPaneStatesForPreview([pane])
                _ = manager.reconcileDetectedAgentSessions(detected(pluginID: pluginID))
                let binding = try #require(manager.currentAgentBinding(forPane: "%5"))
                let submit: @MainActor @Sendable (UUID) -> Void = { turnID in
                    let event = PluginEvent(pluginID: pluginID, sessionID: conversation, state: .working, tmuxPane: "%5", workflow: .init(
                        kind: .submitted, nativeTurnID: turnID.uuidString, transcriptPath: "/fixture/rollout.jsonl", text: "Task"
                    ))
                    #expect(manager.acceptCurrentEvent(event, binding: binding, peer: peer, nativeConversationID: nil) != nil)
                    manager.applyState(pluginID: pluginID, sessionID: conversation, state: .working, tmuxPane: "%5", projectPath: nil)
                }
                submit(turn)
                if newSubmission {
                    duringRead.setValue { submit(nextTurn) }
                }
                #expect(await manager.reconcileAbortedOrFailedTurns() == !newSubmission)
                #expect(manager.paneStates["%5"]?.agentSession?.state == (newSubmission ? .working : .idle))
                submit(turn)
                #expect(await !manager.reconcileFinishedTurn(forPane: "%5", workflowTurn: nextTurn))
                #expect(await manager.reconcileFinishedTurn(forPane: "%5", workflowTurn: turn) == !newSubmission)
                #expect(manager.paneStates["%5"]?.agentSession?.state == (newSubmission ? .working : .idle))
                #expect(manager.paneStates["%5"]?.claudeSessionID == conversation)
                #expect(manager.currentAgentBinding(forPane: "%5")?.runtimeID == process.runtimeID)
            }
        }

        @Test(
            "Codex and Traex recover Idle without a Stop hook for both object and string terminal errors",
            arguments: ["codex", "traex"], ["object", "string", "blank"]
        )
        func reconcilesStringEncodedFailureWithoutStopHook(pluginID: String, encoding: String) async throws {
            let turn = UUID(), conversation = UUID().uuidString
            let process = PluginIngressPeer.Process(processID: 101, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            let peer = try #require(PluginIngressPeer.capture(peerPID: 101, userID: 501, inspect: { _ in process }))
            let errorJSON = switch encoding {
            case "object": #"{"message":"stream disconnected before completion: response.failed event received"}"#
            case "string": #""stream disconnected before completion: response.failed event received""#
            default: #""   ""#
            }
            let records = """
            {"type":"event_msg","payload":{"type":"task_started","turn_id":"\(turn)"}}
            {"type":"event_msg","payload":{"type":"task_complete","turn_id":"\(turn)","last_agent_message":null,"error":\(errorJSON)}}

            """
            try await withDependencies {
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in process.runtimeID }
                $0[CodexTurnStateClient.self].wasAbortedOrFailed = { pid, runtime, session, submittedTurn in
                    #expect(pid == "101" && runtime == process.runtimeID && session == conversation && submittedTurn == turn)
                    return CodexProcessSessionReader.lastTurnCompleted(Data(records.utf8), abortedOrFailedTurnID: submittedTurn)
                }
            } operation: {
                let manager = makeWindowManager()
                var pane = try #require(manager.paneStates["%5"])
                pane.workspaceIdentity = .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                manager.setPaneStatesForPreview([pane])
                _ = manager.reconcileDetectedAgentSessions(detected(pluginID: pluginID))
                let binding = try #require(manager.currentAgentBinding(forPane: "%5"))
                let event = PluginEvent(pluginID: pluginID, sessionID: conversation, state: .working, tmuxPane: "%5", workflow: .init(
                    kind: .submitted, nativeTurnID: turn.uuidString, transcriptPath: "/fixture/rollout.jsonl", text: "Task"
                ))
                #expect(manager.acceptCurrentEvent(event, binding: binding, peer: peer, nativeConversationID: nil) != nil)
                manager.applyState(pluginID: pluginID, sessionID: conversation, state: .working, tmuxPane: "%5", projectPath: nil)
                let cleared = await manager.reconcileAbortedOrFailedTurns(forPane: "%5")
                #expect(cleared == (encoding != "blank"))
                #expect(manager.paneStates["%5"]?.agentSession?.state == (encoding == "blank" ? .working : .idle))
            }
        }

        @Test("Automatic recovery reconciles a native failure immediately while retaining drafts and newer turns", arguments: ["ready", "draft", "new-turn", "unproven", "other-pane"])
        func automaticRecoveryPreflight(mode: String) async throws {
            let turn = UUID(), conversation = UUID().uuidString
            let process = PluginIngressPeer.Process(processID: 101, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            let peer = try #require(PluginIngressPeer.capture(peerPID: 101, userID: 501, inspect: { _ in process }))
            let duringRead = LockIsolated<(@MainActor @Sendable () -> Void)?>(nil)
            try await withDependencies {
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in process.runtimeID }
                $0[CodexTurnStateClient.self].wasAbortedOrFailed = { _, _, session, submittedTurn in
                    #expect(session == conversation && submittedTurn == turn)
                    await duringRead.value?()
                    let records = """
                    {"type":"event_msg","payload":{"type":"task_started","turn_id":"\(turn)"}}
                    {"type":"event_msg","payload":{"type":"task_complete","turn_id":"\(turn)","error":{"message":"Please sign in again."}}}

                    """
                    return mode != "unproven" && CodexProcessSessionReader.lastTurnCompleted(Data(records.utf8), abortedOrFailedTurnID: submittedTurn)
                }
            } operation: {
                let manager = makeWindowManager()
                var pane = try #require(manager.paneStates["%5"])
                pane.workspaceIdentity = .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                manager.setPaneStatesForPreview([pane])
                _ = manager.reconcileDetectedAgentSessions(detected())
                let binding = try #require(manager.currentAgentBinding(forPane: "%5"))
                let submit: @MainActor @Sendable (UUID) -> Void = { id in
                    let event = PluginEvent(pluginID: "codex", sessionID: conversation, state: .working, tmuxPane: "%5", workflow: .init(kind: .submitted, nativeTurnID: id.uuidString, transcriptPath: "/fixture/rollout.jsonl", text: "Hello"))
                    #expect(manager.acceptCurrentEvent(event, binding: binding, peer: peer, nativeConversationID: nil) != nil)
                    manager.applyState(pluginID: "codex", sessionID: conversation, state: .working, tmuxPane: "%5", projectPath: nil)
                }
                submit(turn)
                if mode == "new-turn" {
                    duringRead.setValue { submit(UUID()) }
                }
                let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: "codex", processID: 101, processRuntimeID: process.runtimeID, workspacePane: binding.workspacePane, paneID: "%5", conversationID: conversation, displayName: "Orbie", workingDirectory: "/tmp", capabilities: nil, readiness: .busy)
                do {
                    try await AgentMessageAutoResume.validateBeforeRestart(instance, timeout: .zero, validate: { }, inspect: {
                        _ = await manager.reconcileAbortedOrFailedTurns(forPane: mode == "other-pane" ? "%99" : instance.paneID)
                        var live = instance
                        if manager.paneStates["%5"]?.agentSession?.state == .working {
                            return live
                        }
                        let composer = AgentWorkflowComposer(prompt: "› ", dimPlaceholder: "Ask Codex to do anything")
                        let input = mode == "draft" ? "› unsent draft" : "› \u{1b}[2mAsk Codex to do anything\u{1b}[0m"
                        let capture = AgentWorkflowTerminalCapture(ansi: input + "\n", width: 80, height: 1, cursorX: 2, cursorY: 0, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex")
                        AgentWorkflowComposerInspection.apply(capture, composer: composer, to: &live)
                        return live
                    })
                    #expect(mode == "ready")
                } catch is AgentMessageAutoResume.PreflightFailure {
                    #expect(mode != "ready")
                }
                #expect(manager.paneStates["%5"]?.agentSession?.state == (["ready", "draft"].contains(mode) ? .idle : .working))
            }
        }

        @Test("Concurrent agent detection shares one process snapshot")
        func sharedProcessSnapshot() async {
            let calls = LockIsolated<[String: Int]>([:])
            await withDependencies {
                $0[ProcessRunner.self].run = { @Sendable executable, arguments, _, _ in
                    if executable == "/bin/ps" {
                        calls.withValue { $0["ps", default: 0] += 1 }
                        return ProcessResult(
                            exitCode: 0,
                            stdout: Data("100 1 zsh\n101 100 codex\n".utf8),
                            stderr: Data()
                        )
                    }
                    if arguments.contains("list-panes") {
                        calls.withValue { $0["tmux", default: 0] += 1 }
                        try await Task.sleep(for: .milliseconds(10))
                        let separator = String(PaneInfo.fieldSeparator)
                        return ProcessResult(
                            exitCode: 0,
                            stdout: Data("%1\(separator)100\(separator)/tmp/project\n".utf8),
                            stderr: Data()
                        )
                    }
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("unexpected".utf8))
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                async let first = tmux.detectAgentPanes(processNamesByPlugin: ["codex": ["codex"]])
                async let second = tmux.detectAgentPanes(processNamesByPlugin: ["other": ["codex"]])
                let results = await (first, second)

                #expect(results.0["%1"]?.pluginID == "codex")
                #expect(results.0["%1"]?.processIDs == ["101"])
                #expect(results.1["%1"]?.pluginID == "other")
            }

            #expect(calls.value["tmux"] == 1)
            #expect(calls.value["ps"] == 1)
        }

        @Test("A targeted inspection keeps the other panes available to reconciliation")
        func singlePaneInspection() async throws {
            let separator = String(PaneInfo.fieldSeparator)
            let names = ["codex": ["codex"], "antigravity": ["agy"]]
            try await withDependencies {
                $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                    let stdout: String
                    if executable == "/bin/ps" {
                        stdout = "100 1 zsh\n101 100 codex\n102 101 agy\n200 1 agy\n"
                    } else if arguments.contains("list-panes") {
                        stdout = "%1\(separator)100\(separator)/project\n%2\(separator)200\(separator)/other\n"
                    } else {
                        throw AgentForkError("Unexpected process request")
                    }
                    return .init(exitCode: 0, stdout: Data(stdout.utf8), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                let target = try #require(await tmux.detectAgentPanesIfAvailable(processNamesByPlugin: names, refreshSnapshot: true, onlyPaneID: "%1"))
                #expect(target.count == 1 && target["%1"]?.processIDs == ["101"])
                let missing = await tmux.detectAgentPanesIfAvailable(processNamesByPlugin: names, onlyPaneID: "%3")
                #expect(missing?.isEmpty == true)
                let all = await tmux.detectAgentPanes(processNamesByPlugin: names)
                #expect(all.count == 2 && all["%2"]?.processIDs == ["200"])
            }
        }

        @Test(
            "Agent detection ignores nested helpers but keeps independent peers",
            arguments: ["codex", "claude-code", "antigravity"].flatMap { parent in
                ["codex", "claude-code", "antigravity"].map { (parent, $0) }
            },
            ["nested", "exec", "peers"]
        )
        func outermostAgentProcesses(plugins: (String, String), shape: String) async throws {
            let (pluginID, childPluginID) = plugins
            let names = ["codex": ["codex"], "claude-code": ["claude"], "antigravity": ["agy"]]
            let command = try #require(names[pluginID]?.first)
            let child = try #require(names[childPluginID]?.first)
            let mainPID = shape == "exec" ? "100" : "101"
            var rows = shape == "exec" ? "100 1 \(command)\n" : "100 1 zsh\n101 100 \(command)\n"
            rows += "201 \(mainPID) node_repl\n202 201 /tools/\(child)\n303 202 \(child)\n"
            if shape == "peers" {
                rows += "501 100 zsh\n502 501 \(command)\n503 502 \(command)\n"
            }
            // Process listing order must not choose the nested process first.
            let output = rows.split(separator: "\n").reversed().joined(separator: "\n")
            try await withDependencies {
                $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                    let stdout: String
                    if executable == "/bin/ps" {
                        stdout = output
                    } else if arguments.contains("list-panes") {
                        stdout = "%5\(PaneInfo.fieldSeparator)100\(PaneInfo.fieldSeparator)/repo\n"
                    } else {
                        throw AgentForkError("Unexpected process request")
                    }
                    return .init(exitCode: 0, stdout: Data(stdout.utf8), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                let panes = await tmux.detectAgentPanesIfAvailable(processNamesByPlugin: names)
                let detected = try #require(panes?["%5"])
                #expect(detected.pluginID == pluginID)
                #expect(detected.processIDs == (shape == "peers" ? [mainPID, "502"] : [mainPID]))
            }
        }

        @Test("An agy probe appearing and exiting preserves the Codex conversation and working state")
        func nestedProbePreservesCurrentSession() async throws {
            let original = "100 1 zsh\n101 100 codex\n201 101 python3\n"
            let rows = LockIsolated(original)
            let conversation = UUID().uuidString
            try await withDependencies {
                $0[AgentSessionIdentityClient.self].runtimeID = { $0 == "101" ? "start" : nil }
                $0[ProcessRunner.self].run = { executable, _, _, _ in
                    let output = executable == "/bin/ps" ? rows.value : "%5\(PaneInfo.fieldSeparator)100\(PaneInfo.fieldSeparator)/repo\n"
                    return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                let manager = makeWindowManager(tmuxService: tmux)
                var pane = try #require(manager.paneStates["%5"])
                pane.workspaceIdentity = .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                manager.setPaneStatesForPreview([pane])
                _ = manager.reconcileDetectedAgentSessions(detected(path: "/repo"))
                manager.applyState(pluginID: "codex", sessionID: conversation, state: .working, tmuxPane: "%5", projectPath: "/repo")
                for snapshot in [original, original + "202 201 agy\n", original] {
                    rows.setValue(snapshot)
                    let current = try #require(await tmux.detectAgentPanesIfAvailable(
                        processNamesByPlugin: ["codex": ["codex"], "antigravity": ["agy"]], refreshSnapshot: true
                    ))
                    _ = manager.reconcileDetectedAgentSessions(current)
                    #expect(manager.currentAgentBinding(forPane: "%5")?.processID == "101")
                    #expect(manager.paneStates["%5"]?.claudeSessionID == conversation)
                    #expect(manager.paneStates["%5"]?.agentSession?.pluginID == "codex")
                    #expect(manager.paneStates["%5"]?.agentSession?.state == .working)
                }
            }
        }

        @Test("process detection creates, updates, and removes its own session")
        func processOwnedSessionLifecycle() {
            let manager = makeWindowManager()

            #expect(manager.reconcileDetectedAgentSessions(detected()))
            #expect(manager.paneStates["%5"]?.agentSession?.pluginID == "codex")
            #expect(manager.paneStates["%5"]?.agentSession?.detectedProjectPath == "/tmp/project")
            #expect(manager.paneStates["%5"]?.agentSession?.state == .idle)

            #expect(!manager.reconcileDetectedAgentSessions(detected()))

            #expect(manager.reconcileDetectedAgentSessions(detected(path: "/tmp/renamed")))
            #expect(manager.paneStates["%5"]?.agentSession?.detectedProjectPath == "/tmp/renamed")

            #expect(manager.reconcileDetectedAgentSessions([:]))
            #expect(manager.paneStates["%5"]?.agentSession == nil)
            #expect(!manager.reconcileDetectedAgentSessions([:]))
        }

        @Test("plugin state takes ownership from process detection")
        func pluginStateTakesOwnership() {
            let manager = makeWindowManager()
            #expect(manager.reconcileDetectedAgentSessions(detected()))

            manager.applyState(
                pluginID: "claude-code",
                sessionID: "session-1",
                state: .working,
                tmuxPane: "%5",
                projectPath: "/tmp/hook-project"
            )

            #expect(!manager.reconcileDetectedAgentSessions([:]))
            #expect(manager.paneStates["%5"]?.agentSession?.pluginID == "claude-code")
            #expect(manager.paneStates["%5"]?.agentSession?.state == .working)
            #expect(manager.paneStates["%5"]?.agentSession?.detectedProjectPath == "/tmp/hook-project")
        }

        @Test(
            "A verified successor replaces hook-owned state, including a reused PID",
            arguments: ["plugin", "pid", "start"]
        )
        func verifiedSuccessorClearsOldState(change: String) {
            let epoch = LockIsolated("first")
            withDependencies {
                var client = AgentSessionIdentityClient.previewValue
                client.runtimeID = { "\($0):\(epoch.value)" }
                $0[AgentSessionIdentityClient.self] = client
            } operation: {
                let manager = makeWindowManager()
                manager.reconcileDetectedAgentSessions(detected())
                manager.applyState(pluginID: "codex", sessionID: "old-conversation", state: .working, tmuxPane: "%5", projectPath: "/old")
                if change == "start" {
                    epoch.setValue("second")
                }
                let plugin = change == "plugin" ? "claude-code" : "codex"
                let pid = change == "pid" ? "202" : "101"
                manager.reconcileDetectedAgentSessions(detected(pluginID: plugin, processIDs: [pid]))
                #expect(manager.paneStates["%5"]?.agentSession?.pluginID == plugin)
                #expect(manager.paneStates["%5"]?.agentSession?.processRuntimeID == "\(pid):\(epoch.value)")
                #expect(manager.paneStates["%5"]?.agentSession?.state == .idle)
                #expect(manager.paneStates["%5"]?.claudeSessionID == nil)
                #expect(manager.paneStates["%5"]?.telemetry == nil)
            }
        }

        @Test("session end suppresses detection until the old process disappears")
        func endedSessionIsNotResurrected() {
            let manager = makeWindowManager()
            manager.reconcileDetectedAgentSessions(detected())
            manager.applyState(
                pluginID: "codex",
                sessionID: "session-1",
                state: .idle,
                tmuxPane: "%5",
                projectPath: "/tmp/project"
            )

            #expect(manager.endAgentSession(forPane: "%5"))
            #expect(!manager.reconcileDetectedAgentSessions(detected()))
            #expect(manager.paneStates["%5"]?.agentSession == nil)

            // One reliable absent snapshot proves the old process exited and
            // releases the tombstone. A later detection is a new agent process.
            #expect(!manager.reconcileDetectedAgentSessions([:]))
            #expect(manager.reconcileDetectedAgentSessions(detected()))
            #expect(manager.paneStates["%5"]?.agentSession != nil)
        }

        @Test(
            "A new process in the same pane releases suppression without an absent scan",
            arguments: [Set(["202"]), Set(["101", "202"])]
        )
        func quickResume(processIDs: Set<String>) {
            let manager = makeWindowManager()
            manager.reconcileDetectedAgentSessions(detected())
            #expect(manager.endAgentSession(forPane: "%5"))
            #expect(manager.paneStates["%5"]?.agentSession == nil)

            #expect(manager.reconcileDetectedAgentSessions(detected(processIDs: processIDs)))
            #expect(manager.paneStates["%5"]?.agentSession?.pluginID == "codex")
        }

        @Test("An end before the first process scan cannot suppress an unknown future process")
        func endWithoutObservedProcess() {
            let manager = makeWindowManager()
            manager.applyState(
                pluginID: "codex",
                sessionID: "old",
                state: .idle,
                tmuxPane: "%5",
                projectPath: "/tmp/project"
            )
            #expect(manager.endAgentSession(forPane: "%5"))
            #expect(manager.reconcileDetectedAgentSessions(detected(processIDs: ["202"])))
            #expect(manager.paneStates["%5"]?.agentSession?.pluginID == "codex")
        }

        @Test(
            "A fresh command-panel probe bypasses an old cached snapshot",
            arguments: [false, true]
        )
        func freshProcessSnapshot(replacesShell: Bool) async {
            let rows = LockIsolated("100 1 zsh\n101 100 codex\n")
            await withDependencies {
                $0[ProcessRunner.self].run = { @Sendable executable, arguments, _, _ in
                    let output: String
                    if executable == "/bin/ps" {
                        output = rows.value
                    } else if arguments.contains("list-panes") {
                        let separator = String(PaneInfo.fieldSeparator)
                        output = "%5\(separator)100\(separator)/tmp/project\n"
                    } else {
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                let processNames = ["codex": ["codex"]]
                let first = await tmux.detectAgentPanesIfAvailable(processNamesByPlugin: processNames)
                #expect(first?["%5"]?.processIDs == ["101"])
                rows.setValue(replacesShell ? "100 1 codex\n" : "100 1 zsh\n202 100 codex\n")
                let cached = await tmux.detectAgentPanesIfAvailable(processNamesByPlugin: processNames)
                #expect(cached?["%5"]?.processIDs == ["101"])
                let fresh = await tmux.detectAgentPanesIfAvailable(
                    processNamesByPlugin: processNames, refreshSnapshot: true
                )
                #expect(fresh?["%5"]?.processIDs == (replacesShell ? ["100"] : ["202"]))
                let subsequent = await tmux.detectAgentPanesIfAvailable(processNamesByPlugin: processNames)
                #expect(subsequent?["%5"]?.processIDs == fresh?["%5"]?.processIDs)
            }
        }

        @Test("On-demand reconciliation preserves failed probes and publishes only changed identity")
        func onDemandReconciliation() async {
            let available = LockIsolated(false)
            await withDependencies {
                $0[ProcessRunner.self].run = { @Sendable executable, _, _, _ in
                    guard available.value else {
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
                    }
                    let separator = String(PaneInfo.fieldSeparator)
                    let output = executable == "/bin/ps"
                        ? "100 1 zsh\n202 100 codex\n"
                        : "%5\(separator)100\(separator)/tmp/project\n"
                    return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
                }
            } operation: {
                let manager = makeWindowManager(tmuxService: TmuxService(tmuxPath: "/usr/bin/tmux"))
                let updates = LockIsolated(0)
                manager.onAgentProcessReconciliationChanged = { updates.withValue { $0 += 1 } }
                manager.reconcileDetectedAgentSessions(detected())
                manager.endAgentSession(forPane: "%5")
                let names = ["codex": ["codex"]]
                await manager.refreshDetectedAgentSessions(processNamesByPlugin: names, refreshSnapshot: true)
                #expect(manager.paneStates["%5"]?.agentSession == nil)
                #expect(updates.value == 0)
                #expect(!manager.reconcileDetectedAgentSessions(detected()))

                available.setValue(true)
                await manager.refreshDetectedAgentSessions(processNamesByPlugin: names, refreshSnapshot: true)
                #expect(manager.paneStates["%5"]?.agentSession?.pluginID == "codex")
                #expect(updates.value == 1)
                await manager.refreshDetectedAgentSessions(processNamesByPlugin: names, refreshSnapshot: true)
                #expect(updates.value == 1)
                available.setValue(false)
                await manager.refreshDetectedAgentSessions(processNamesByPlugin: names, refreshSnapshot: true)
                #expect(manager.paneStates["%5"]?.agentSession?.pluginID == "codex")
                #expect(updates.value == 1)
            }
        }

        @Test("A slow older background probe cannot replace fresh command-panel identity")
        func concurrentFreshSnapshot() async {
            let calls = LockIsolated(0)
            let started = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            defer {
                started.continuation.finish()
                release.continuation.finish()
            }
            await withDependencies {
                $0[ProcessRunner.self].run = { @Sendable executable, _, _, _ in
                    if executable == "/bin/ps" {
                        let call = calls.withValue { value in
                            value += 1
                            return value
                        }
                        if call == 1 {
                            started.continuation.yield(())
                            for await _ in release.stream {
                                break
                            }
                        }
                        let pid = call == 1 ? "101" : "202"
                        return ProcessResult(
                            exitCode: 0,
                            stdout: Data("100 1 zsh\n\(pid) 100 codex\n".utf8),
                            stderr: Data()
                        )
                    }
                    let separator = String(PaneInfo.fieldSeparator)
                    return ProcessResult(
                        exitCode: 0,
                        stdout: Data("%5\(separator)100\(separator)/tmp/project\n".utf8),
                        stderr: Data()
                    )
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                let names = ["codex": ["codex"]]
                let older = Task { await tmux.detectAgentPanesIfAvailable(processNamesByPlugin: names) }
                for await _ in started.stream {
                    break
                }
                let fresh = await tmux.detectAgentPanesIfAvailable(processNamesByPlugin: names, refreshSnapshot: true)
                #expect(fresh?["%5"]?.processIDs == ["202"])
                release.continuation.yield(())
                let result = await older.value
                #expect(result?["%5"]?.processIDs == ["202"])
                let cached = await tmux.detectAgentPanesIfAvailable(processNamesByPlugin: names)
                #expect(cached?["%5"]?.processIDs == ["202"])
            }
        }

        @Test("Observed Antigravity idle events cannot overwrite Stop completion or stale turns, while still recovering stuck working and cancelled permissions")
        func observedAntigravityIdleProtectsCompletion() throws {
            let conversation = UUID().uuidString
            let agentProcess = PluginIngressPeer.Process(processID: 101, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            let hookProcess = PluginIngressPeer.Process(processID: 202, parentProcessID: 101, userID: 501, startSeconds: 105, startMicroseconds: 0)
            let observedPeer = try #require(PluginIngressPeer.capture(peerPID: 101, userID: 501) { pid in
                pid == 101 ? agentProcess : nil
            })
            let hookPeer = try #require(PluginIngressPeer.capture(peerPID: 202, userID: 501) { pid in
                pid == 202 ? hookProcess : (pid == 101 ? agentProcess : nil)
            })
            try withDependencies {
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in agentProcess.runtimeID }
            } operation: {
                let manager = makeWindowManager()
                var pane = try #require(manager.paneStates["%5"])
                pane.workspaceIdentity = .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                manager.setPaneStatesForPreview([pane])
                _ = manager.reconcileDetectedAgentSessions(detected(pluginID: "antigravity"))
                let binding = try #require(manager.currentAgentBinding(forPane: "%5"))

                // Turn 4 starts working, then finishes with Stop (.doneWorking).
                var startTurn4 = PluginEvent(pluginID: "antigravity", sessionID: conversation, state: .working, tmuxPane: "%5", sourceSequence: 10)
                startTurn4.nativeStateRevision = 4
                #expect(manager.acceptCurrentEvent(startTurn4, binding: binding, peer: hookPeer, nativeConversationID: nil) != nil)
                manager.applyState(pluginID: "antigravity", sessionID: conversation, state: .working, tmuxPane: "%5", projectPath: nil)

                var stopTurn4 = PluginEvent(pluginID: "antigravity", sessionID: conversation, state: .doneWorking(summary: "Finished"), tmuxPane: "%5", sourceSequence: 11)
                stopTurn4.nativeStateRevision = 4
                #expect(manager.acceptCurrentEvent(stopTurn4, binding: binding, peer: hookPeer, nativeConversationID: nil) != nil)
                manager.applyState(pluginID: "antigravity", sessionID: conversation, state: .doneWorking(summary: "Finished"), tmuxPane: "%5", projectPath: nil)
                #expect(manager.pendingSessionCount == 1)

                // A 500ms native-state poll observing idle for the completed turn must be rejected.
                var lateIdleTurn4 = PluginEvent(pluginID: "antigravity", sessionID: conversation, state: .idle, tmuxPane: "%5", sourceSequence: 99)
                lateIdleTurn4.nativeStateRevision = 4
                #expect(manager.acceptCurrentEvent(lateIdleTurn4, binding: binding, peer: observedPeer, nativeConversationID: nil) == nil)
                #expect(manager.paneStates["%5"]?.agentSession?.state == .doneWorking(summary: "Finished"))
                #expect(manager.pendingSessionCount == 1)

                // Once handled (.idle), another idle poll for the same turn is also a no-op.
                #expect(manager.markRoomHandled(paneId: "%5"))
                #expect(manager.acceptCurrentEvent(lateIdleTurn4, binding: binding, peer: observedPeer, nativeConversationID: nil) == nil)

                // Turn 6 starts working; a stale idle poll for turn 4 cannot clobber it.
                var startTurn6 = PluginEvent(pluginID: "antigravity", sessionID: conversation, state: .working, tmuxPane: "%5", sourceSequence: 12)
                startTurn6.nativeStateRevision = 6
                #expect(manager.acceptCurrentEvent(startTurn6, binding: binding, peer: hookPeer, nativeConversationID: nil) != nil)
                manager.applyState(pluginID: "antigravity", sessionID: conversation, state: .working, tmuxPane: "%5", projectPath: nil)
                #expect(manager.acceptCurrentEvent(lateIdleTurn4, binding: binding, peer: observedPeer, nativeConversationID: nil) == nil)

                // If turn 6 gets stuck in .working without Stop, native idle for turn 6 recovers it.
                var idleTurn6 = PluginEvent(pluginID: "antigravity", sessionID: conversation, state: .idle, tmuxPane: "%5", sourceSequence: 100)
                idleTurn6.nativeStateRevision = 6
                #expect(manager.acceptCurrentEvent(idleTurn6, binding: binding, peer: observedPeer, nativeConversationID: nil) != nil)
                manager.applyState(pluginID: "antigravity", sessionID: conversation, state: .idle, tmuxPane: "%5", projectPath: nil)
                #expect(manager.paneStates["%5"]?.agentSession?.state == .idle)

                // If turn 8 cancels a native permission without PostToolUse/Stop, native idle still clears it.
                let permissionState = AgentState.awaitingPermission(.init(title: "Run command", description: "ls"), requestID: "req-8")
                var permTurn8 = PluginEvent(pluginID: "antigravity", sessionID: conversation, state: permissionState, tmuxPane: "%5", sourceSequence: 13)
                permTurn8.nativeStateRevision = 8
                #expect(manager.acceptCurrentEvent(permTurn8, binding: binding, peer: hookPeer, nativeConversationID: nil) != nil)
                manager.applyState(pluginID: "antigravity", sessionID: conversation, state: permissionState, tmuxPane: "%5", projectPath: nil)

                var idleTurn8 = PluginEvent(pluginID: "antigravity", sessionID: conversation, state: .idle, tmuxPane: "%5", sourceSequence: 101)
                idleTurn8.nativeStateRevision = 8
                #expect(manager.acceptCurrentEvent(idleTurn8, binding: binding, peer: observedPeer, nativeConversationID: nil) != nil)
                manager.applyState(pluginID: "antigravity", sessionID: conversation, state: .idle, tmuxPane: "%5", projectPath: nil)
                #expect(manager.paneStates["%5"]?.agentSession?.state == .idle)

                // Explicit hook-originated SessionStart (.idle) remains unaffected even after .doneWorking.
                var stopTurn10 = PluginEvent(pluginID: "antigravity", sessionID: conversation, state: .doneWorking(summary: "Done"), tmuxPane: "%5", sourceSequence: 14)
                stopTurn10.nativeStateRevision = 10
                #expect(manager.acceptCurrentEvent(stopTurn10, binding: binding, peer: hookPeer, nativeConversationID: nil) != nil)
                manager.applyState(pluginID: "antigravity", sessionID: conversation, state: .doneWorking(summary: "Done"), tmuxPane: "%5", projectPath: nil)

                let sessionStart = PluginEvent(pluginID: "antigravity", sessionID: conversation, state: .idle, tmuxPane: "%5", conversationStarted: true, sourceSequence: 15)
                #expect(manager.acceptCurrentEvent(sessionStart, binding: binding, peer: hookPeer, nativeConversationID: nil) != nil)
            }
        }

        @Test("detections for unknown panes are ignored")
        func unknownPaneIsIgnored() {
            let manager = makeWindowManager()
            let unknown = [
                "%99": TmuxService.DetectedAgentPane(path: "/tmp/project", pluginID: "codex", processIDs: ["101"]),
            ]

            #expect(!manager.reconcileDetectedAgentSessions(unknown))
            #expect(manager.paneStates["%99"] == nil)
        }
    }
#endif
