import CtrlxLoopbackTestSupport
import AntigravityPluginCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

private actor StubAntigravitySidecar: PluginCore {
    func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
        guard
            let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
            let event = payload["hookEventName"] as? String,
            let conversation = payload["conversationId"] as? String,
            let turn = payload["nativeTurnID"] as? String,
            let call = payload["toolCall"] as? [String: Any],
            let callID = call["id"] as? String,
            call["name"] as? String == "ask_question" else { return nil }
        let questionID = "\(conversation):\(turn):\(callID)"
        let sequence = payload["sourceSequence"] as? UInt64
        if event == "PreToolUse" {
            return PluginEvent(
                pluginID: AntigravityPluginCore.pluginID,
                sessionID: conversation,
                notification: .init(
                    title: "Antigravity wants answers",
                    body: "Which approach?",
                    isQuestion: true,
                    questionID: questionID,
                    kind: .question
                ),
                tmuxPane: frame.tmuxPane,
                projectPath: payload["cwd"] as? String,
                workflowBridgeVersion: 1,
                sourceSequence: sequence
            )
        }
        if event == "PostToolUse" {
            var resolved = PluginEvent(
                pluginID: AntigravityPluginCore.pluginID,
                sessionID: conversation,
                tmuxPane: frame.tmuxPane,
                projectPath: payload["cwd"] as? String,
                workflowBridgeVersion: 1,
                sourceSequence: sequence
            )
            resolved.resolvedQuestionIDs = [questionID]
            return resolved
        }
        return nil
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

private actor AntigravityChatRespondHost: PluginHost {
    var lines: [String]
    var sentKeys: [[PluginTmuxKey]] = []
    var capturedContexts: [(requestID: String?, pendingQuestion: Bool)] = []

    init(_ lines: [String]) {
        self.lines = lines
    }

    func terminalSnapshot(paneID _: String) -> [String]? {
        lines
    }

    func sendKeys(sessionID _: String, _ keys: [PluginTmuxKey]) {
        sentKeys.append(keys)
        if let context = PluginResponseContext.current {
            capturedContexts.append((context.requestID, context.pendingQuestion))
        }
    }

    func setProjects(_: [AgentProject]) { }
    func emit(_: PluginEvent) { }
    func sendText(sessionID _: String, _: String) { }
    func log(_: LogLine) { }
}

@MainActor
@Suite(.serialized)
struct AgentChatRespondTests {
    @Test
    func antigravityOpenFormQuestionDeliversThroughChatRespond() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-chat-respond-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = WorkspacePaneIdentity(serverID: "123:456", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let conversationID = UUID().uuidString
        let requestID = "\(conversationID):step-0:call-1"
        let hostID = UUID()
        let initialPane = PaneState(
            paneId: "%0",
            sessionName: "work",
            tmuxWindowId: "@1",
            currentPath: "/repo",
            agentSession: .init(paneId: "%0", pluginID: "antigravity"),
            claudeSessionID: conversationID,
            workspaceIdentity: workspace
        )
        let proof = try AgentSessionIdentity(source: #require(AgentForkSource(pane: initialPane)), processID: "123", runtimeID: "runtime")
        let stored = LockIsolated<AgentSessionIdentity?>(proof)
        let separator = String(PaneInfo.fieldSeparator)
        let row = ["%0", "work", "0", "0", "agy", "/repo", "80", "24", "1", "", "", "", "1", "", "", "", "@1", workspace.serverID, workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString, "$1"].joined(separator: separator)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].load = { _ in stored.value }
            $0[AgentSessionIdentityClient.self].save = {
                stored.setValue($0)
                return true
            }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/agy", arguments: [], version: "agy 1.6.1")
            }
            $0[ProcessRunner.self] = .previewValue
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n123 100 agy"
                } else if arguments.last?.contains("#{pane_pid}") == true {
                    output = ["%0", "100", "/repo"].joined(separator: separator)
                } else if arguments.contains("list-panes") || arguments.contains("display-message") {
                    output = row
                } else {
                    throw AgentWorkflowError("Unexpected command: \(arguments)")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/test/tmux"
            settings.tmuxSocket = "/private-test"
            let coordinator = AppCoordinator(settings: settings)
            let gate = AgentWorkflowInputGate()
            coordinator.tmuxService.workflowInputGate = gate

            let core = AntigravityPluginCore(sidecar: StubAntigravitySidecar())
            let pluginHost = AntigravityChatRespondHost([
                "Question",
                "Question 1/1: Which approach?",
                "> 1. Simple",
                "  2. Detailed",
                "↑/↓ Navigate · esc Skip",
            ])
            try await core.initialize(
                .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: Data(), marketplaceSource: root),
                host: pluginHost
            )
            defer { Task { await core.shutdown() } }

            let registry = PluginRegistry()
            registry.installCoreForTesting("antigravity", core: core)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([initialPane])
            await coordinator.windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: registry.processNamesByPlugin,
                refreshSnapshot: true
            )

            let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
            }
            coordinator.agentRuntimeCatalog = catalog
            coordinator.agentWorkflowStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflows.json"), hostID: hostID, inputGate: gate)
            let writer = AgentInputWriter(gate: gate, inspect: { $0 }, submit: { _, _, _, _, _ in
                throw AgentWorkflowError("Unexpected prompt write")
            })
            coordinator.agentMessages = AgentMessageService(
                store: .init(directory: root.appendingPathComponent("messages")),
                catalog: catalog,
                writer: writer,
                temporaryDirectory: root.appendingPathComponent("input"),
                inspect: { $0 },
                occupied: { _ in nil },
                provider: { _ in nil },
                onFailure: { _ in }
            )
            defer {
                coordinator.agentMessages = nil
                coordinator.agentRuntimeCatalog = nil
            }

            let emitted = LockIsolated<[PluginEvent]>([])
            let dispatcher = PluginEventDispatcher(
                onState: { pluginID, sessionID, state, tmuxPane, projectPath, permissionMode in
                    await coordinator.windowManager.applyState(
                        pluginID: pluginID,
                        sessionID: sessionID,
                        state: state,
                        tmuxPane: tmuxPane,
                        projectPath: projectPath,
                        permissionMode: permissionMode
                    )
                },
                onQuestions: { event in
                    await coordinator.windowManager.applyQuestions(event)
                }
            )
            let prePayload: [String: Any] = [
                "hookEventName": "PreToolUse",
                "sourceSequence": UInt64(10),
                "conversationId": conversationID,
                "nativeTurnID": "step-0",
                "cwd": "/repo",
                "toolCall": [
                    "id": "call-1",
                    "name": "ask_question",
                    "args": [
                        "questions": [[
                            "question": "Which approach?",
                            "options": ["Simple", "Detailed"],
                            "is_multi_select": false,
                        ]],
                    ],
                ],
            ]
            let preFrame = try IngressFrame(
                pluginID: "antigravity",
                context: ["TMUX_PANE": "%0", "CTRLX_INGRESS_ACK": "1", "CTRLX_WORKFLOW_VERSION": "1"],
                payload: JSONSerialization.data(withJSONObject: prePayload)
            )
            let deferred = await core.deferIngress(preFrame) { event in
                await dispatcher.dispatch(event)
                emitted.withValue { $0.append(event) }
            }
            #expect(deferred)
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while emitted.value.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(emitted.value.count == 1)

            // Antigravity native ask_question populates BOTH openForm and pendingQuestionIDs.
            let paneAfterQuestion = try #require(coordinator.windowManager.paneStates["%0"])
            #expect(paneAfterQuestion.agentSession?.state.openForm?.requestID == requestID)
            #expect(paneAfterQuestion.agentSession?.pendingQuestionIDs == [requestID])

            let target = AgentChatTarget(workspacePane: workspace, pluginID: "antigravity", conversationID: conversationID)
            let before = try await coordinator.handleAgentChat(.init(.snapshot(endingBefore: nil), target: target, expectedHostID: hostID, controlsOnly: true))
            let beforeSnapshot = try #require(before.snapshot)
            #expect(beforeSnapshot.form?.requestID == requestID)
            #expect(beforeSnapshot.pendingQuestionCount == 1)
            #expect(beforeSnapshot.questionForms == nil)

            let answer = AgentResponse.askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o1"])])
            let respondRequest = ManageAgentChat(
                .respond(requestID: requestID, response: answer),
                target: target,
                expectedHostID: hostID,
                expectedInstance: beforeSnapshot.instance,
                controlsOnly: true,
                observesHistory: true
            )
            let wire = try JSONDecoder().decode(ManageAgentChat.self, from: JSONEncoder().encode(respondRequest))
            let response = try await coordinator.handleAgentChat(wire)
            #expect(response.snapshot != nil)
            #expect(await pluginHost.sentKeys == [[.down, .delay(50), .enter]])
            let contexts = await pluginHost.capturedContexts
            #expect(contexts.count == 1)
            #expect(contexts.first?.requestID == requestID)
            #expect(contexts.first?.pendingQuestion == false)

            // Before PostToolUse clears the form, a conflicting answer from another Viewer must fail
            // without sending keys, while an identical retry remains idempotent.
            let conflictingAnswer = AgentResponse.askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o0"])])
            do {
                _ = try await coordinator.handleAgentChat(.init(
                    .respond(requestID: requestID, response: conflictingAnswer),
                    target: target,
                    expectedHostID: hostID,
                    expectedInstance: beforeSnapshot.instance,
                    controlsOnly: true,
                    observesHistory: true
                ))
                Issue.record("Expected conflict error when submitting a different answer before PostToolUse")
            } catch {
                #expect(error.localizedDescription.contains("already answered with a different response"))
            }
            #expect(await pluginHost.sentKeys.count == 1)

            let idempotentRetry = try await coordinator.handleAgentChat(wire)
            #expect(idempotentRetry.snapshot != nil)
            #expect(await pluginHost.sentKeys.count == 1)

            // PostToolUse clears both openForm and pendingQuestionIDs.
            let postPayload: [String: Any] = [
                "hookEventName": "PostToolUse",
                "sourceSequence": UInt64(11),
                "conversationId": conversationID,
                "nativeTurnID": "step-0",
                "cwd": "/repo",
                "toolCall": ["id": "call-1", "name": "ask_question"],
            ]
            let postFrame = try IngressFrame(
                pluginID: "antigravity",
                context: ["TMUX_PANE": "%0", "CTRLX_INGRESS_ACK": "1", "CTRLX_WORKFLOW_VERSION": "1"],
                payload: JSONSerialization.data(withJSONObject: postPayload)
            )
            _ = await core.deferIngress(postFrame) { event in
                await dispatcher.dispatch(event)
            }
            #expect(coordinator.windowManager.paneStates["%0"]?.agentSession?.state.openForm == nil)
            #expect(coordinator.windowManager.paneStates["%0"]?.agentSession?.pendingQuestionIDs == nil)
            await core.shutdown()
        }
    }

    @Test
    func antigravityPendingQuestionWithoutOpenFormStillRequiresTerminal() async {
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let workspace = WorkspacePaneIdentity(serverID: "123:456", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let requestID = "conv:step-0:call-1"
            let hostID = UUID()
            var session = AgentSession(paneId: "%0", pluginID: "antigravity", state: .working)
            session.recordQuestion(requestID)
            let pane = PaneState(
                paneId: "%0",
                sessionName: "work",
                tmuxWindowId: "@1",
                currentPath: "/repo",
                agentSession: session,
                claudeSessionID: "conv",
                workspaceIdentity: workspace
            )
            let coordinator = AppCoordinator()
            coordinator.pluginRegistry = PluginRegistry()
            coordinator.windowManager.setPaneStatesForPreview([pane])
            let instance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "antigravity",
                processID: 123,
                processRuntimeID: "runtime",
                workspacePane: workspace,
                paneID: "%0",
                conversationID: "conv",
                displayName: "work",
                workingDirectory: "/repo",
                capabilities: nil,
                readiness: .awaitingHuman
            )
            do {
                try await coordinator.performChatRespond(
                    requestID: requestID,
                    value: .askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o0"])]),
                    current: instance
                )
                Issue.record("Expected terminal-only error when Antigravity has no openForm")
            } catch {
                #expect(error.localizedDescription == "This Agent cannot answer questions in Chat. Open its terminal.")
            }
        }
    }

    @Test
    func codexWorkingPendingQuestionRoutesToAnswerChatQuestionAndRespectsOpenForm() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-chat-respond-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = WorkspacePaneIdentity(serverID: "123:456", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let conversationID = "codex-session"
        let requestID = "\(conversationID):call-1"
        let hostID = UUID()
        let separator = String(PaneInfo.fieldSeparator)
        let color = "\u{1b}[48;2;57;57;57m"
        let draftState = LockIsolated<String?>(nil)
        let submitted = LockIsolated(false)
        let captureScreen: @Sendable () -> String = {
            if submitted.value {
                let rows = ["Ordinary Agent history", "", "  Working...", ""]
                return ["69", "\(rows.count)", "0", "2", "1", "1", "0", "codex"].joined(separator: separator) + "\n" + rows.joined(separator: "\n")
            }
            let inputLine = draftState.value.map { "\(color)\u{1b}[2K  \($0)" } ?? "\(color)\u{1b}[2K  \u{1b}[2mType your answer\u{1b}[22m"
            let rows = [
                "Ordinary Agent history",
                "",
                color + "\u{1b}[2K  Share details.",
                color + "\u{1b}[2K",
                inputLine,
                color + "\u{1b}[2K",
                color + "\u{1b}[2K  enter submit   ⌃] skip   ⇧→ main prompt",
                "\u{1b}[0m\u{1b}[2K",
            ]
            return ["69", "\(rows.count)", "2", "4", "1", "1", "0", "codex"].joined(separator: separator) + "\n" + rows.joined(separator: "\n")
        }
        let sentCommands = LockIsolated<[[String]]>([])

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[ProcessRunner.self] = .previewValue
            let row = ["%0", "work", "0", "0", "codex", "/repo", "69", "8", "1", "", "", "", "1", "", "", "", "@1", workspace.serverID, workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString, "$1"].joined(separator: separator)
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex".utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    return .init(exitCode: 0, stdout: Data(captureScreen().utf8), stderr: Data())
                }
                if arguments.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data(["%0", "100", "/repo"].joined(separator: separator).utf8), stderr: Data())
                }
                if arguments.contains("list-panes") || arguments.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                }
                throw AgentWorkflowError("Unexpected command: \(arguments)")
            }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                sentCommands.withValue { $0.append(arguments) }
                let joined = arguments.joined(separator: " ")
                if
                    let start = joined.range(of: "\u{1b}[200~")?.upperBound,
                    let end = joined[start...].range(of: "\u{1b}[201~")?.lowerBound {
                    draftState.setValue(String(joined[start..<end]))
                } else if joined.contains("Enter") {
                    submitted.setValue(true)
                }
                try await launch { }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/test/tmux"
            settings.tmuxSocket = "/private-test"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()

            let registry = PluginRegistry()
            let codexSettings = CodexSettings(exportTelemetry: false)
            try await registry.enable(
                "codex",
                host: MockPluginHost(),
                env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: JSONEncoder().encode(codexSettings), marketplaceSource: root)
            )
            defer { Task { await registry.disable("codex") } }
            let codexCore = try #require(registry.core("codex") as? CodexPluginCore)
            coordinator.pluginRegistry = registry

            let framePayload: [String: Any] = [
                "hook_event_name": "PreToolUse",
                "session_id": conversationID,
                "tool_name": "request_user_input_async",
                "tool_use_id": "call-1",
                "cwd": "/repo",
                "tool_input": [
                    "questions": [["title": "Share details."]],
                ],
            ]
            let frame = try IngressFrame(
                pluginID: "codex",
                context: ["TMUX_PANE": "%0"],
                payload: JSONSerialization.data(withJSONObject: framePayload)
            )
            let event = try #require(await codexCore.handleIngress(frame))
            #expect(event.state == nil)
            #expect(event.notification?.questionID == requestID)

            var session = AgentSession(paneId: "%0", pluginID: "codex", state: .working)
            session.processRuntimeID = "runtime"
            session.recordQuestion(requestID)
            let pane = PaneState(
                paneId: "%0",
                sessionName: "work",
                tmuxWindowId: "@1",
                currentPath: "/repo",
                agentSession: session,
                claudeSessionID: conversationID,
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            await coordinator.windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: registry.processNamesByPlugin,
                refreshSnapshot: true
            )
            coordinator.windowManager.applyQuestions(event)

            let instance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 123,
                processRuntimeID: "runtime",
                workspacePane: workspace,
                paneID: "%0",
                conversationID: conversationID,
                displayName: "work",
                workingDirectory: "/repo",
                capabilities: nil,
                readiness: .awaitingHuman
            )

            try await coordinator.performChatRespond(
                requestID: requestID,
                value: .askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "Codex answer")]),
                current: instance
            )
            let joined = sentCommands.value.map { $0.joined(separator: " ") }.joined(separator: "\n")
            #expect(joined.contains("Codex answer"))
            #expect(joined.contains("Enter"))

            // When a blocking openForm is active on the pane, pendingQuestionIDs must not bypass openForm.
            var blockedPane = pane
            blockedPane.agentSession?.state = .awaitingPermission(.init(title: "Run", description: "Allow?"), requestID: "perm-1")
            coordinator.windowManager.setPaneStatesForPreview([blockedPane])
            let countBeforeBlocked = sentCommands.value.count
            do {
                try await coordinator.performChatRespond(
                    requestID: requestID,
                    value: .askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "Stale")]),
                    current: instance
                )
                Issue.record("Expected stale question rejection while openForm is active")
            } catch {
                #expect(error.localizedDescription == "This question or approval is no longer active. Refresh before answering.")
            }
            #expect(sentCommands.value.count == countBeforeBlocked)
        }
    }

    @Test
    func codexDetachedUnshadedPendingQuestionExpandsAndSubmitsInPlace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-detached-orbie-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = WorkspacePaneIdentity(serverID: "123:456", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let conversationID = "codex-orbie-session"
        let requestID = "\(conversationID):call-orbie"
        let hostID = UUID()
        let separator = String(PaneInfo.fieldSeparator)
        let question = "如果手边有报价单，能发张照片，或补充两套各多少钱、换前轮还是后轮或四轮、第一套哪个品牌是盘哪个是片吗？有产品型号更好，车牌和车架号可遮住。我先按现有信息查。"
        let width = 120
        let height = 25
        let rule = "\u{1b}[38;2;128;128;128m" + String(repeating: "─", count: width) + "\u{1b}[0m"
        let expandedState = LockIsolated(false)
        let draftState = LockIsolated<String?>(nil)
        let submitted = LockIsolated(false)
        let tick = LockIsolated(0)

        let captureScreen: @Sendable () -> String = {
            let seconds = tick.withValue { value -> Int in
                value += 1
                return value
            }
            var rows = Array(repeating: "", count: height)
            rows[4] = "\u{1b}[48;2;68;68;68m" + String(repeating: " ", count: width)
            rows[5] = "\u{1b}[1;2m\u{1b}[38;2;238;238;238m› \u{1b}[0m\u{1b}[38;2;238;238;238m\u{1b}[48;2;68;68;68mhello\u{1b}[39m" + String(repeating: " ", count: width - 7)
            rows[11] = "\u{1b}[1m\u{1b}[38;2;138;138;138m•\u{1b}[0m \u{1b}[2mWorking\u{1b}[0m \u{1b}[2m(\(seconds)s • \u{1b}[0;1mesc\u{1b}[0;2m to interrupt)\u{1b}[0m"
            if submitted.value {
                rows[16] = rule
                rows[17] = "\u{1b}[1m\u{1b}[39m›\u{1b}[0m \u{1b}[2mAsk Codex to do anything\u{1b}[0m"
                rows[18] = rule
                return ["\(width)", "\(height)", "2", "17", "1", "1", "0", "codex"].joined(separator: separator) + "\n" + rows.joined(separator: "\n")
            }
            if !expandedState.value {
                rows[13] = "\u{1b}[2m• \u{1b}[0mQueued follow-up inputs"
                rows[14] = "  ? 1 question"
                rows[15] = "    ⇧← to answer"
                rows[16] = rule
                rows[17] = "\u{1b}[1m\u{1b}[39m›\u{1b}[0m \u{1b}[2mAsk Codex to do anything\u{1b}[0m"
                rows[18] = rule
                rows[19] = "  GPT-6.3 Astra default · /repo"
                rows[20] = "  ← for agents · ? for shortcuts"
                return ["\(width)", "\(height)", "2", "17", "1", "1", "0", "codex"].joined(separator: separator) + "\n" + rows.joined(separator: "\n")
            }
            rows[13] = "\u{1b}[2m• \u{1b}[0mQueued follow-up inputs"
            rows[15] = "  \u{1b}[38;2;99;168;248m如果手边有报价单，能发张照片，或补充两套各多少钱、换前轮还是后轮或四轮、第一套哪个品牌是盘哪个是片吗？有产品型号更\u{1b}[39m"
            rows[16] = "  \u{1b}[38;2;99;168;248m好，车牌和车架号可遮住。我先按现有信息查。\u{1b}[39m"
            let cursorX: Int
            if let draft = draftState.value {
                rows[18] = "  \(draft)"
                cursorX = 2 + draft.count * 2
            } else {
                rows[18] = "  \u{1b}[2mType your answer\u{1b}[0m"
                cursorX = 2
            }
            rows[20] = "  \u{1b}[1menter\u{1b}[0m submit   \u{1b}[1m⌃]\u{1b}[0m skip   \u{1b}[1m⇧→\u{1b}[0m main prompt"
            return ["\(width)", "\(height)", "\(cursorX)", "18", "1", "1", "0", "codex"].joined(separator: separator) + "\n" + rows.joined(separator: "\n")
        }
        let sentCommands = LockIsolated<[[String]]>([])

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[ProcessRunner.self] = .previewValue
            let row = ["%0", "Orbie", "0", "0", "codex", "/repo", "\(width)", "\(height)", "1", "", "", "", "1", "", "", "", "@1", workspace.serverID, workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString, "$1"].joined(separator: separator)
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex".utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    return .init(exitCode: 0, stdout: Data(captureScreen().utf8), stderr: Data())
                }
                if arguments.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data(["%0", "100", "/repo"].joined(separator: separator).utf8), stderr: Data())
                }
                if arguments.contains("list-panes") || arguments.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                }
                throw AgentWorkflowError("Unexpected command: \(arguments)")
            }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                sentCommands.withValue { $0.append(arguments) }
                let joined = arguments.joined(separator: " ")
                if joined.contains("S-Left") {
                    expandedState.setValue(true)
                } else if
                    let start = joined.range(of: "\u{1b}[200~")?.upperBound,
                    let end = joined[start...].range(of: "\u{1b}[201~")?.lowerBound {
                    draftState.setValue(String(joined[start..<end]))
                } else if joined.contains("Enter") {
                    submitted.setValue(true)
                }
                try await launch { }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/test/tmux"
            settings.tmuxSocket = "/private-test"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()

            let registry = PluginRegistry()
            let codexSettings = CodexSettings(exportTelemetry: false)
            try await registry.enable(
                "codex",
                host: MockPluginHost(),
                env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: JSONEncoder().encode(codexSettings), marketplaceSource: root)
            )
            defer { Task { await registry.disable("codex") } }
            let codexCore = try #require(registry.core("codex") as? CodexPluginCore)
            coordinator.pluginRegistry = registry

            let framePayload: [String: Any] = [
                "hook_event_name": "PreToolUse",
                "session_id": conversationID,
                "tool_name": "request_user_input_async",
                "tool_use_id": "call-orbie",
                "cwd": "/repo",
                "tool_input": [
                    "questions": [["title": question]],
                ],
            ]
            let frame = try IngressFrame(
                pluginID: "codex",
                context: ["TMUX_PANE": "%0"],
                payload: JSONSerialization.data(withJSONObject: framePayload)
            )
            let event = try #require(await codexCore.handleIngress(frame))
            #expect(event.notification?.questionID == requestID)

            var session = AgentSession(paneId: "%0", pluginID: "codex", state: .working)
            session.processRuntimeID = "runtime"
            session.recordQuestion(requestID)
            let pane = PaneState(
                paneId: "%0",
                sessionName: "Orbie",
                tmuxWindowId: "@1",
                currentPath: "/repo",
                agentSession: session,
                claudeSessionID: conversationID,
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            await coordinator.windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: registry.processNamesByPlugin,
                refreshSnapshot: true
            )
            coordinator.windowManager.applyQuestions(event)

            let instance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 123,
                processRuntimeID: "runtime",
                workspacePane: workspace,
                paneID: "%0",
                conversationID: conversationID,
                displayName: "Orbie",
                workingDirectory: "/repo",
                capabilities: nil,
                readiness: .awaitingHuman
            )

            try await coordinator.performChatRespond(
                requestID: requestID,
                value: .askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "不用考虑报价")]),
                current: instance
            )
            let commands = sentCommands.value.map { $0.joined(separator: " ") }
            #expect(commands.count == 3)
            #expect(commands[0].contains("S-Left"))
            #expect(commands[1].contains("\u{1b}[200~不用考虑报价\u{1b}[201~"))
            #expect(commands[2].contains("Enter"))
        }
    }

    @Test(arguments: [false, true])
    func codexCollapsedPreSendGuardRejectsQueueOrShortcutChangeAndAllowsTimerTicks(shaded: Bool) async throws {
        enum Mutation {
            case queueCountChanged
            case shortcutChanged
            case timerTickOnly
        }
        for mutation in [Mutation.queueCountChanged, .shortcutChanged, .timerTickOnly] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-presend-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let workspace = WorkspacePaneIdentity(serverID: "123:456", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let conversationID = "codex-presend-session"
            let requestID = "\(conversationID):call-presend"
            let hostID = UUID()
            let separator = String(PaneInfo.fieldSeparator)
            let width = 80
            let height = 16
            let rule = "\u{1b}[38;2;128;128;128m" + String(repeating: "─", count: width) + "\u{1b}[0m"
            let bg = "\u{1b}[48;2;57;57;57m"
            let captureCount = LockIsolated(0)
            let expandedState = LockIsolated(false)
            let draftState = LockIsolated<String?>(nil)
            let submitted = LockIsolated(false)

            let captureScreen: @Sendable () -> String = {
                let step = captureCount.withValue { value -> Int in
                    value += 1
                    return value
                }
                var rows = Array(repeating: "", count: height)
                rows[2] = "• Working (\(step)s • esc to interrupt)"
                if submitted.value {
                    rows[8] = "  Done"
                    return ["\(width)", "\(height)", "2", "8", "1", "1", "0", "codex"].joined(separator: separator) + "\n" + rows.joined(separator: "\n")
                }
                if expandedState.value {
                    if shaded {
                        rows[5] = bg + "\u{1b}[2K  Share details."
                        rows[6] = bg + "\u{1b}[2K"
                        rows[7] = draftState.value.map { "\(bg)\u{1b}[2K  \($0)" } ?? "\(bg)\u{1b}[2K  \u{1b}[2mType your answer\u{1b}[22m"
                        rows[8] = bg + "\u{1b}[2K"
                        rows[9] = bg + "\u{1b}[2K  enter submit   ⌃] skip   ⇧→ main prompt"
                        rows[10] = "\u{1b}[0m\u{1b}[2K"
                    } else {
                        rows[4] = "• Queued follow-up inputs"
                        rows[5] = "  Share details."
                        rows[7] = draftState.value.map { "  \($0)" } ?? "  \u{1b}[2mType your answer\u{1b}[0m"
                        rows[9] = "  enter submit   ⌃] skip   ⇧→ main prompt"
                    }
                    let cursorX = draftState.value.map { 2 + $0.count } ?? 2
                    return ["\(width)", "\(height)", "\(cursorX)", "7", "1", "1", "0", "codex"].joined(separator: separator) + "\n" + rows.joined(separator: "\n")
                }

                // Collapsed composer: first capture matches 1 question; second capture (inside send recheck) applies mutation.
                rows[4] = "• Queued follow-up inputs"
                if step >= 2 {
                    switch mutation {
                    case .queueCountChanged:
                        rows[5] = "  ? 2 questions · 15s"
                        rows[6] = "    ⇧← to answer"
                    case .shortcutChanged:
                        rows[5] = "  ? 1 question · 15s"
                        rows[6] = "    ⌃⇧← to answer"
                    case .timerTickOnly:
                        rows[5] = "  ? 1 question · 15s"
                        rows[6] = "    ⇧← to answer"
                    }
                } else {
                    rows[5] = "  ? 1 question · 14s"
                    rows[6] = "    ⇧← to answer"
                }
                if shaded {
                    rows[8] = bg + "\u{1b}[2K"
                    rows[9] = bg + "\u{1b}[2K› \u{1b}[2mAsk Codex to do anything\u{1b}[22m"
                    rows[10] = bg + "\u{1b}[2K"
                    rows[11] = "\u{1b}[0m\u{1b}[2K"
                } else {
                    rows[8] = rule
                    rows[9] = "› \u{1b}[2mAsk Codex to do anything\u{1b}[0m"
                    rows[10] = rule
                }
                return ["\(width)", "\(height)", "2", "9", "1", "1", "0", "codex"].joined(separator: separator) + "\n" + rows.joined(separator: "\n")
            }
            let sentCommands = LockIsolated<[[String]]>([])

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[LoginItemService.self] = .previewValue
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AgentSessionIdentityClient.self] = .previewValue
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
                $0[ProcessRunner.self] = .previewValue
                let row = ["%0", "Orbie", "0", "0", "codex", "/repo", "\(width)", "\(height)", "1", "", "", "", "1", "", "", "", "@1", workspace.serverID, workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString, "$1"].joined(separator: separator)
                $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                    if executable == "/bin/ps" {
                        return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex".utf8), stderr: Data())
                    }
                    if arguments.joined(separator: " ").contains("capture-pane") {
                        return .init(exitCode: 0, stdout: Data(captureScreen().utf8), stderr: Data())
                    }
                    if arguments.last?.contains("#{pane_pid}") == true {
                        return .init(exitCode: 0, stdout: Data(["%0", "100", "/repo"].joined(separator: separator).utf8), stderr: Data())
                    }
                    if arguments.contains("list-panes") || arguments.contains("display-message") {
                        return .init(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                    }
                    throw AgentWorkflowError("Unexpected command: \(arguments)")
                }
                $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                    sentCommands.withValue { $0.append(arguments) }
                    let joined = arguments.joined(separator: " ")
                    if joined.contains("S-Left") {
                        expandedState.setValue(true)
                    } else if
                        let start = joined.range(of: "\u{1b}[200~")?.upperBound,
                        let end = joined[start...].range(of: "\u{1b}[201~")?.lowerBound {
                        draftState.setValue(String(joined[start..<end]))
                    } else if joined.contains("Enter") {
                        submitted.setValue(true)
                    }
                    try await launch { }
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let settings = AppSettings()
                settings.tmuxPath = "/test/tmux"
                settings.tmuxSocket = "/private-test"
                let coordinator = AppCoordinator(settings: settings)
                coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()

                let registry = PluginRegistry()
                let codexSettings = CodexSettings(exportTelemetry: false)
                try await registry.enable(
                    "codex",
                    host: MockPluginHost(),
                    env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: JSONEncoder().encode(codexSettings), marketplaceSource: root)
                )
                defer { Task { await registry.disable("codex") } }
                let codexCore = try #require(registry.core("codex") as? CodexPluginCore)
                coordinator.pluginRegistry = registry

                let framePayload: [String: Any] = [
                    "hook_event_name": "PreToolUse",
                    "session_id": conversationID,
                    "tool_name": "request_user_input_async",
                    "tool_use_id": "call-presend",
                    "cwd": "/repo",
                    "tool_input": ["questions": [["title": "Share details."]]],
                ]
                let frame = try IngressFrame(
                    pluginID: "codex",
                    context: ["TMUX_PANE": "%0"],
                    payload: JSONSerialization.data(withJSONObject: framePayload)
                )
                let event = try #require(await codexCore.handleIngress(frame))

                var session = AgentSession(paneId: "%0", pluginID: "codex", state: .working)
                session.processRuntimeID = "runtime"
                session.recordQuestion(requestID)
                let pane = PaneState(
                    paneId: "%0",
                    sessionName: "Orbie",
                    tmuxWindowId: "@1",
                    currentPath: "/repo",
                    agentSession: session,
                    claudeSessionID: conversationID,
                    workspaceIdentity: workspace
                )
                coordinator.windowManager.setPaneStatesForPreview([pane])
                await coordinator.windowManager.refreshDetectedAgentSessions(
                    processNamesByPlugin: registry.processNamesByPlugin,
                    refreshSnapshot: true
                )
                coordinator.windowManager.applyQuestions(event)

                let instance = AgentWorkflowInstance(
                    hostID: hostID,
                    pluginID: "codex",
                    processID: 123,
                    processRuntimeID: "runtime",
                    workspacePane: workspace,
                    paneID: "%0",
                    conversationID: conversationID,
                    displayName: "Orbie",
                    workingDirectory: "/repo",
                    capabilities: nil,
                    readiness: .awaitingHuman
                )

                switch mutation {
                case .queueCountChanged, .shortcutChanged:
                    do {
                        try await coordinator.performChatRespond(
                            requestID: requestID,
                            value: .askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "Answer")]),
                            current: instance
                        )
                        Issue.record("Expected collapsed pre-send rejection for \(mutation)")
                    } catch {
                        #expect(error.localizedDescription == "The question changed before delivery. Check its terminal before trying again.")
                    }
                    #expect(sentCommands.value.isEmpty)
                case .timerTickOnly:
                    try await coordinator.performChatRespond(
                        requestID: requestID,
                        value: .askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "Answer")]),
                        current: instance
                    )
                    let commands = sentCommands.value.map { $0.joined(separator: " ") }
                    #expect(commands.count == 3)
                    #expect(commands[0].contains("S-Left"))
                    #expect(commands[1].contains("\u{1b}[200~Answer\u{1b}[201~"))
                    #expect(commands[2].contains("Enter"))
                }
            }
        }
    }

    @Test
    func codexDetachedNarrowTerminalExpandsAndSubmitsWrappedHeader() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-narrow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = WorkspacePaneIdentity(serverID: "123:456", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let conversationID = "codex-narrow-session"
        let requestID = "\(conversationID):call-narrow"
        let hostID = UUID()
        let separator = String(PaneInfo.fieldSeparator)
        let width = 24
        let height = 18
        let rule = String(repeating: "─", count: width)
        let expandedState = LockIsolated(false)
        let draftState = LockIsolated<String?>(nil)
        let submitted = LockIsolated(false)

        let captureScreen: @Sendable () -> String = {
            var rows = Array(repeating: "", count: height)
            rows[1] = "• Working (1s)"
            if submitted.value {
                rows[10] = rule
                rows[11] = "›"
                rows[12] = rule
                return ["\(width)", "\(height)", "2", "11", "1", "1", "0", "codex"].joined(separator: separator) + "\n" + rows.joined(separator: "\n")
            }
            if !expandedState.value {
                rows[4] = "• Queued follow-up"
                rows[5] = "  inputs"
                rows[6] = "  ? 1 question"
                rows[7] = "    ⇧← to answer"
                rows[8] = rule
                rows[9] = "› "
                rows[10] = rule
                return ["\(width)", "\(height)", "2", "9", "1", "1", "0", "codex"].joined(separator: separator) + "\n" + rows.joined(separator: "\n")
            }
            rows[4] = "• Queued follow-up"
            rows[5] = "  inputs"
            rows[7] = "  Share details."
            let cursorX: Int
            if let draft = draftState.value {
                rows[9] = "  \(draft)"
                cursorX = 2 + draft.count
            } else {
                rows[9] = "  \u{1b}[2mType your answer\u{1b}[0m"
                cursorX = 2
            }
            rows[11] = "  enter submit"
            rows[12] = "  ⌃] skip"
            rows[13] = "  ⇧→ main prompt"
            return ["\(width)", "\(height)", "\(cursorX)", "9", "1", "1", "0", "codex"].joined(separator: separator) + "\n" + rows.joined(separator: "\n")
        }
        let sentCommands = LockIsolated<[[String]]>([])

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[ProcessRunner.self] = .previewValue
            let row = ["%0", "Orbie", "0", "0", "codex", "/repo", "\(width)", "\(height)", "1", "", "", "", "1", "", "", "", "@1", workspace.serverID, workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString, "$1"].joined(separator: separator)
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex".utf8), stderr: Data())
                }
                if arguments.joined(separator: " ").contains("capture-pane") {
                    return .init(exitCode: 0, stdout: Data(captureScreen().utf8), stderr: Data())
                }
                if arguments.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data(["%0", "100", "/repo"].joined(separator: separator).utf8), stderr: Data())
                }
                if arguments.contains("list-panes") || arguments.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                }
                throw AgentWorkflowError("Unexpected command: \(arguments)")
            }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                sentCommands.withValue { $0.append(arguments) }
                let joined = arguments.joined(separator: " ")
                if joined.contains("S-Left") {
                    expandedState.setValue(true)
                } else if
                    let start = joined.range(of: "\u{1b}[200~")?.upperBound,
                    let end = joined[start...].range(of: "\u{1b}[201~")?.lowerBound {
                    draftState.setValue(String(joined[start..<end]))
                } else if joined.contains("Enter") {
                    submitted.setValue(true)
                }
                try await launch { }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/test/tmux"
            settings.tmuxSocket = "/private-test"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()

            let registry = PluginRegistry()
            let codexSettings = CodexSettings(exportTelemetry: false)
            try await registry.enable(
                "codex",
                host: MockPluginHost(),
                env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: JSONEncoder().encode(codexSettings), marketplaceSource: root)
            )
            defer { Task { await registry.disable("codex") } }
            let codexCore = try #require(registry.core("codex") as? CodexPluginCore)
            coordinator.pluginRegistry = registry

            let framePayload: [String: Any] = [
                "hook_event_name": "PreToolUse",
                "session_id": conversationID,
                "tool_name": "request_user_input_async",
                "tool_use_id": "call-narrow",
                "cwd": "/repo",
                "tool_input": ["questions": [["title": "Share details."]]],
            ]
            let frame = try IngressFrame(
                pluginID: "codex",
                context: ["TMUX_PANE": "%0"],
                payload: JSONSerialization.data(withJSONObject: framePayload)
            )
            let event = try #require(await codexCore.handleIngress(frame))

            var session = AgentSession(paneId: "%0", pluginID: "codex", state: .working)
            session.processRuntimeID = "runtime"
            session.recordQuestion(requestID)
            let pane = PaneState(
                paneId: "%0",
                sessionName: "Orbie",
                tmuxWindowId: "@1",
                currentPath: "/repo",
                agentSession: session,
                claudeSessionID: conversationID,
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            await coordinator.windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: registry.processNamesByPlugin,
                refreshSnapshot: true
            )
            coordinator.windowManager.applyQuestions(event)

            let instance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 123,
                processRuntimeID: "runtime",
                workspacePane: workspace,
                paneID: "%0",
                conversationID: conversationID,
                displayName: "Orbie",
                workingDirectory: "/repo",
                capabilities: nil,
                readiness: .awaitingHuman
            )

            try await coordinator.performChatRespond(
                requestID: requestID,
                value: .askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "Done")]),
                current: instance
            )
            let commands = sentCommands.value.map { $0.joined(separator: " ") }
            #expect(commands.count == 3)
            #expect(commands[0].contains("S-Left"))
            #expect(commands[1].contains("\u{1b}[200~Done\u{1b}[201~"))
            #expect(commands[2].contains("Enter"))
        }
    }

    @Test
    func openFormRespondThrowsWhenPluginCoreIsUnavailable() async {
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let workspace = WorkspacePaneIdentity(serverID: "123:456", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let requestID = "conv:step-0:call-1"
            let hostID = UUID()
            let question = AskUserQuestionRequest(questions: [
                .init(id: "q0", question: "Which?", header: "", options: [.init(id: "q0-o0", label: "One", description: "")], multiSelect: false),
            ])
            var session = AgentSession(paneId: "%0", pluginID: "antigravity", state: .awaitingReplies(question, requestID: requestID))
            session.recordQuestion(requestID)
            let pane = PaneState(
                paneId: "%0",
                sessionName: "work",
                tmuxWindowId: "@1",
                currentPath: "/repo",
                agentSession: session,
                claudeSessionID: "conv",
                workspaceIdentity: workspace
            )
            let coordinator = AppCoordinator()
            coordinator.pluginRegistry = PluginRegistry()
            coordinator.windowManager.setPaneStatesForPreview([pane])
            let instance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "antigravity",
                processID: 123,
                processRuntimeID: "runtime",
                workspacePane: workspace,
                paneID: "%0",
                conversationID: "conv",
                displayName: "work",
                workingDirectory: "/repo",
                capabilities: nil,
                readiness: .awaitingHuman
            )
            do {
                try await coordinator.performChatRespond(
                    requestID: requestID,
                    value: .askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o0"])]),
                    current: instance
                )
                Issue.record("Expected failure when owning plugin core is unavailable")
            } catch {
                #expect(error.localizedDescription == "The Agent request or terminal changed before the response was delivered.")
            }
        }
    }

    @Test
    func antigravityChatRespondSurfacesInvalidFreeTextAndHandlesLiveKeystrokeFailures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-chat-live-keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = WorkspacePaneIdentity(serverID: "123:456", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let conversationID = UUID().uuidString
        let hostID = UUID()
        let initialPane = PaneState(
            paneId: "%0",
            sessionName: "work",
            tmuxWindowId: "@1",
            currentPath: "/repo",
            agentSession: .init(paneId: "%0", pluginID: "antigravity"),
            claudeSessionID: conversationID,
            workspaceIdentity: workspace
        )
        let proof = try AgentSessionIdentity(source: #require(AgentForkSource(pane: initialPane)), processID: "123", runtimeID: "runtime")
        let stored = LockIsolated<AgentSessionIdentity?>(proof)
        let separator = String(PaneInfo.fieldSeparator)
        let row = ["%0", "work", "0", "0", "agy", "/repo", "80", "24", "1", "", "", "", "1", "", "", "", "@1", workspace.serverID, workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString, "$1"].joined(separator: separator)
        let terminalLines = [
            "Question",
            "Question 1/1: Which approach?",
            "> 1. Simple",
            "  2. Detailed",
            "↑/↓ Navigate · esc Skip",
        ]
        enum SendMode: Sendable {
            case preLaunchFailure
            case firstBatchGuardRejection
            case secondBatchFailure
            case succeed
        }
        let sendMode = LockIsolated<SendMode>(.succeed)
        let launchAttempts = LockIsolated(0)
        let sentCommands = LockIsolated<[[String]]>([])

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].load = { _ in stored.value }
            $0[AgentSessionIdentityClient.self].save = {
                stored.setValue($0)
                return true
            }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/agy", arguments: [], version: "agy 1.6.1")
            }
            $0[ProcessRunner.self] = .previewValue
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n123 100 agy"
                } else if arguments.last?.contains("#{pane_pid}") == true {
                    output = ["%0", "100", "/repo"].joined(separator: separator)
                } else if arguments.contains("list-panes") || arguments.contains("display-message") {
                    output = row
                } else {
                    throw AgentWorkflowError("Unexpected command: \(arguments)")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                let attempt = launchAttempts.withValue { value -> Int in
                    value += 1
                    return value
                }
                switch sendMode.value {
                case .preLaunchFailure:
                    try await launch {
                        throw ProcessRunnerError.executableNotFound(path: "/test/tmux")
                    }
                    return .init(exitCode: 1, stdout: Data(), stderr: Data())
                case .firstBatchGuardRejection:
                    try await launch { }
                    return .init(exitCode: 0, stdout: Data((WorkspaceTerminalInputGuard.rejection + "\n").utf8), stderr: Data())
                case .secondBatchFailure:
                    try await launch { }
                    sentCommands.withValue { $0.append(arguments) }
                    if attempt == 2 {
                        return .init(exitCode: 1, stdout: Data(), stderr: Data("tmux send failed".utf8))
                    }
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                case .succeed:
                    try await launch { }
                    sentCommands.withValue { $0.append(arguments) }
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/test/tmux"
            settings.tmuxSocket = "/private-test"
            let coordinator = AppCoordinator(settings: settings)
            let gate = AgentWorkflowInputGate()
            coordinator.tmuxService.workflowInputGate = gate

            let dispatcher = PluginEventDispatcher(
                onState: { pluginID, sessionID, state, tmuxPane, projectPath, permissionMode in
                    await coordinator.windowManager.applyState(
                        pluginID: pluginID,
                        sessionID: sessionID,
                        state: state,
                        tmuxPane: tmuxPane,
                        projectPath: projectPath,
                        permissionMode: permissionMode
                    )
                },
                onQuestions: { event in
                    await coordinator.windowManager.applyQuestions(event)
                }
            )
            let liveHost = LivePluginHost(
                pluginID: "antigravity",
                dispatcher: dispatcher,
                logSink: PluginLogSink(logFileURL: root.appendingPathComponent("antigravity.log")),
                onSendKeys: { pluginID, sessionID, keys in
                    _ = await coordinator.handlePluginSendKeys(pluginID: pluginID, sessionID: sessionID, keys: keys)
                },
                onNativeFormKeys: { pluginID, sessionID, keys in
                    await coordinator.handlePluginSendKeys(pluginID: pluginID, sessionID: sessionID, keys: keys)
                },
                onPermissionKeys: { pluginID, sessionID, keys in
                    await coordinator.handlePluginSendKeys(pluginID: pluginID, sessionID: sessionID, keys: keys) == .delivered
                },
                captureTerminal: { _ in terminalLines }
            )
            let core = AntigravityPluginCore(sidecar: StubAntigravitySidecar())
            try await core.initialize(
                .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: Data(), marketplaceSource: root),
                host: liveHost
            )
            defer { Task { await core.shutdown() } }

            let registry = PluginRegistry()
            registry.installCoreForTesting("antigravity", core: core)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([initialPane])
            await coordinator.windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: registry.processNamesByPlugin,
                refreshSnapshot: true
            )

            let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
            }
            coordinator.agentRuntimeCatalog = catalog
            coordinator.agentWorkflowStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflows.json"), hostID: hostID, inputGate: gate)
            let writer = AgentInputWriter(gate: gate, inspect: { $0 }, submit: { _, _, _, _, _ in
                throw AgentWorkflowError("Unexpected prompt write")
            })
            coordinator.agentMessages = AgentMessageService(
                store: .init(directory: root.appendingPathComponent("messages")),
                catalog: catalog,
                writer: writer,
                temporaryDirectory: root.appendingPathComponent("input"),
                inspect: { $0 },
                occupied: { _ in nil },
                provider: { _ in nil },
                onFailure: { _ in }
            )
            defer {
                coordinator.agentMessages = nil
                coordinator.agentRuntimeCatalog = nil
            }

            func openQuestion(callID: String, sequence: UInt64) async throws -> String {
                let emitted = LockIsolated(false)
                let payload: [String: Any] = [
                    "hookEventName": "PreToolUse",
                    "sourceSequence": sequence,
                    "conversationId": conversationID,
                    "nativeTurnID": "step-0",
                    "cwd": "/repo",
                    "toolCall": [
                        "id": callID,
                        "name": "ask_question",
                        "args": [
                            "questions": [[
                                "question": "Which approach?",
                                "options": ["Simple", "Detailed"],
                                "is_multi_select": false,
                            ]],
                        ],
                    ],
                ]
                let frame = try IngressFrame(
                    pluginID: "antigravity",
                    context: ["TMUX_PANE": "%0", "CTRLX_INGRESS_ACK": "1", "CTRLX_WORKFLOW_VERSION": "1"],
                    payload: JSONSerialization.data(withJSONObject: payload)
                )
                #expect(await core.deferIngress(frame) { event in
                    await dispatcher.dispatch(event)
                    emitted.setValue(true)
                })
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                while !emitted.value, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(emitted.value)
                return "\(conversationID):step-0:\(callID)"
            }

            let target = AgentChatTarget(workspacePane: workspace, pluginID: "antigravity", conversationID: conversationID)

            // 1. Multiline and oversized custom answers fail cleanly in Chat, then valid custom text succeeds.
            let customReq = try await openQuestion(callID: "call-custom", sequence: 10)
            let customBefore = try #require(try await coordinator.handleAgentChat(.init(.snapshot(endingBefore: nil), target: target, expectedHostID: hostID, controlsOnly: true)).snapshot)

            do {
                _ = try await coordinator.handleAgentChat(.init(
                    .respond(requestID: customReq, response: .askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "line 1\nline 2")])),
                    target: target,
                    expectedHostID: hostID,
                    expectedInstance: customBefore.instance,
                    controlsOnly: true
                ))
                Issue.record("Expected multiline freeText to fail in Chat")
            } catch {
                #expect(error.localizedDescription.contains("single line"))
            }

            do {
                _ = try await coordinator.handleAgentChat(.init(
                    .respond(requestID: customReq, response: .askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: String(repeating: "x", count: 4_097))])),
                    target: target,
                    expectedHostID: hostID,
                    expectedInstance: customBefore.instance,
                    controlsOnly: true
                ))
                Issue.record("Expected oversized freeText to fail in Chat")
            } catch {
                #expect(error.localizedDescription.contains("4,096"))
            }
            #expect(launchAttempts.value == 0)

            _ = try await coordinator.handleAgentChat(.init(
                .respond(requestID: customReq, response: .askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: [], freeText: "custom single line")])),
                target: target,
                expectedHostID: hostID,
                expectedInstance: customBefore.instance,
                controlsOnly: true
            ))
            #expect(sentCommands.value.map { $0.joined(separator: " ") }.joined(separator: "\n").contains("custom single line"))

            // 2. First-batch pre-launch failure and first-batch workspace guard rejection both roll back and allow retry.
            let retryReq = try await openQuestion(callID: "call-retry", sequence: 11)
            let retryBefore = try #require(try await coordinator.handleAgentChat(.init(.snapshot(endingBefore: nil), target: target, expectedHostID: hostID, controlsOnly: true)).snapshot)
            let optionAnswer = AgentResponse.askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o1"])])

            for mode in [SendMode.preLaunchFailure, .firstBatchGuardRejection] {
                sendMode.setValue(mode)
                do {
                    _ = try await coordinator.handleAgentChat(.init(
                        .respond(requestID: retryReq, response: optionAnswer),
                        target: target,
                        expectedHostID: hostID,
                        expectedInstance: retryBefore.instance,
                        controlsOnly: true
                    ))
                    Issue.record("Expected retryable notWritten failure for mode \(mode)")
                } catch {
                    #expect(error.localizedDescription.contains("Try submitting again"))
                }
            }

            sentCommands.setValue([])
            sendMode.setValue(.succeed)
            _ = try await coordinator.handleAgentChat(.init(
                .respond(requestID: retryReq, response: optionAnswer),
                target: target,
                expectedHostID: hostID,
                expectedInstance: retryBefore.instance,
                controlsOnly: true
            ))
            #expect(sentCommands.value.count == 2)

            // 3. Second-batch failure after batch 1 wrote keys locks as uncertain and rejects retry without resending.
            let uncertainReq = try await openQuestion(callID: "call-uncertain", sequence: 12)
            let uncertainBefore = try #require(try await coordinator.handleAgentChat(.init(.snapshot(endingBefore: nil), target: target, expectedHostID: hostID, controlsOnly: true)).snapshot)
            launchAttempts.setValue(0)
            sentCommands.setValue([])
            sendMode.setValue(.secondBatchFailure)
            do {
                _ = try await coordinator.handleAgentChat(.init(
                    .respond(requestID: uncertainReq, response: optionAnswer),
                    target: target,
                    expectedHostID: hostID,
                    expectedInstance: uncertainBefore.instance,
                    controlsOnly: true
                ))
                Issue.record("Expected uncertain failure when second batch fails")
            } catch {
                #expect(error.localizedDescription.contains("Check Terminal"))
            }
            #expect(sentCommands.value.count == 2)

            sendMode.setValue(.succeed)
            do {
                _ = try await coordinator.handleAgentChat(.init(
                    .respond(requestID: uncertainReq, response: optionAnswer),
                    target: target,
                    expectedHostID: hostID,
                    expectedInstance: uncertainBefore.instance,
                    controlsOnly: true
                ))
                Issue.record("Expected retry after uncertain delivery to fail without resending")
            } catch {
                #expect(error.localizedDescription.contains("Check Terminal"))
            }
            #expect(sentCommands.value.count == 2)
            await core.shutdown()
        }
    }
}
