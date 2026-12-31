#if os(macOS)
    import AppKit
    import ConcurrencyExtras
    import CryptoKit
    import CtrlxNetworking
    import Dependencies
    import Observation
    import SwiftUI
    import Testing
    import WebKit
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor @Suite(.serialized)
    struct AgentChatPaneTests {
        @MainActor @Observable
        final class ConnectionState {
            var supported = true
            var connected = true
            var ready = true
        }

        @MainActor
        final class Fixture {
            let connection = ConnectionState()
            let preferences = PreferencesService.inMemory()
            var instance: AgentWorkflowInstance
            var state: AgentChatSnapshot
            var generation = UUID()
            var nativeKeys: [TmuxKey] = []
            var navigationSelections: [AgentChatNavigationSelection] = []
            var holdNavigation = false
            var heldNavigation: CheckedContinuation<Void, Never>?
            func releaseNavigation() {
                holdNavigation = false
                heldNavigation?.resume()
                heldNavigation = nil
            }

            var sends = 0
            var stops = 0
            var terminalCreations = 0
            var terminalVisible = true
            var mode: Bool?
            var failSend = false
            var rejectSend = false
            var holdSend = false
            var heldSend: (AgentChatResponse, CheckedContinuation<AgentChatResponse, Error>)?
            var failReceipt = false
            var receiptIDs: Set<UUID> = []
            var holdHistory = false
            var completeAnswer: String?
            var failText = false
            var holdText = false
            var textDelay = Duration.zero
            var changesHistory = false
            var historyRevision = UUID()
            var historyChanges = 0
            let progressMessage = UUID()
            var heldText: [(AgentChatResponse, CheckedContinuation<AgentChatResponse, Error>)] = []
            var heldHistory: [(AgentChatResponse, CheckedContinuation<AgentChatResponse, Error>)] = []
            var holdNextModelRead = false
            var modelName = "Native Test Model"
            var modelSelection: AgentModelSelection? = .init(model: "test-model", effort: "high")
            var heldModels: [(AgentChatResponse, CheckedContinuation<AgentChatResponse, Error>)] = []
            var requests: [ManageAgentChat] = []
            var usesViewerQueue = false
            var requestQueue = ViewerFileRequestQueue()
            var deliveredRequests: [ManageAgentChat] = []
            var readingPane: PaneState?
            var reads = 0

            init(plugin: String, conversationID: String = UUID().uuidString, hostID: UUID = UUID()) {
                self.instance = .init(hostID: hostID, pluginID: plugin, processID: 123, processRuntimeID: "isolated-runtime", workspacePane: .init(serverID: "isolated", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: conversationID, displayName: "Development", workingDirectory: "/isolated", capabilities: nil, readiness: .ready)
                self.state = .init(hostID: instance.hostID, instance: instance)
                state.canNavigate = true
                state.navigationSelection = .terminal
                state.messages = [.init(id: UUID(), text: "Existing terminal question", answer: "Original native answer\n\n" + String(repeating: "A readable paragraph.\n\n", count: 50), source: .init(instance))]
            }

            func storedDraft(_ scope: String) -> OrbieChatDraft {
                ChatDrafts(preferences: preferences, namespace: "agent.chat.draft.").draft(host: endpoint.id, conversation: scope)
            }

            func transition(replacingProcess: Bool, conversationID: String) {
                let old = instance
                instance = .init(hostID: old.hostID, pluginID: old.pluginID, processID: replacingProcess ? old.processID + 1 : old.processID, processRuntimeID: replacingProcess ? UUID().uuidString : old.processRuntimeID, workspacePane: old.workspacePane, paneID: old.paneID, conversationID: conversationID, displayName: old.displayName, workingDirectory: old.workingDirectory, capabilities: old.capabilities, readiness: .ready)
                state = .init(hostID: instance.hostID, instance: instance)
            }

            func releaseModels(failing: Bool = false) {
                let held = heldModels
                heldModels = []
                for (response, continuation) in held {
                    if failing {
                        continuation.resume(throwing: AgentWorkflowError("Model discovery failed"))
                    } else {
                        continuation.resume(returning: response)
                    }
                }
            }

            var endpointWithPane: AgentChatEndpoint {
                var pane = PaneState(paneId: instance.paneID, currentPath: instance.workingDirectory, agentSession: .init(paneId: instance.paneID, pluginID: instance.pluginID, processRuntimeID: instance.processRuntimeID), claudeSessionID: instance.conversationID)
                pane.workspaceIdentity = instance.workspacePane
                return AgentChatEndpoint(id: endpoint.id, title: "test", pane: { pane }, target: endpoint.target, connected: { true }, supported: { true }, generation: { self.generation }, navigate: { key, _, selection, _ in
                    self.navigationSelections.append(selection)
                    if self.holdNavigation {
                        await withCheckedContinuation { self.heldNavigation = $0 }
                    }
                    self.nativeKeys.append(key)
                }) { request in
                    try await self.endpoint.request(request.operation, instance: request.expectedInstance, controlsOnly: request.controlsOnly == true)
                }
            }

            var endpoint: AgentChatEndpoint {
                let captured = generation
                return .init(id: "isolated-\(instance.pluginID):\(instance.workspacePane.paneID)", title: instance.displayName, pane: { self.readingPane }, acknowledge: { command in
                    guard let pane = self.readingPane, command.matches(pane) else { return }
                    self.reads += 1
                    self.readingPane?.agentSession?.markHandled()
                }, target: .init(workspacePane: instance.workspacePane, pluginID: instance.pluginID, conversationID: instance.conversationID), connected: { self.connection.connected }, supported: { self.connection.supported }, ready: { self.connection.ready }, generation: { self.generation }) { request in
                    guard captured == self.generation else { throw AgentWorkflowError("The old transport was closed") }
                    self.requests.append(request)
                    let slot = self.usesViewerQueue ? UUID() : nil
                    if let slot {
                        guard request.commandType.usesFileRequestQueue else { throw AgentWorkflowError("The test request bypassed the Viewer queue") }
                        try await self.requestQueue.acquire(slot, command: request.commandType)
                    }
                    defer {
                        if let slot {
                            self.requestQueue.release(slot)
                        }
                    }
                    self.deliveredRequests.append(request)
                    guard request.expectedHostID == nil || request.expectedHostID == self.instance.hostID else { throw AgentWorkflowError("The Host changed") }
                    // Match the production Host's read and mutation identity checks.
                    if let expected = request.expectedInstance {
                        guard expected.matchesConversation(self.instance) || expected.matchesBinding(self.instance) || (expected.conversationID.isEmpty && expected.matchesProcess(self.instance)) else {
                            throw AgentWorkflowError("The Agent conversation changed")
                        }
                    }
                    if request.operation.isMutation {
                        guard request.expectedHostID == self.instance.hostID, request.expectedInstance?.matchesBinding(self.instance) == true else {
                            throw AgentWorkflowError("Refresh before sending")
                        }
                    }
                    if case .receipt = request.operation, self.failReceipt {
                        throw AgentWorkflowError("Receipt temporarily unavailable")
                    }
                    if case .send = request.operation {
                        self.sends += 1
                        if self.failSend {
                            throw AgentWorkflowError("Disconnected before confirming delivery")
                        }
                    }
                    var response = AgentChatResponse(hostID: self.instance.hostID)
                    response.snapshot = self.state
                    if case .snapshot = request.operation, self.changesHistory {
                        if request.controlsOnly == true {
                            self.historyRevision = UUID()
                            self.historyChanges += 1
                        } else {
                            response.snapshot?.messages.append(.init(id: self.progressMessage, text: "Next request", answer: nil, activity: ["Progress \(self.historyChanges)"], pending: true, source: .init(self.instance)))
                        }
                        response.snapshot?.historyRevision = self.historyRevision
                    }
                    if case let .text(reference, offset) = request.operation, let answer = self.completeAnswer {
                        if self.failText {
                            throw AgentWorkflowError("Text temporarily unavailable")
                        }
                        let bytes = Data(answer.utf8)
                        var chunk = Data(bytes.dropFirst(offset).prefix(AgentChatWire.textChunkBytes))
                        while String(data: chunk, encoding: .utf8) == nil {
                            chunk.removeLast()
                        }
                        let next = offset + chunk.count
                        response.snapshot = nil
                        response.text = .init(reference: reference, offset: offset, text: String(decoding: chunk, as: UTF8.self), nextOffset: next < bytes.count ? next : nil)
                        if self.holdText {
                            return try await withCheckedThrowingContinuation { self.heldText.append((response, $0)) }
                        }
                        if self.textDelay > .zero {
                            try await Task.sleep(for: self.textDelay)
                        }
                    }
                    if case let .stageAttachments(files) = request.operation {
                        response.attachmentPaths = files.map { "/isolated/attachments/" + $0.name }
                        return response
                    }
                    if case .snapshot = request.operation, request.controlsOnly != true, self.holdHistory {
                        return try await withCheckedThrowingContinuation { self.heldHistory.append((response, $0)) }
                    }
                    if case .models = request.operation {
                        response.models = .init(runtimeID: self.instance.processRuntimeID, models: [.init(id: "test-model", name: self.modelName, efforts: ["low", "high", "xhigh"], defaultEffort: "high")], selection: self.modelSelection, unavailableReason: nil)
                    }
                    if case .models = request.operation, self.holdNextModelRead {
                        self.holdNextModelRead = false
                        return try await withCheckedThrowingContinuation { self.heldModels.append((response, $0)) }
                    }
                    if case let .receipt(id) = request.operation, self.receiptIDs.contains(id) {
                        response.acceptedMessageID = id
                    }
                    if case let .send(id, _) = request.operation {
                        response.acceptedMessageID = id
                        response.acceptedMessageFailed = self.rejectSend
                        if self.holdSend {
                            response.snapshot = nil
                            return try await withCheckedThrowingContinuation { self.heldSend = (response, $0) }
                        }
                    }
                    if case let .stopWaiting(pending) = request.operation {
                        guard self.state.pendingMessage == pending else { throw AgentWorkflowError("The saved message changed") }
                        self.stops += 1
                        self.state.pendingMessage = nil
                        self.state.inputIssue = nil
                        response.snapshot = self.state
                        response.acceptedMessageID = pending.id
                        response.acceptedMessageFailed = true
                    }
                    return response
                }
            }
        }

        private struct TerminalProbe: NSViewRepresentable {
            let fixture: Fixture
            @Environment(\.agentChatTerminalVisible) private var visible
            func makeNSView(context _: Context) -> NSView {
                fixture.terminalCreations += 1
                return NSView(frame: .zero)
            }

            func updateNSView(_: NSView, context _: Context) {
                fixture.terminalVisible = visible
            }
        }

        @Test(arguments: [false, true])
        func experimentalChatIsOffEvenWithSavedChatPreference(savedChoice: Bool) async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: "codex")
            if savedChoice {
                fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            }
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint, onModeChange: { fixture.mode = $0 }) { _ in TerminalProbe(fixture: fixture) }.environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                try await wait { fixture.mode == false }
                try await Task.sleep(for: .milliseconds(150))
                #expect(EnvironmentValues().agentChatEnabled == false)
                #expect(fixture.terminalVisible && fixture.terminalCreations == 1)
                #expect(fixture.requests.isEmpty && fixture.sends == 0)
                #expect(accessible("agent-display-mode", in: host) == nil && editor(in: host) == nil)
                #expect(fixture.preferences.optionalBool(fixture.endpoint.preferenceKey) == (savedChoice ? true : nil))
            }
        }

        @Test(arguments: [nil, false, true] as [Bool?])
        func enabledExperimentalChatUsesDefaultAndKeepsExplicitChoices(savedChoice: Bool?) async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: "codex")
            if let savedChoice {
                fixture.preferences.setBool(value: savedChoice, forKey: fixture.endpoint.preferenceKey)
            }
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint, onModeChange: { fixture.mode = $0 }) { _ in TerminalProbe(fixture: fixture) }
                    .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                let expected = savedChoice ?? AgentChatPresentation.platformDefaultShowsChat
                try await wait { fixture.mode == expected && fixture.terminalVisible != expected }
                #expect(accessible("agent-display-mode", in: host) != nil)
                if expected {
                    _ = try await webView(in: host)
                } else {
                    #expect(editor(in: host) == nil && fixture.requests.isEmpty)
                }
                #expect(fixture.terminalCreations == 1 && fixture.sends == 0)
                #expect(fixture.preferences.optionalBool(fixture.endpoint.preferenceKey) == savedChoice)
            }
        }

        @Test(arguments: ["codex", "claude-code", "antigravity"], [false, true])
        func experimentalSwitchPreservesChatAndRestoresTerminal(plugin: String, externalPicker: Bool) async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: plugin)
            let presentation = AgentChatPresentation(preferences: fixture.preferences)
            presentation.setChat(true, for: fixture.endpoint)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                @MainActor
                func content(enabled: Bool) -> some View {
                    VStack {
                        if externalPicker {
                            AgentChatDisplayModePicker(endpoint: fixture.endpoint, presentation: presentation)
                        }
                        AgentChatPane(endpoint: fixture.endpoint, showsHeader: !externalPicker, onModeChange: { fixture.mode = $0 }) { _ in TerminalProbe(fixture: fixture) }
                    }
                    .environment(\.agentChatPresentation, presentation)
                    .environment(\.agentChatEnabled, enabled)
                    .environment(\.scenePhase, .active)
                }
                let host = NSHostingView(rootView: content(enabled: false)), window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                try await wait { fixture.mode == false }
                #expect(accessible("agent-display-mode", in: host) == nil && fixture.requests.isEmpty)
                host.rootView = content(enabled: true)
                let web = try await webView(in: host)
                try await wait { fixture.mode == true && !fixture.terminalVisible }
                #expect(accessible("agent-display-mode", in: host) != nil)
                let field = try #require(editor(in: host))
                field.insertText("Keep this draft", replacementRange: .init(location: NSNotFound, length: 0))
                host.rootView = content(enabled: false)
                try await wait { fixture.mode == false && fixture.terminalVisible }
                #expect(accessible("agent-display-mode", in: host) == nil)
                try await Task.sleep(for: .milliseconds(150))
                let reads = fixture.requests.count
                try await Task.sleep(for: .milliseconds(2_100))
                #expect(fixture.requests.count == reads)
                #expect(presentation.showsChat(for: fixture.endpoint))
                host.rootView = content(enabled: true)
                try await wait { fixture.mode == true && !fixture.terminalVisible }
                #expect(try await webView(in: host) === web)
                #expect(editor(in: host)?.string == "Keep this draft")
                #expect(fixture.terminalCreations == 1 && fixture.sends == 0)
            }
        }

        @Test
        func fastSnapshotSuppliesControlsAndNextPollUsesPageIdentity() async throws {
            let fixture = Fixture(plugin: "codex")
            fixture.state.historyPageID = UUID()
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                try await wait { fixture.requests.contains { $0.measureOpen == true } }
                try await Task.sleep(for: .milliseconds(350))
                #expect(!fixture.requests.contains { $0.controlsOnly == true })
                try await wait("reuse the first page on the next poll") {
                    fixture.requests.contains { $0.knownHistoryPage == fixture.state.historyPageID && $0.measureOpen == nil }
                }
                #expect(fixture.requests.filter { $0.measureOpen == true }.count == 1)
                #expect(fixture.requests.contains { $0.controlsOnly == true })
            }
        }

        @Test
        func remountShowsPreviousVerifiedPageBeforeFirstReplyWithoutEnablingSend() async throws {
            let fixture = Fixture(plugin: "codex")
            let instance = fixture.instance
            let route = fixture.endpointWithPane
            AgentChatPageCache.shared.save(fixture.state, for: route)
            fixture.state.messages = [.init(id: UUID(), text: "New prompt", answer: "New reply", source: .init(instance))]
            fixture.holdHistory = true
            fixture.preferences.setBool(value: true, forKey: route.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: route) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer {
                    for (response, continuation) in fixture.heldHistory {
                        continuation.resume(returning: response)
                    }
                    window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait("cached text before the Host replies") {
                    (try? await web.evaluateJavaScript("document.body.innerText.includes('Original native answer')")) as? Bool == true
                }
                let editor = try #require(editor(in: host))
                editor.insertText("Draft", replacementRange: .init(location: NSNotFound, length: 0))
                try await Task.sleep(for: .milliseconds(100))
                editor.send?()
                #expect(fixture.sends == 0 && !fixture.heldHistory.isEmpty)
                fixture.holdHistory = false
                for (response, continuation) in fixture.heldHistory {
                    continuation.resume(returning: response)
                }
                fixture.heldHistory = []
                try await wait("refreshed content") {
                    (try? await web.evaluateJavaScript("document.body.innerText.includes('New reply')")) as? Bool == true
                }
                #expect(editor.string == "Draft" && fixture.sends == 0)
            }
        }

        @Test
        func receiptAndControlsDoNotWaitForInitialHistory() async throws {
            let fixture = Fixture(plugin: "codex")
            let scope = "conversation:codex:\(fixture.instance.conversationID)"
            let drafts = ChatDrafts(preferences: fixture.preferences, namespace: "agent.chat.draft.")
            drafts.setText("Already submitted", host: fixture.endpoint.id, conversation: scope)
            let attempt = try drafts.beginSend(host: fixture.endpoint.id, conversation: scope, hostID: fixture.instance.hostID, instance: fixture.instance)
            fixture.receiptIDs.insert(attempt.id)
            fixture.holdHistory = true
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer {
                    fixture.holdHistory = false
                    for (response, continuation) in fixture.heldHistory {
                        continuation.resume(returning: response)
                    }
                    fixture.heldHistory = []
                    window.contentView = nil
                    window.close()
                }
                try await wait("saved receipt while initial history is suspended") {
                    !fixture.heldHistory.isEmpty && fixture.storedDraft(scope).attempt == nil
                }
                #expect(fixture.requests.contains { $0.controlsOnly == true && $0.observesHistory == true })
                #expect(fixture.sends == 0)
            }
        }

        @Test(arguments: ["claude-code", "antigravity", "codex", "traex"])
        func questionsCanBeAnsweredWhileNativeHistoryIsBlocked(plugin: String) async throws {
            let fixture = Fixture(plugin: plugin)
            fixture.holdHistory = true
            fixture.state.form = .init(requestID: "pending-question", request: .askUserQuestion(.init(questions: [.init(id: "one", question: "Choose a target", header: "Target", options: [.init(id: "yes", label: "Yes", description: "")], multiSelect: false)])))
            if plugin == "codex" || plugin == "traex" {
                fixture.state.questionForms = fixture.state.form.map { [$0] }
                fixture.state.form = nil
                fixture.state.pendingQuestionCount = 1
            }
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer {
                    fixture.holdHistory = false
                    for (response, continuation) in fixture.heldHistory {
                        continuation.resume(returning: response)
                    }
                    fixture.heldHistory = []
                    window.contentView = nil
                    window.close()
                }
                try await wait("question before history completes") { !fixture.heldHistory.isEmpty && self.accessible("agent-chat-response-form", in: host) != nil }
                try press(#require(accessible("Yes", in: host, attribute: "accessibilityLabel")))
                try press(#require(accessible("Submit Answers", in: host, attribute: "accessibilityLabel")))
                try await wait("bound structured response") { fixture.requests.contains {
                    if case .respond = $0.operation {
                        true
                    } else {
                        false
                    }
                } }
                let request = try #require(fixture.requests.first {
                    if case .respond = $0.operation {
                        true
                    } else {
                        false
                    }
                })
                #expect(request.expectedInstance?.matchesBinding(fixture.instance) == true)
                #expect(request.operation == .respond(requestID: "pending-question", response: .askUserQuestion(answers: [.init(questionID: "one", selectedOptionIDs: ["yes"])])))
                #expect(fixture.sends == 0)
            }
        }

        @Test(arguments: ["claude-code", "codex"], [(220.0, false), (220.0, true), (240.0, false), (240.0, true)])
        func compactQuestionsRemainOperableWithDraft(plugin: String, scenario: (Double, Bool)) async throws {
            let (height, longDraft) = scenario
            let fixture = Fixture(plugin: plugin)
            fixture.state.form = .init(requestID: "compact-question", request: .askUserQuestion(.init(questions: [.init(id: "one", question: "Choose a target", header: "Target", options: [.init(id: "yes", label: "Yes", description: "")], multiSelect: false)])))
            if plugin == "codex" {
                fixture.state.questionForms = fixture.state.form.map { [$0] }
                fixture.state.form = nil
                fixture.state.pendingQuestionCount = 1
            }
            let scope = "conversation:\(plugin):\(fixture.instance.conversationID)"
            let draft = longDraft ? String(repeating: "Draft line\n", count: 15) : "Short draft"
            ChatDrafts(preferences: fixture.preferences, namespace: "agent.chat.draft.").setText(draft, host: fixture.endpoint.id, conversation: scope)
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint, showsHeader: true) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = mount(host)
                window.setContentSize(.init(width: 390, height: height))
                defer {
                    window.contentView = nil
                    window.close()
                }
                try await wait("compact question") { self.accessible("agent-chat-response-form", in: host) != nil && self.editor(in: host)?.string == draft }
                host.layoutSubtreeIfNeeded()
                let scroll = try #require(questionScroll(in: host))
                #expect(scroll.contentView.bounds.height >= 28)
                let input = try #require(editor(in: host)?.enclosingScrollView)
                let formFrame = scroll.convert(scroll.bounds, to: host)
                let inputFrame = input.convert(input.bounds, to: host)
                #expect(host.bounds.contains(inputFrame))
                #expect(!formFrame.intersects(inputFrame.insetBy(dx: 1, dy: 1)))
                let yes = try #require(accessible("Yes", in: host, attribute: "accessibilityLabel"))
                try reveal(yes, in: scroll)
                try press(yes)
                let submit = try #require(accessible("Submit Answers", in: host, attribute: "accessibilityLabel"))
                try reveal(submit, in: scroll)
                try press(submit)
                try await wait("compact structured response") { fixture.requests.contains {
                    $0.operation == .respond(requestID: "compact-question", response: .askUserQuestion(answers: [.init(questionID: "one", selectedOptionIDs: ["yes"])])) && $0.expectedInstance?.matchesBinding(fixture.instance) == true
                } }
                #expect(fixture.storedDraft(scope).text == draft)
                #expect(fixture.sends == 0)
            }
        }

        @Test(arguments: ["claude-code", "codex"], [false, true])
        func collapsedHistoryWaitsToReadANewReply(plugin: String, longDraft: Bool) async throws {
            let fixture = Fixture(plugin: plugin)
            let turn = AgentReplyReadTests.completion()
            fixture.readingPane = AgentReplyReadTests.pane(fixture.instance)
            fixture.readingPane?.agentSession?.state = .working
            fixture.readingPane?.agentSession?.completionTurn = nil
            fixture.state.messages = []
            let scope = "conversation:\(plugin):\(fixture.instance.conversationID)"
            let draft = longDraft ? String(repeating: "Draft line\n", count: 15) : "Short draft"
            ChatDrafts(preferences: fixture.preferences, namespace: "agent.chat.draft.").setText(draft, host: fixture.endpoint.id, conversation: scope)
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint, showsHeader: true) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = mount(host)
                window.setContentSize(.init(width: 390, height: 220))
                defer { window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait("initial history viewport") { self.editor(in: host)?.string == draft && (longDraft ? web.bounds.height == 0 : web.bounds.height > 0) }
                #expect(fixture.reads == 0)
                fixture.readingPane?.agentSession?.completionTurn = turn
                fixture.readingPane?.agentSession?.state = .doneWorking(summary: "Finished")
                fixture.state.messages = [.init(id: UUID(), text: "Question", answer: "Delayed native reply", source: .init(fixture.instance), completionTurn: turn)]
                try await wait("reply arrived in the native history") { (try? await web.evaluateJavaScript("document.body.innerText.includes('Delayed native reply')")) as? Bool == true }
                #expect(fixture.reads == (longDraft ? 0 : 1))
                #expect(fixture.readingPane?.agentSession?.state == (longDraft ? .doneWorking(summary: "Finished") : .idle))
                window.setContentSize(.init(width: 390, height: 420))
                try await wait("visible history read") { web.bounds.height > 0 && fixture.reads == 1 }
                window.setContentSize(.init(width: 390, height: 430))
                host.layoutSubtreeIfNeeded()
                #expect(fixture.reads == 1 && fixture.readingPane?.agentSession?.state == .idle)
                #expect(fixture.storedDraft(scope).text == draft)
            }
        }

        @Test(arguments: ["claude-code", "codex"], [false, true])
        func shortFormsLeaveHistoryReadable(plugin: String, notice: Bool) async throws {
            let fixture = Fixture(plugin: plugin)
            let history = fixture.state.messages
            fixture.instance.readiness = .awaitingHuman
            fixture.state = .init(hostID: fixture.instance.hostID, instance: fixture.instance)
            fixture.state.messages = history
            if notice {
                fixture.state.inputIssue = "The Agent is working, waiting for input, or has a terminal draft. Your chat draft is kept."
            }
            func setQuestion(_ question: String) {
                let form = AgentChatForm(requestID: "history-question", request: .askUserQuestion(.init(questions: [.init(id: "one", question: question, header: "Target", options: [.init(id: "a", label: "A", description: ""), .init(id: "b", label: "B", description: "")], multiSelect: false)])))
                if plugin == "codex" {
                    fixture.state.questionForms = [form]
                    fixture.state.pendingQuestionCount = 1
                } else {
                    fixture.state.form = form
                }
            }
            setQuestion("Which of the options above?")
            let scope = "conversation:\(plugin):\(fixture.instance.conversationID)"
            ChatDrafts(preferences: fixture.preferences, namespace: "agent.chat.draft.").setText("Short draft", host: fixture.endpoint.id, conversation: scope)
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint, showsHeader: true) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = mount(host)
                window.setContentSize(.init(width: 390, height: notice ? 490 : 420))
                defer { window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait("short form and readable history") {
                    guard self.accessible("agent-chat-response-form", in: host) != nil, web.bounds.height >= 28 else { return false }
                    return (try? await web.evaluateJavaScript("document.body.innerText.includes('Original native answer')")) as? Bool == true
                }
                let scroll = try #require(questionScroll(in: host))
                let document = try #require(scroll.documentView)
                #expect(scroll.bounds.height <= document.bounds.height + 1)
                #expect(scroll.bounds.height >= 28)
                #expect(try (await web.evaluateJavaScript("window.innerHeight")) as? Double ?? 0 >= 28)
                _ = try await web.evaluateJavaScript("window.scrollTo(0,180); void 0")
                try await wait("scroll back through the answer") { ((try? await web.evaluateJavaScript("window.scrollY")) as? Double ?? 0) > 0 }

                setQuestion(String(repeating: "A longer question requiring scrolling.\n", count: 30))
                try await wait("growing form remains scrollable") { document.bounds.height > 400 && scroll.bounds.height <= 320 }
                let option = try #require(accessible("A", in: host, attribute: "accessibilityLabel"))
                try reveal(option, in: scroll)
                try press(option)
                let submit = try #require(accessible("Submit Answers", in: host, attribute: "accessibilityLabel"))
                try reveal(submit, in: scroll)
                try press(submit)
                try await wait("grown form structured response") { fixture.requests.contains {
                    $0.operation == .respond(requestID: "history-question", response: .askUserQuestion(answers: [.init(questionID: "one", selectedOptionIDs: ["a"])])) && $0.expectedInstance?.matchesBinding(fixture.instance) == true
                } }
                #expect(fixture.storedDraft(scope).text == "Short draft" && fixture.sends == 0)
            }
        }

        private func questionScroll(in view: NSView) -> NSScrollView? {
            if view is WKWebView {
                return nil
            }
            if let scroll = view as? NSScrollView, !(scroll.documentView is ChatTextComposer.TextView) {
                return scroll
            }
            return view.subviews.lazy.compactMap { questionScroll(in: $0) }.first
        }

        private func reveal(_ object: NSObject, in scroll: NSScrollView) throws {
            try #require(object.responds(to: NSSelectorFromString("accessibilityFrame")))
            let screen = try #require(object.value(forKey: "accessibilityFrame") as? NSValue).rectValue
            let window = try #require(scroll.window)
            let document = try #require(scroll.documentView)
            let frame = document.convert(window.convertFromScreen(screen), from: nil)
            document.scrollToVisible(frame)
            scroll.layoutSubtreeIfNeeded()
            #expect(scroll.contentView.documentVisibleRect.contains(.init(x: frame.midX, y: frame.midY)))
        }

        @Test
        func codexNativeQuestionsHaveAnEntryAndClearWhenResolved() async throws {
            let fixture = Fixture(plugin: "codex")
            fixture.state.pendingQuestionCount = 1
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                try await wait("native question entry") { self.accessible("agent-chat-native-question", in: host) != nil }
                fixture.state.pendingQuestionCount = nil
                try await wait("resolved question disappears") { self.accessible("agent-chat-native-question", in: host) == nil }
                #expect(fixture.sends == 0)
            }
        }

        @Test(arguments: ["codex", "claude-code", "antigravity"])
        func imagePasteStagesAChipWithoutPuttingThePathInTheEditor(plugin: String) async throws {
            let fixture = Fixture(plugin: plugin)
            fixture.holdSend = true
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            let note = try RoomNoteContent(blocks: [.image(RoomNoteRichText.image(png))])
            let encoded = try JSONEncoder().encode(note)
            try await withDependencies {
                $0[PreferencesService.self] = fixture.preferences
                $0[ClipboardClient.self].getData = { type in type == RoomNoteClipboardClient.contentType ? encoded : nil }
            } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer {
                    fixture.heldSend?.1.resume(throwing: CancellationError())
                    window.contentView = nil
                    window.close()
                }
                try await wait("native composer") { self.editor(in: host)?.receiveImages != nil && fixture.requests.contains {
                    if case .snapshot = $0.operation {
                        $0.controlsOnly != true
                    } else {
                        false
                    }
                } }
                let editor = try #require(editor(in: host))
                editor.paste(nil)
                try await wait("attachment chip") { self.accessible("agent-chat-attachment", in: host) != nil }
                #expect(!editor.string.contains("/isolated/attachments/"))
                let web = try await webView(in: host)
                #expect(web.bounds.height > host.bounds.height / 3, "Attachment chips must leave room for the conversation.")
                let draft = fixture.storedDraft("conversation:\(plugin):\(fixture.instance.conversationID)")
                #expect(draft.attachments.count == 1 && draft.text.isEmpty)
                try press(#require(accessible("agent-chat-send", in: host)))
                try await wait("attachment-only send") { fixture.heldSend != nil }
                let name = try #require(draft.attachments.first?.name)
                try await wait("attachment preview without a Host path") {
                    let preview = try? await web.evaluateJavaScript("document.querySelector('article.pending .user')?.textContent") as? String
                    return preview == "[\(name)]" && self.accessible("agent-chat-attachment", in: host) == nil
                }
                let (receipt, continuation) = try #require(fixture.heldSend)
                fixture.heldSend = nil
                continuation.resume(returning: receipt)
                let sent = try #require(fixture.requests.first {
                    if case .send = $0.operation {
                        true
                    } else {
                        false
                    }
                })
                if case let .send(_, text) = sent.operation {
                    #expect(text.contains("</isolated/attachments/"))
                }
            }
        }

        @Test(arguments: ["codex", "claude-code", "antigravity"])
        func switchingModeKeepsTerminalRendererAndDraft(plugin: String) async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: plugin)
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let root = AgentChatPane(endpoint: fixture.endpoint, onModeChange: { fixture.mode = $0 }) { _ in TerminalProbe(fixture: fixture) }
                    .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                let host = NSHostingView(rootView: root), window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait { (try? await web.evaluateJavaScript("document.body.innerText.includes('Original native answer')")) as? Bool == true }
                let editor = try #require(editor(in: host))
                editor.insertText("Unsent chat draft 中文", replacementRange: .init(location: NSNotFound, length: 0))
                try await wait { editor.string.contains("中文") }
                try switchDisplay(chat: false, in: host)
                try await wait { fixture.mode == false && fixture.terminalVisible }
                #expect(fixture.terminalCreations == 1 && fixture.sends == 0)
                try switchDisplay(chat: true, in: host)
                try await wait { fixture.mode == true && !fixture.terminalVisible }
                #expect(editor.string == "Unsent chat draft 中文")
                #expect(try await webView(in: host) === web)
                #expect(fixture.terminalCreations == 1)
            }
        }

        @Test
        func copyingPreviewLoadsAllBubblesAndCopiesTheOriginalTurn() async throws {
            let fixture = Fixture(plugin: "codex"), id = UUID()
            let first = String(repeating: "Progress. ", count: 420)
            let answer = first + "\n\nCompleted.\n\n**Two paragraphs.**"
            fixture.completeAnswer = answer
            fixture.state.messages = [.init(id: id, text: "Check", answer: String(first.prefix(AgentChatWire.previewBytes)), answerSegmentStarts: [first.utf16.count + 2], actions: [.init(id: "copy", title: "Copy Reply")], source: .init(fixture.instance))]
            fixture.state.textReferences = [.init(messageID: id, part: .answer, byteCount: answer.utf8.count, sha256: SHA256.hash(data: Data(answer.utf8)).map { String(format: "%02x", $0) }.joined())]
            let copied = LockIsolated("")
            try await withDependencies {
                $0[PreferencesService.self] = fixture.preferences
                $0[ClipboardClient.self].setString = { copied.setValue($0) }
            } operation: {
                let chat = AgentChatConversationView(endpoint: fixture.endpoint, isVisible: true, fileSource: nil, openTerminal: { }, preferences: fixture.preferences)
                let host = NSHostingView(rootView: chat.environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait("complete reply") { (try? await web.evaluateJavaScript("document.querySelectorAll('.answer-bubble').length")) as? Int == 2 }
                _ = try await web.evaluateJavaScript("document.querySelector('.actions > button').click()")
                try await wait("full turn copied") { copied.value == answer }
                try await wait("expanded reply bubbles") {
                    (try? await web.evaluateJavaScript("document.querySelectorAll('.answer-bubble + .answer-bubble p').length===2 && document.querySelector('.answer-bubble strong')?.textContent==='Two paragraphs.'")) as? Bool == true
                }
            }
        }

        @Test(arguments: ["codex", "antigravity"])
        func longNativeReplyDisplaysItsTailWithoutOpeningTheMenu(plugin: String) async throws {
            let fixture = Fixture(plugin: plugin), id = UUID()
            let first = String(repeating: "共用界面和通信的分析。🧪\n\n", count: 400)
            let answer = first + "\n\n## 实施建议\n\n1. 共用输入框。\n2. 核验完整消息。\n\n完整回复的结尾。"
            fixture.completeAnswer = answer
            var prefix = Data(answer.utf8.prefix(AgentChatWire.previewBytes))
            while String(data: prefix, encoding: .utf8) == nil {
                prefix.removeLast()
            }
            fixture.state.messages = [.init(id: id, text: "分析", answer: String(decoding: prefix, as: UTF8.self), actions: [.init(id: "load-text", title: "Load Complete Text")], source: .init(fixture.instance))]
            fixture.state.textReferences = [.init(messageID: id, part: .answer, byteCount: answer.utf8.count, sha256: SHA256.hash(data: Data(answer.utf8)).map { String(format: "%02x", $0) }.joined())]
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let chat = AgentChatConversationView(endpoint: fixture.endpoint, isVisible: true, fileSource: nil, openTerminal: { }, preferences: fixture.preferences)
                let host = NSHostingView(rootView: chat.environment(\.scenePhase, .active))
                let window = mount(host)
                window.setContentSize(.init(width: 390, height: 650))
                defer { window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait("complete reply without menu interaction") {
                    (try? await web.evaluateJavaScript("document.querySelector('.markdown-body')?.textContent.includes('完整回复的结尾。')")) as? Bool == true
                }
                _ = try await web.evaluateJavaScript("document.querySelector('.markdown-body p:last-child').scrollIntoView({block:'end'});true")
                try await wait("reply tail can be scrolled into view") {
                    (try? await web.evaluateJavaScript("(()=>{const r=document.querySelector('.markdown-body p:last-child').getBoundingClientRect();return r.top>=0 && r.bottom<=innerHeight+1})()")) as? Bool == true
                }
                #expect(fixture.requests.contains {
                    if case .text = $0.operation {
                        true
                    } else {
                        false
                    }
                })
                #expect(try await web.evaluateJavaScript("document.querySelector('.markdown-body')?.textContent.includes('实施建议') && ![...document.querySelectorAll('.actions>button')].some(b=>b.textContent==='Load Complete Text')") as? Bool == true)
                #expect(fixture.sends == 0)
            }
        }

        @Test(arguments: ["codex", "antigravity"])
        func failedFullTextReadShowsInlineRetryAndWaitsToMarkRead(plugin: String) async throws {
            let fixture = Fixture(plugin: plugin), id = UUID(), turn = AgentReplyReadTests.completion()
            let answer = String(repeating: "Analysis paragraph.\n\n", count: 600) + "Verified final recommendation."
            fixture.completeAnswer = answer
            fixture.failText = true
            fixture.readingPane = AgentReplyReadTests.pane(fixture.instance)
            fixture.readingPane?.agentSession?.state = .doneWorking(summary: "Finished")
            fixture.readingPane?.agentSession?.completionTurn = turn
            fixture.state.messages = [.init(id: id, text: "Analyze", answer: "Analysis paragraph.", source: .init(fixture.instance), completionTurn: turn)]
            fixture.state.textReferences = [.init(messageID: id, part: .answer, byteCount: answer.utf8.count, sha256: SHA256.hash(data: Data(answer.utf8)).map { String(format: "%02x", $0) }.joined())]
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let chat = AgentChatConversationView(endpoint: fixture.endpoint, isVisible: true, fileSource: nil, openTerminal: { }, preferences: fixture.preferences)
                let host = NSHostingView(rootView: chat.environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait("inline full-text retry") {
                    (try? await web.evaluateJavaScript("[...document.querySelectorAll('.actions>button')].some(b=>b.textContent==='Load Complete Text')")) as? Bool == true && fixture.requests.contains {
                        if case .text = $0.operation {
                            true
                        } else {
                            false
                        }
                    }
                }
                #expect(fixture.reads == 0)
                fixture.failText = false
                _ = try await web.evaluateJavaScript("[...document.querySelectorAll('.actions>button')].find(b=>b.textContent==='Load Complete Text').click()")
                try await wait("complete retried reply and read receipt") {
                    (try? await web.evaluateJavaScript("document.querySelector('.markdown-body')?.textContent.includes('Verified final recommendation.')")) as? Bool == true && fixture.reads == 1
                }
                #expect(fixture.sends == 0)
            }
        }

        @Test(arguments: ["conversation", "process", "epoch", "hidden", "disconnected"])
        func fullTextReadCannotOutliveItsPresentation(change: String) async throws {
            let fixture = Fixture(plugin: "codex"), id = UUID()
            let answer = String(repeating: "Original conversation. ", count: 600) + "Obsolete reply tail."
            fixture.completeAnswer = answer
            fixture.holdText = true
            fixture.state.messages = [.init(id: id, text: "Analyze", answer: "Original preview", source: .init(fixture.instance))]
            fixture.state.textReferences = [.init(messageID: id, part: .answer, byteCount: answer.utf8.count, sha256: SHA256.hash(data: Data(answer.utf8)).map { String(format: "%02x", $0) }.joined())]
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                @MainActor
                func root(visible: Bool = true) -> some View {
                    AgentChatConversationView(endpoint: fixture.endpoint, isVisible: visible, fileSource: nil, openTerminal: { }, preferences: fixture.preferences).environment(\.scenePhase, .active)
                }
                let host = NSHostingView(rootView: root()), window = mount(host)
                defer {
                    for (_, continuation) in fixture.heldText {
                        continuation.resume(throwing: CancellationError())
                    }
                    fixture.heldText = []
                    window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait("held full-text read") { !fixture.heldText.isEmpty }
                try await wait("question controls remain independent") { fixture.requests.contains { $0.controlsOnly == true } }
                if change == "conversation" {
                    fixture.transition(replacingProcess: false, conversationID: "new-thread")
                }
                if change == "process" {
                    fixture.transition(replacingProcess: true, conversationID: fixture.instance.conversationID)
                }
                if change == "epoch" {
                    fixture.generation = UUID()
                }
                if change == "disconnected" {
                    fixture.connection.connected = false
                }
                let keepsPreview = change == "hidden" || change == "disconnected"
                if !keepsPreview {
                    fixture.state.messages = [.init(id: UUID(), text: "New", answer: "Current reply", source: .init(fixture.instance))]
                }
                host.rootView = root(visible: change != "hidden")
                if !keepsPreview {
                    try await wait("current conversation") { (try? await web.evaluateJavaScript("document.body.innerText.includes('Current reply')")) as? Bool == true }
                } else {
                    try await Task.sleep(for: .milliseconds(100))
                }
                fixture.holdText = false
                let readsBeforeRelease = fixture.requests.filter {
                    if case .text = $0.operation {
                        true
                    } else {
                        false
                    }
                }.count
                let held = fixture.heldText
                fixture.heldText = []
                for (response, continuation) in held {
                    continuation.resume(returning: response)
                }
                try await Task.sleep(for: .milliseconds(150))
                #expect(try await web.evaluateJavaScript("!document.body.innerText.includes('Obsolete reply tail.')") as? Bool == true)
                #expect(fixture.requests.filter {
                    if case .text = $0.operation {
                        true
                    } else {
                        false
                    }
                }.count == readsBeforeRelease, "Offsets: \(fixture.requests.compactMap { request -> Int? in if case let .text(_, offset) = request.operation { offset } else { nil } })")
                #expect(fixture.sends == 0)
            }
        }

        private func prepareLongText(_ fixture: Fixture, bytes: Int) -> UUID {
            let id = UUID(), suffix = "\n\nVerified reply tail."
            let answer = String(repeating: "x", count: bytes - suffix.utf8.count) + suffix
            fixture.completeAnswer = answer
            fixture.state.messages = [.init(id: id, text: "Analyze", answer: String(answer.prefix(AgentChatWire.previewBytes)), actions: [.init(id: "copy", title: "Copy Reply")], source: .init(fixture.instance), completionTurn: AgentReplyReadTests.completion())]
            fixture.state.textReferences = [.init(messageID: id, part: .answer, byteCount: bytes, sha256: SHA256.hash(data: Data(answer.utf8)).map { String(format: "%02x", $0) }.joined())]
            return id
        }

        @Test(arguments: ["codex", "antigravity"])
        func longTextContinuesWhileAnotherMessageUpdatesHistory(plugin: String) async throws {
            let fixture = Fixture(plugin: plugin)
            _ = prepareLongText(fixture, bytes: 96 * 1_024)
            fixture.textDelay = .milliseconds(180)
            fixture.changesHistory = true
            let chat = AgentChatConversationView(endpoint: fixture.endpoint, isVisible: true, fileSource: nil, openTerminal: { }, preferences: fixture.preferences)
            let host = NSHostingView(rootView: chat.environment(\.scenePhase, .active)), window = mount(host)
            defer { window.contentView = nil
                window.close()
            }
            let web = try await webView(in: host)
            try await wait("full reply during ongoing activity") { (try? await web.evaluateJavaScript("document.querySelector('.markdown-body')?.textContent.includes('Verified reply tail.')")) as? Bool == true }
            #expect(fixture.historyChanges >= 2)
            let offsets = fixture.requests.compactMap {
                request -> Int? in if case let .text(_, offset) = request.operation {
                    offset
                } else {
                    nil
                }
            }
            #expect(offsets == Array(stride(from: 0, to: 96 * 1_024, by: AgentChatWire.textChunkBytes)))
            #expect(fixture.sends == 0)
        }

        @Test(arguments: [false, true])
        func joiningAutomaticTextLeavesSendModelAndQuestionsOperable(question: Bool) async throws {
            let fixture = Fixture(plugin: "codex")
            _ = prepareLongText(fixture, bytes: 96 * 1_024)
            fixture.holdText = true
            if question {
                fixture.state.form = .init(requestID: "reading-question", request: .askUserQuestion(.init(questions: [.init(id: "one", question: "Choose", header: "Target", options: [.init(id: "yes", label: "Yes", description: "")], multiSelect: false)])))
            }
            let scope = "conversation:codex:\(fixture.instance.conversationID)"
            ChatDrafts(preferences: fixture.preferences, namespace: "agent.chat.draft.").setText("Next draft", host: fixture.endpoint.id, conversation: scope)
            let copied = LockIsolated("")
            let chat = withDependencies { $0[ClipboardClient.self].setString = { copied.setValue($0) } } operation: {
                AgentChatConversationView(endpoint: fixture.endpoint, isVisible: true, fileSource: nil, openTerminal: { }, preferences: fixture.preferences)
            }
            let host = NSHostingView(rootView: chat.environment(\.scenePhase, .active)), window = mount(host)
            defer {
                for (_, continuation) in fixture.heldText {
                    continuation.resume(throwing: CancellationError())
                }
                fixture.heldText = []
                window.contentView = nil
                window.close()
            }
            let web = try await webView(in: host)
            try await wait("automatic text in flight") {
                guard !fixture.heldText.isEmpty else { return false }
                return (try? await web.evaluateJavaScript("[...document.querySelectorAll('.actions>button')].some(b=>b.textContent==='Load Complete Text')")) as? Bool == true
            }
            _ = try await web.evaluateJavaScript("[...document.querySelectorAll('.actions>button')].find(b=>b.textContent==='Load Complete Text').click()")
            try await Task.sleep(for: .milliseconds(150))
            #expect(fixture.heldText.count == 1)
            @MainActor
            func enabled(_ object: NSObject) throws -> Bool {
                let selector = NSSelectorFromString("isAccessibilityEnabled")
                let implementation = try #require(object.method(for: selector))
                return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
            }
            if question {
                try await wait("question during text read") { self.accessible("Yes", in: host, attribute: "accessibilityLabel") != nil }
                try press(#require(accessible("Yes", in: host, attribute: "accessibilityLabel")))
                try press(#require(accessible("Submit Answers", in: host, attribute: "accessibilityLabel")))
                try await wait("question response delivered while text is held") { fixture.requests.contains {
                    if case .respond = $0.operation {
                        true
                    } else {
                        false
                    }
                } }
            } else {
                #expect(try enabled(#require(accessible("agent-chat-send", in: host))))
                #expect(try enabled(#require(accessible("agent-chat-model", in: host))))
                _ = try await web.evaluateJavaScript("document.querySelector('.actions>button').click()")
                try press(#require(accessible("agent-chat-send", in: host)))
                try await wait("send delivered while text is held") { fixture.sends == 1 }
            }
            fixture.holdText = false
            let held = fixture.heldText
            fixture.heldText = []
            for (response, continuation) in held {
                continuation.resume(returning: response)
            }
            try await wait("joined full reply") { (try? await web.evaluateJavaScript("document.querySelector('.markdown-body')?.textContent.includes('Verified reply tail.')")) as? Bool == true }
            let offsets = fixture.requests.compactMap {
                request -> Int? in if case let .text(_, offset) = request.operation {
                    offset
                } else {
                    nil
                }
            }
            #expect(offsets.count == Set(offsets).count)
            if !question {
                try await wait("joined copy") { copied.value == fixture.completeAnswer }
            }
        }

        @Test(arguments: [(524_288, "automatic"), (524_289, "load"), (524_289, "copy")])
        func overLimitReplyStaysUnreadWhenOnlyTheNoticeIsRendered(scenario: (Int, String)) async throws {
            let (bytes, action) = scenario
            let fixture = Fixture(plugin: "codex")
            _ = prepareLongText(fixture, bytes: bytes)
            fixture.readingPane = AgentReplyReadTests.pane(fixture.instance)
            fixture.readingPane?.agentSession?.state = .doneWorking(summary: "Finished")
            fixture.readingPane?.agentSession?.completionTurn = fixture.state.messages.first?.completionTurn
            let copied = LockIsolated("")
            let chat = withDependencies { $0[ClipboardClient.self].setString = { copied.setValue($0) } } operation: {
                AgentChatConversationView(endpoint: fixture.endpoint, isVisible: true, fileSource: nil, openTerminal: { }, preferences: fixture.preferences)
            }
            let host = NSHostingView(rootView: chat.environment(\.scenePhase, .active)), window = mount(host)
            defer { window.contentView = nil
                window.close()
            }
            let web = try await webView(in: host)
            if action != "automatic" {
                try await wait("oversize reply preview") { (try? await web.evaluateJavaScript("[...document.querySelectorAll('.actions>button')].some(b=>b.textContent==='Load Complete Text')")) as? Bool == true }
                #expect(fixture.reads == 0)
                _ = try await web.evaluateJavaScript(action == "load" ? "[...document.querySelectorAll('.actions>button')].find(b=>b.textContent==='Load Complete Text').click()" : "document.querySelector('.actions>button').click()")
            }
            try await wait("reply render decision") { (try? await web.evaluateJavaScript(bytes > 524_288 ? "document.querySelector('.markdown-body')?.textContent.includes('exceeds the automatic preview limit')" : "document.querySelector('.markdown-body')?.textContent.includes('Verified reply tail.')")) as? Bool == true }
            if bytes == 524_288 {
                try await wait("rendered reply marked read") { fixture.reads == 1 }
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(fixture.reads == (bytes == 524_288 ? 1 : 0))
            if action == "copy" {
                #expect(copied.value == fixture.completeAnswer)
            }
            #expect(fixture.sends == 0)
        }

        @Test(arguments: ["codex", "antigravity"], [("overlap", false), ("reverse", false), ("ordered", false), ("only", false), ("overlap", true), ("reverse", true), ("ordered", true), ("only", true)])
        func lastCopySelectionWinsWhileOriginalTextIsLoading(plugin: String, scenario: (String, Bool)) async throws {
            let (order, split) = scenario
            let fixture = Fixture(plugin: plugin)
            let longID = prepareLongText(fixture, bytes: 96 * 1_024), shortID = UUID()
            let answer = try #require(fixture.completeAnswer)
            fixture.holdText = true
            let other = Fixture(plugin: plugin)
            if split {
                other.state.messages = [.init(id: shortID, text: "Next", answer: "Short reply B", actions: [.init(id: "copy", title: "Copy Reply")], source: .init(other.instance))]
            } else {
                fixture.state.messages.append(.init(id: shortID, text: "Next", answer: "Short reply B", actions: [.init(id: "copy", title: "Copy Reply")], source: .init(fixture.instance)))
            }
            let writes = LockIsolated<[String]>([])
            let clipboard: ClipboardClient = {
                var value = ClipboardClient.previewValue
                value.setString = { text in writes.withValue { $0.append(text) } }
                return value
            }()
            let (chat, second) = withDependencies { $0[ClipboardClient.self] = clipboard } operation: {
                (
                    AgentChatConversationView(endpoint: fixture.endpoint, isVisible: true, fileSource: nil, openTerminal: { }, preferences: fixture.preferences),
                    AgentChatConversationView(endpoint: other.endpoint, isVisible: true, fileSource: nil, openTerminal: { }, preferences: other.preferences)
                )
            }
            let host = NSHostingView(rootView: HStack { chat
                if split {
                    second
                }
            }.environment(\.scenePhase, .active)), window = mount(host)
            window.setContentSize(.init(width: split ? 1_240 : 720, height: 800))
            defer {
                for (_, continuation) in fixture.heldText {
                    continuation.resume(throwing: CancellationError())
                }
                fixture.heldText = []
                window.contentView = nil
                window.close()
            }
            let web = try await webView(in: host)
            try await wait("held original reply") { !fixture.heldText.isEmpty }
            var secondWeb: WKWebView?
            if split {
                try await wait("second pane reply rendered") {
                    for candidate in self.webViews(in: host) {
                        if (try? await candidate.evaluateJavaScript("document.body.innerText.includes('Short reply B')")) as? Bool == true {
                            secondWeb = candidate
                            return true
                        }
                    }
                    return false
                }
            }
            @MainActor
            func copy(_ id: UUID) async throws {
                let web = id == shortID ? secondWeb ?? web : web
                let button = "document.querySelector('article[data-message-id=\"\(id.uuidString)\"] .actions>button')"
                try await wait("copy action rendered") { (try? await web.evaluateJavaScript("!!\(button)")) as? Bool == true }
                _ = try await web.evaluateJavaScript("\(button).click()")
            }
            @MainActor
            func releaseText() {
                fixture.holdText = false
                let held = fixture.heldText
                fixture.heldText = []
                for (response, continuation) in held {
                    continuation.resume(returning: response)
                }
            }
            if order == "reverse" {
                try await copy(shortID)
                try await wait("short reply copied first") { writes.value == ["Short reply B"] }
                try await copy(longID)
            } else {
                try await copy(longID)
                try await Task.sleep(for: .milliseconds(100))
                if order == "ordered" {
                    releaseText()
                    try await wait("long reply copied first") { writes.value == [answer] }
                }
                if order != "only" {
                    try await copy(shortID)
                    try await wait("last short reply copied") { writes.value.last == "Short reply B" }
                }
            }
            releaseText()
            try await wait("original text completes") { (try? await web.evaluateJavaScript("document.querySelector('.markdown-body')?.textContent.includes('Verified reply tail.')")) as? Bool == true }
            if order == "only" || order == "reverse" {
                try await wait("last long reply copied") { writes.value.last == answer }
            }
            try await Task.sleep(for: .milliseconds(150))
            let expected = switch order {
            case "overlap": ["Short reply B"]
            case "ordered": [answer, "Short reply B"]
            case "reverse": ["Short reply B", answer]
            default: [answer]
            }
            #expect(writes.value == expected)
            let offsets = fixture.requests.compactMap { request -> Int? in
                if case let .text(_, offset) = request.operation {
                    offset
                } else {
                    nil
                }
            }
            #expect(offsets == Array(stride(from: 0, to: 96 * 1_024, by: AgentChatWire.textChunkBytes)))
            #expect(fixture.sends == 0)
        }

        @Test(arguments: [1, 3, 4, 12])
        func automaticTextLeavesViewerCapacityForQuestionAndModelRequests(count: Int) async throws {
            let fixture = Fixture(plugin: "codex")
            _ = prepareLongText(fixture, bytes: 96 * 1_024)
            let original = try #require(fixture.state.messages.first), reference = try #require(fixture.state.textReferences.first)
            for _ in 1..<count {
                let id = UUID()
                fixture.state.messages.append(.init(id: id, text: original.text, answer: original.answer, source: original.source))
                fixture.state.textReferences.append(.init(messageID: id, part: .answer, byteCount: reference.byteCount, sha256: reference.sha256))
            }
            fixture.usesViewerQueue = true
            fixture.holdText = true
            fixture.state.form = .init(requestID: "queue-question", request: .askUserQuestion(.init(questions: [.init(id: "one", question: "Choose", header: "Target", options: [.init(id: "yes", label: "Yes", description: "")], multiSelect: false)])))
            let host = NSHostingView(rootView: AgentChatConversationView(endpoint: fixture.endpoint, isVisible: true, fileSource: nil, openTerminal: { }, preferences: fixture.preferences).environment(\.scenePhase, .active)), window = mount(host)
            defer {
                for (_, continuation) in fixture.heldText {
                    continuation.resume(throwing: CancellationError())
                }
                fixture.heldText = []
                window.contentView = nil
                window.close()
            }
            let web = try await webView(in: host)
            try await wait("body held while control and model requests reach the Host") {
                !fixture.heldText.isEmpty && fixture.deliveredRequests.contains { $0.controlsOnly == true }
                    && fixture.deliveredRequests.contains {
                        if case .models = $0.operation {
                            true
                        } else {
                            false
                        }
                    }
            }
            #expect(fixture.heldText.count == 1)
            try press(#require(accessible("Yes", in: host, attribute: "accessibilityLabel")))
            try press(#require(accessible("Submit Answers", in: host, attribute: "accessibilityLabel")))
            try await wait("question reaches Host before any body response is released") {
                fixture.deliveredRequests.contains {
                    if case .respond = $0.operation {
                        true
                    } else {
                        false
                    }
                }
            }
            #expect(fixture.heldText.count == 1 && fixture.requestQueue.waitingCount == 0)
            fixture.holdText = false
            let held = fixture.heldText
            fixture.heldText = []
            for (response, continuation) in held {
                continuation.resume(returning: response)
            }
            try await wait("all background replies complete") {
                (try? await web.evaluateJavaScript("[...document.querySelectorAll('.markdown-body')].filter(b=>b.textContent.includes('Verified reply tail.')).length")) as? Int == count
            }
            let offsets = fixture.requests.compactMap { request -> String? in
                if case let .text(ref, offset) = request.operation {
                    "\(ref.messageID):\(offset)"
                } else {
                    nil
                }
            }
            #expect(offsets.count == count * 12 && Set(offsets).count == offsets.count)
        }

        private func webViews(in view: NSView) -> [WKWebView] {
            if let web = view as? WKWebView {
                return [web]
            }
            return view.subviews.flatMap { webViews(in: $0) }
        }

        @Test(arguments: [1, 3, 4], [false, true])
        func multiplePanesReserveViewerCapacityAndKeepConnectionsIndependent(count: Int, separate: Bool) async throws {
            let shared = ViewerFileRequestQueue(), hostID = UUID()
            let fixtures = (0..<count).map { _ in Fixture(plugin: "codex", hostID: hostID) }
            let first = fixtures[0]
            for fixture in fixtures {
                _ = prepareLongText(fixture, bytes: 96 * 1_024)
                fixture.usesViewerQueue = true
                fixture.holdText = true
                if !separate {
                    fixture.requestQueue = shared
                }
            }
            first.state.form = .init(requestID: "split-question", request: .askUserQuestion(.init(questions: [.init(id: "one", question: "Choose", header: "Target", options: [.init(id: "yes", label: "Yes", description: "")], multiSelect: false)])))
            let host = NSHostingView(rootView: HStack(spacing: 0) {
                ForEach(fixtures.indices, id: \.self) { index in
                    AgentChatConversationView(endpoint: fixtures[index].endpoint, isVisible: true, isActive: index == 0, fileSource: nil, openTerminal: { }, preferences: fixtures[index].preferences)
                        .id(fixtures[index].endpoint.id)
                }
            }.environment(\.scenePhase, .active)), window = mount(host)
            window.setContentSize(.init(width: 1_240, height: 800))
            defer {
                for fixture in fixtures {
                    for (_, continuation) in fixture.heldText {
                        continuation.resume(throwing: CancellationError())
                    }
                    fixture.heldText = []
                }
                window.contentView = nil
                window.close()
            }
            let heldCount = separate ? count : min(count, FileBrowserLimits.maximumConcurrentRequests - 1)
            try await wait("all panes mounted with text held and controls reaching the Host") {
                fixtures.reduce(0) { $0 + $1.heldText.count } == heldCount && first.deliveredRequests.contains { $0.controlsOnly == true }
                    && fixtures.allSatisfy { $0.deliveredRequests.contains {
                        if case .models = $0.operation {
                            true
                        } else {
                            false
                        }
                    } }
            }
            try press(#require(accessible("Yes", in: host, attribute: "accessibilityLabel")))
            try press(#require(accessible("Submit Answers", in: host, attribute: "accessibilityLabel")))
            try await wait("answer arrives before releasing any pane's body") {
                first.deliveredRequests.contains {
                    if case .respond = $0.operation {
                        true
                    } else {
                        false
                    }
                }
            }
            #expect(fixtures.reduce(0) { $0 + $1.heldText.count } == heldCount)
            if !separate && count == 4 {
                #expect(shared.waitingCount == 1)
            }
            for fixture in fixtures {
                fixture.holdText = false
                let held = fixture.heldText
                fixture.heldText = []
                for (response, continuation) in held {
                    continuation.resume(returning: response)
                }
            }
            try await wait("all split replies finish without duplicate chunks") {
                let webs = self.webViews(in: host)
                guard webs.count == count else { return false }
                for web in webs {
                    guard (try? await web.evaluateJavaScript("document.querySelector('.markdown-body')?.textContent.includes('Verified reply tail.')")) as? Bool == true else { return false }
                }
                return true
            }
            for fixture in fixtures {
                let offsets = fixture.requests.compactMap { request -> Int? in
                    if case let .text(_, offset) = request.operation {
                        offset
                    } else {
                        nil
                    }
                }
                #expect(offsets == Array(stride(from: 0, to: 96 * 1_024, by: AgentChatWire.textChunkBytes)))
            }
        }

        @Test(arguments: ["workflow", "legacy", "unqualified", "draft-cursor"])
        func navigationUsesCurrentOwnershipAndAdvertisedEligibility(mode: String) async throws {
            let fixture = Fixture(plugin: "antigravity")
            if mode == "draft-cursor" {
                fixture.instance.readiness = .unavailable
                fixture.state = .init(hostID: fixture.instance.hostID, instance: fixture.instance)
            }
            fixture.state.canNavigate = mode == "legacy" ? nil : true
            fixture.state.navigationSelection = mode == "unqualified" ? nil : .terminal
            fixture.state.workflowID = mode == "workflow" ? UUID() : nil
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpointWithPane, showsHeader: false) { _ in Color.clear }
                    .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                @MainActor
                func enabled() -> Bool {
                    guard let button = self.accessible("agent-chat-up", in: host) else { return false }
                    let selector = NSSelectorFromString("isAccessibilityEnabled")
                    guard let implementation = button.method(for: selector) else { return false }
                    return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(button, selector)
                }
                try await wait { self.accessible("agent-chat-up", in: host) != nil && fixture.requests.contains { $0.controlsOnly == true } }
                #expect(enabled() == (mode == "draft-cursor"))
                #expect(fixture.nativeKeys.isEmpty)
                fixture.state.workflowID = nil
                fixture.state.canNavigate = true
                fixture.state.navigationSelection = .terminal
                try await wait("navigation eligibility restored") { enabled() }
                try press(#require(accessible("agent-chat-up", in: host)))
                try press(#require(accessible("agent-chat-down", in: host)))
                try await wait { fixture.nativeKeys == [.up, .down] }
            }
        }

        @Test(arguments: ["ready", "busy-native", "busy-tui", "awaiting-human"])
        func workflowReservedChatAllowsModelSwitchAccordingToReadiness(mode: String) async throws {
            let fixture = Fixture(plugin: "codex")
            fixture.instance.readiness = switch mode {
            case "ready": .ready
            case "awaiting-human": .awaitingHuman
            default: .busy
            }
            fixture.state = .init(hostID: fixture.instance.hostID, instance: fixture.instance)
            fixture.state.workflowID = UUID()
            fixture.state.canNavigate = true
            fixture.state.navigationSelection = .terminal
            fixture.state.supportsWorkingModelSwitch = mode == "busy-native" || mode == "awaiting-human"
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpointWithPane, showsHeader: false) { _ in Color.clear }
                    .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                @MainActor
                func isEnabled(_ identifier: String) -> Bool? {
                    guard let button = self.accessible(identifier, in: host) else { return nil }
                    let selector = NSSelectorFromString("isAccessibilityEnabled")
                    guard let implementation = button.method(for: selector) else { return nil }
                    return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(button, selector)
                }
                let expectedModelEnabled = mode == "ready" || mode == "busy-native"
                try await wait("model button readiness settled") {
                    isEnabled("agent-chat-model") == expectedModelEnabled && isEnabled("agent-chat-up") == false
                }
                #expect(isEnabled("agent-chat-model") == expectedModelEnabled)
                #expect(isEnabled("agent-chat-up") == false)
                #expect(isEnabled("agent-chat-send") == false)
            }
        }

        @Test
        func queuedNavigationKeepsTheSelectionFromEachClick() async throws {
            let fixture = Fixture(plugin: "codex", conversationID: "")
            let a = AgentChatNavigationSelection.native(serverPID: 124, runtimeID: "native", conversationID: "A")
            let b = AgentChatNavigationSelection.native(serverPID: 124, runtimeID: "native", conversationID: "B")
            fixture.state.navigationSelection = a
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpointWithPane, showsHeader: false) { _ in Color.clear }
                    .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer { fixture.releaseNavigation()
                    window.contentView = nil
                    window.close()
                }
                try await wait { self.accessible("agent-chat-up", in: host) != nil && fixture.requests.contains { $0.controlsOnly == true } }
                fixture.holdNavigation = true
                try press(#require(accessible("agent-chat-up", in: host)))
                try await wait { fixture.heldNavigation != nil }
                try press(#require(accessible("agent-chat-down", in: host)))
                let reads = fixture.requests.filter { $0.controlsOnly == true }.count
                fixture.state.navigationSelection = b
                try await wait { fixture.requests.filter { $0.controlsOnly == true }.count > reads }
                #expect(fixture.navigationSelections == [a])
                fixture.releaseNavigation()
                try await wait { fixture.nativeKeys == [.up, .down] }
                #expect(fixture.navigationSelections == [a, a])
                try press(#require(accessible("agent-chat-up", in: host)))
                try await wait { fixture.nativeKeys.count == 3 }
                #expect(fixture.navigationSelections.last == b)
            }
        }

        @Test(arguments: ["codex", "antigravity"], [390.0, 720.0])
        func composerMovesToolsWithoutReplacingEditor(plugin: String, width: Double) async throws {
            let fixture = Fixture(plugin: plugin)
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpointWithPane, showsHeader: false) { _ in TerminalProbe(fixture: fixture) }
                    .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                window.setContentSize(.init(width: width, height: 650))
                defer { window.contentView = nil
                    window.close()
                }
                try await wait("composer loaded") { self.accessible("Model and reasoning: Native Test Model · High", in: host, attribute: "accessibilityLabel") != nil }
                let editor = try #require(editor(in: host))
                @MainActor
                func frame(_ id: String) throws -> CGRect {
                    let control = try #require(self.accessible(id, in: host))
                    let selector = NSSelectorFromString("accessibilityFrame")
                    let implementation = try #require(control.method(for: selector))
                    return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(control, selector)
                }
                let draft = String(repeating: "A long local draft 中文\n", count: 15)
                editor.insertText(draft, replacementRange: .init(location: NSNotFound, length: 0))
                try await wait("idle tools flank editor") { try frame("agent-chat-voice").midY > frame("agent-chat-model").midY + 10 }
                #expect(try frame("agent-chat-attachments").maxX <= window.convertToScreen(editor.convert(editor.bounds, to: nil)).minX + 1)
                #expect(try frame("agent-chat-model").minX < frame("agent-chat-commands").minX)
                #expect(window.makeFirstResponder(editor))
                try await wait("focused tools move to toolbar") { try abs(frame("agent-chat-voice").midY - frame("agent-chat-model").midY) < 3 }
                #expect(self.editor(in: host) === editor && window.firstResponder === editor)
                #expect(editor.string == draft)
                let order = ["agent-chat-attachments", "agent-chat-model", "agent-chat-commands", "agent-chat-phrases", "agent-chat-refresh", "agent-chat-down", "agent-chat-up", "agent-chat-voice"]
                let frames = try order.map(frame)
                for (left, right) in zip(frames, frames.dropFirst()) {
                    #expect(left.maxX <= right.minX + 1)
                }
                let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
                #expect(try #require(frames.first).minX >= bounds.minX && #require(frames.last).maxX <= bounds.maxX)
                try press(#require(accessible("agent-chat-down", in: host)))
                try press(#require(accessible("agent-chat-up", in: host)))
                try await wait("native directions delivered") { fixture.nativeKeys == [.down, .up] }
                #expect(editor.string == draft && fixture.sends == 0)
                #expect(window.makeFirstResponder(nil))
                try await wait("idle controls restored") { try frame("agent-chat-voice").midY > frame("agent-chat-model").midY + 10 }
                #expect(self.editor(in: host) === editor && editor.string == draft)
            }
        }

        @Test(arguments: ["codex", "claude-code", "antigravity"], [199.0, 390.0, 1_000.0])
        func externalModeControlKeepsReadingPositionAndDoesNotFocusComposer(plugin: String, width: Double) async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: plugin)
            let presentation = AgentChatPresentation(preferences: fixture.preferences)
            presentation.setChat(true, for: fixture.endpoint)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let root = VStack(spacing: 0) {
                    AgentChatDisplayModePicker(endpoint: fixture.endpoint, presentation: presentation)
                    AgentChatPane(endpoint: fixture.endpoint, showsHeader: false) { _ in TerminalProbe(fixture: fixture) }
                }.environment(\.agentChatPresentation, presentation).environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                let host = NSHostingView(rootView: root), window = mount(host)
                window.setContentSize(.init(width: width, height: 800))
                defer { window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait("plain reply renderer") { (try? await web.evaluateJavaScript("document.documentElement.classList.contains('agent-chat') && document.body.innerText.includes('Original native answer')")) as? Bool == true }
                let editor = try #require(editor(in: host))
                #expect(!editor.autoFocus && window.firstResponder !== editor)
                try await wait("current model title") {
                    self.accessible("Model and reasoning: Native Test Model · High", in: host, attribute: "accessibilityLabel") != nil
                }
                let content = window.convertToScreen(host.convert(host.bounds, to: nil))
                for id in ["agent-chat-attachments", "agent-chat-voice", "agent-chat-commands", "agent-chat-phrases", "agent-chat-model"] {
                    let control = try #require(accessible(id, in: host))
                    let selector = NSSelectorFromString("accessibilityFrame")
                    try #require(control.responds(to: selector))
                    let implementation = try #require(control.method(for: selector))
                    let frame = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(control, selector)
                    #expect(frame.width > 0 && frame.minX >= content.minX - 1 && frame.maxX <= content.maxX + 1)
                }
                editor.insertText("Keep this local draft", replacementRange: .init(location: NSNotFound, length: 0))
                _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-1})); window.scrollTo(0,180); void 0")
                try await wait("manual reading position") { (try? await web.evaluateJavaScript("window.scrollY")) as? Double == 180 }
                try switchDisplay(chat: false, in: host)
                try await wait { fixture.terminalVisible }
                #expect(!presentation.showsChat(for: fixture.endpoint))
                try switchDisplay(chat: true, in: host)
                try await wait { !fixture.terminalVisible }
                #expect(try await webView(in: host) === web)
                #expect(try await web.evaluateJavaScript("window.scrollY") as? Double == 180)
                #expect(editor.string == "Keep this local draft" && fixture.sends == 0)
                #expect(window.firstResponder !== editor)
            }
        }

        @Test(arguments: ["codex", "claude-code", "antigravity"])
        func modelButtonTracksConfirmedSelectionWithoutOpeningPicker(plugin: String) async throws {
            let fixture = Fixture(plugin: plugin)
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                _ = try await webView(in: host)
                for (selection, title) in [
                    (AgentModelSelection(model: "test-model", effort: "xhigh"), "Native Test Model · Xhigh"),
                    (.init(model: "test-model", effort: nil), "Native Test Model"),
                    (.init(model: "native-id", effort: "low"), "native-id · Low"),
                    (nil, "Model & Effort"),
                ] as [(AgentModelSelection?, String)] {
                    fixture.modelSelection = selection
                    try await wait("refresh control") { self.accessible("Refresh chat", in: host, attribute: "accessibilityLabel") != nil }
                    try press(#require(accessible("Refresh chat", in: host, attribute: "accessibilityLabel")))
                    try await wait("confirmed model label: \(title)") { self.accessible("Model and reasoning: \(title)", in: host, attribute: "accessibilityLabel") != nil }
                }
                #expect(fixture.requests.allSatisfy { !$0.operation.isMutation })
            }
        }

        @Test(arguments: [false, true])
        func contentMenuUsesClickedHostAndPaneWithoutCoveringComposer(remote: Bool) async throws {
            let fixture = Fixture(plugin: "antigravity")
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            var targets: [String] = []
            var actions = 0
            let copied = LockIsolated("")
            try await withDependencies {
                $0[PreferencesService.self] = fixture.preferences
                $0[ClipboardClient.self].setString = { copied.setValue($0) }
            } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint, fileSource: { instance in
                    .remote(hostID: remote ? "paired-host" : "local", paneID: instance.paneID, connection: nil)
                }) { _ in TerminalProbe(fixture: fixture) }
                    .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                    .environment(\.agentManagementMenu) { host, pane in
                        targets.append("\(host ?? "local"):\(pane)")
                        return [.button(title: "Agent Info", action: { actions += 1 })]
                    })
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait { (try? await web.evaluateJavaScript("document.body.innerText.includes('Original native answer')")) as? Bool == true }
                @MainActor
                func catchers(_ view: NSView) -> [NSView] {
                    (String(describing: type(of: view)).contains("StableContextMenuCatcherView") ? [view] : []) + view.subviews.flatMap(catchers)
                }
                let found = catchers(host)
                try #require(found.count == 1)
                let catcher = try #require(found.first)
                let editor = try #require(editor(in: host))
                #expect(!catcher.convert(catcher.bounds, to: host).intersects(editor.convert(editor.bounds, to: host)))
                _ = try await web.evaluateJavaScript("const text = document.createTextNode('Selected chat reply'); document.body.append(text); const range = document.createRange(); range.selectNodeContents(text); window.getSelection().removeAllRanges(); window.getSelection().addRange(range); void 0")
                window.makeFirstResponder(editor)
                let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: web.convert(.init(x: 10, y: 10), to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                let menu = try #require(catcher.menu(for: event))
                #expect(menu.items.map(\.title) == ["Copy", "", "Agent Info"])
                let copy = try #require(menu.item(withTitle: "Copy"))
                let copyTarget = try #require(copy.target as? NSObject)
                copyTarget.perform(copy.action, with: copy)
                try await wait("copy from clicked chat, despite composer focus") { copied.value == "Selected chat reply" }
                #expect(try await web.evaluateJavaScript("window.getSelection().toString()") as? String == "Selected chat reply")
                let item = try #require(menu.item(withTitle: "Agent Info"))
                let target = try #require(item.target as? NSObject)
                target.perform(item.action, with: item)
                #expect(actions == 1 && targets == ["\(remote ? "paired-host" : "local"):%1"])
                #expect(fixture.sends == 0 && fixture.terminalCreations == 1)
            }
        }

        @Test(arguments: ["codex", "claude-code", "antigravity"], [false, true])
        func slowModelDiscoveryDoesNotDelayRepliesFormsOrReceipts(plugin: String, fails: Bool) async throws {
            let fixture = Fixture(plugin: plugin)
            fixture.holdNextModelRead = true
            let scope = "conversation:\(plugin):\(fixture.instance.conversationID)"
            let drafts = ChatDrafts(preferences: fixture.preferences, namespace: "agent.chat.draft.")
            drafts.setText("Unconfirmed message", host: fixture.endpoint.id, conversation: scope)
            let attempt = try drafts.beginSend(host: fixture.endpoint.id, conversation: scope, hostID: fixture.instance.hostID, instance: fixture.instance)
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer { fixture.releaseModels()
                    window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait("model discovery suspended") { !fixture.heldModels.isEmpty }
                let old = try #require(fixture.state.messages.first)
                fixture.state.messages = [.init(id: old.id, text: old.text, answer: "Reply while model discovery waits", source: .init(fixture.instance))]
                fixture.state.form = .init(requestID: "question-while-loading", request: .askUserQuestion(.init(questions: [.init(id: "one", question: "Question during model discovery", header: "Question", options: [.init(id: "yes", label: "Yes", description: "")], multiSelect: false)])))
                fixture.receiptIDs.insert(attempt.id)
                try await wait("independent snapshot and receipt") {
                    let visible = (try? await web.evaluateJavaScript("document.body.innerText.includes('Reply while model discovery waits')")) as? Bool == true
                    return fixture.storedDraft(scope).attempt == nil && self.accessible("agent-chat-response-form", in: host) != nil && visible
                }
                #expect(fixture.heldModels.count == 1)
                #expect(fixture.requests.filter {
                    if case .snapshot = $0.operation {
                        true
                    } else {
                        false
                    }
                }.count >= 2)
                fixture.releaseModels(failing: fails)
                if !fails {
                    try await wait("model name after discovery") { self.accessible("Model and reasoning: Native Test Model · High", in: host, attribute: "accessibilityLabel") != nil }
                }
                fixture.state.messages = [.init(id: old.id, text: old.text, answer: "Reply after model discovery completes", source: .init(fixture.instance))]
                try await wait("polling after model completion or failure") {
                    (try? await web.evaluateJavaScript("document.body.innerText.includes('Reply after model discovery completes')")) as? Bool == true
                }
                #expect(fixture.sends == 0 && fixture.terminalCreations == 1)
            }
        }

        @Test(arguments: ["codex", "claude-code", "antigravity"], [false, true])
        func lateModelResultCannotOverwriteAReplacementBinding(plugin: String, replacesProcess: Bool) async throws {
            let fixture = Fixture(plugin: plugin)
            fixture.modelName = "Obsolete Model"
            fixture.holdNextModelRead = true
            let original = fixture.instance
            let scope = "conversation:\(plugin):\(original.conversationID)"
            let drafts = ChatDrafts(preferences: fixture.preferences, namespace: "agent.chat.draft.")
            drafts.setText("Original draft", host: fixture.endpoint.id, conversation: scope)
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                @MainActor
                func root() -> some View {
                    AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                }
                let host = NSHostingView(rootView: root()), window = mount(host)
                defer { fixture.releaseModels()
                    window.contentView = nil
                    window.close()
                }
                _ = try await webView(in: host)
                try await wait("old model query suspended") { !fixture.heldModels.isEmpty }
                fixture.transition(replacingProcess: replacesProcess, conversationID: replacesProcess ? original.conversationID : UUID().uuidString)
                fixture.modelName = "Replacement Model"
                host.rootView = root()
                try await wait("replacement model query") { self.accessible("Model and reasoning: Replacement Model · High", in: host, attribute: "accessibilityLabel") != nil }
                #expect(fixture.heldModels.count == 1)
                fixture.releaseModels()
                try await Task.sleep(for: .milliseconds(150))
                #expect(accessible("Model and reasoning: Replacement Model · High", in: host, attribute: "accessibilityLabel") != nil)
                #expect(accessible("Model and reasoning: Obsolete Model · High", in: host, attribute: "accessibilityLabel") == nil)
                #expect(fixture.storedDraft(scope).text == "Original draft")
                #expect(fixture.sends == 0 && fixture.terminalCreations == 1)
            }
        }

        @Test(arguments: [nil, false, true] as [Bool?])
        func unavailableHostKeepsTerminalInputAndDoesNotReadChat(savedChoice: Bool?) async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: "codex")
            fixture.connection.supported = false
            if let savedChoice {
                fixture.preferences.setBool(value: savedChoice, forKey: fixture.endpoint.preferenceKey)
            }
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                @MainActor
                func root() -> some View {
                    AgentChatPane(endpoint: fixture.endpoint, onModeChange: { fixture.mode = $0 }) { _ in TerminalProbe(fixture: fixture) }
                        .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                }
                let host = NSHostingView(rootView: root())
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                for (connected, ready) in [(true, true), (true, false), (false, false), (true, true)] {
                    fixture.connection.connected = connected
                    fixture.connection.ready = ready
                    host.rootView = root()
                    try await Task.sleep(for: .milliseconds(200))
                    #expect(fixture.mode == false && fixture.terminalVisible)
                    #expect(editor(in: host) == nil)
                    #expect(fixture.requests.isEmpty && fixture.sends == 0)
                    #expect(fixture.terminalCreations == 1)
                }
                #expect(fixture.preferences.optionalBool(fixture.endpoint.preferenceKey) == savedChoice)
            }
        }

        @Test(arguments: [false, true])
        func supportedChatRetainsRendererAndDraftAcrossDisconnect(lateCapability: Bool) async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: "codex")
            let presentation = AgentChatPresentation(preferences: fixture.preferences, defaultShowsChat: true)
            fixture.connection.supported = !lateCapability
            fixture.connection.ready = !lateCapability
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                @MainActor
                func root() -> some View {
                    AgentChatPane(endpoint: fixture.endpoint, onModeChange: { fixture.mode = $0 }) { _ in TerminalProbe(fixture: fixture) }
                        .environment(\.agentChatPresentation, presentation)
                        .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                }
                let host = NSHostingView(rootView: root()), window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                if lateCapability {
                    try await Task.sleep(for: .milliseconds(200))
                    #expect(fixture.mode == false && fixture.terminalVisible)
                    #expect(fixture.requests.isEmpty && editor(in: host) == nil)
                    fixture.connection.supported = true
                    fixture.connection.ready = true
                    host.rootView = root()
                }
                let web = try await webView(in: host)
                try await wait { fixture.mode == true && !fixture.terminalVisible }
                let field = try #require(editor(in: host))
                field.insertText("Keep this draft", replacementRange: .init(location: NSNotFound, length: 0))

                fixture.connection.connected = false
                fixture.connection.ready = false
                fixture.connection.supported = false
                fixture.generation = UUID()
                host.rootView = root()
                try await Task.sleep(for: .milliseconds(200))
                let offlineRequests = fixture.requests.count
                #expect(fixture.mode == true && !fixture.terminalVisible)
                #expect(try await webView(in: host) === web)
                #expect(editor(in: host) === field && field.string == "Keep this draft")
                try await Task.sleep(for: .milliseconds(800))
                #expect(fixture.requests.count == offlineRequests)

                fixture.connection.connected = true
                fixture.connection.ready = true
                fixture.connection.supported = true
                fixture.generation = UUID()
                host.rootView = root()
                try await wait("Chat reads resume after reconnect") { fixture.requests.count > offlineRequests }
                #expect(fixture.mode == true && !fixture.terminalVisible)
                #expect(try await webView(in: host) === web)
                #expect(editor(in: host) === field && field.string == "Keep this draft")
                #expect(fixture.sends == 0 && fixture.terminalCreations == 1)
                #expect(fixture.preferences.optionalBool(fixture.endpoint.preferenceKey) == nil)
            }
        }

        @Test(arguments: [false, true])
        func aRunningMessageDoesNotShowRecoveryWarnings(legacyHost: Bool) async throws {
            let fixture = Fixture(plugin: "codex")
            fixture.instance.readiness = .busy
            fixture.state = .init(hostID: fixture.instance.hostID, instance: fixture.instance)
            let id = UUID()
            fixture.state.messages = [.init(id: id, text: "Build the app", answer: nil, pending: true, source: .init(fixture.instance))]
            fixture.state.pendingMessage = .init(id: id, instance: fixture.instance)
            if legacyHost {
                fixture.state.inputIssue = "This Agent has an unfinished message. Open its terminal for questions or approvals."
            }
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                _ = try await webView(in: host)
                let editor = try #require(editor(in: host))
                editor.insertText("A follow-up", replacementRange: .init(location: NSNotFound, length: 0))
                editor.send?()
                #expect(self.accessible("agent-chat-input-notice", in: host) == nil)
                #expect(self.accessible("agent-chat-stop-waiting", in: host) == nil)
                #expect(fixture.sends == 0)

                fixture.state.inputIssue = "Lost write reply"
                try await wait("unconfirmed delivery") { self.accessible("agent-chat-stop-waiting", in: host) != nil }
                #expect(self.accessible("agent-chat-input-notice", in: host) != nil)
                #expect(fixture.state.composerNotice == "Lost write reply")
                #expect(fixture.sends == 0 && fixture.stops == 0)
            }
        }

        @Test
        func busyReplacementKeepsThePreviousWaitRecoverable() {
            let fixture = Fixture(plugin: "codex")
            let original = fixture.instance
            fixture.transition(replacingProcess: true, conversationID: original.conversationID)
            fixture.instance.readiness = .busy
            fixture.state = .init(hostID: fixture.instance.hostID, instance: fixture.instance)
            fixture.state.pendingMessage = .init(id: UUID(), instance: original)
            #expect(fixture.state.composerNotice != nil)
        }

        @Test(arguments: ["codex", "claude-code", "antigravity", "traex"])
        func busyAgentOffersSendOnlyWithHostSupportAndNoQuestion(plugin: String) async throws {
            let fixture = Fixture(plugin: plugin)
            fixture.instance.readiness = .busy
            fixture.state = .init(hostID: fixture.instance.hostID, instance: fixture.instance)
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                _ = try await webView(in: host)
                let editor = try #require(editor(in: host))
                editor.insertText("Add this detail", replacementRange: .init(location: NSNotFound, length: 0))
                editor.send?()
                #expect(fixture.sends == 0)
                fixture.state.canSendWhileBusy = true
                fixture.state.pendingQuestionCount = 1
                try await wait("question") { self.accessible("agent-chat-native-question", in: host) != nil }
                editor.send?()
                #expect(fixture.sends == 0)
                fixture.state.pendingQuestionCount = 0
                try await wait("native follow-up") { self.accessible("agent-chat-send", in: host) != nil }
                try press(#require(accessible("agent-chat-send", in: host)))
                try await wait("follow-up receipt") { fixture.sends == 1 && editor.string.isEmpty }
                #expect(fixture.requests.contains {
                    if case let .send(_, text) = $0.operation {
                        return text == "Add this detail" && $0.expectedInstance?.readiness == .busy
                    }
                    return false
                })
                #expect(self.accessible("agent-chat-send", in: host) == nil)
            }
        }

        @Test
        func compactComposerGrowsAndShrinksWithText() async throws {
            let fixture = Fixture(plugin: "codex")
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer {
                    window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait { (try? await web.evaluateJavaScript("document.body.innerText.includes('Original native answer')")) as? Bool == true }
                let editor = try #require(editor(in: host))
                let scroll = try #require(editor.enclosingScrollView)
                let single = scroll.frame.height
                let font = try #require(editor.font)
                let line = try #require(editor.layoutManager?.defaultLineHeight(for: font))
                let height = web.convert(web.bounds, to: nil).minY
                // Account for the 44-point toolbar, 6-point gap and 10-point outer insets.
                let composerHeight = height - (44 + 6 + 20)
                #expect(composerHeight <= max(44, single + 18) + 1)
                #expect(single <= line + 9)
                #expect(OrbieSendButton.minimumHitSize == 44)
                editor.insertText(String(repeating: "A line\n", count: 10), replacementRange: .init(location: NSNotFound, length: 0))
                try await wait("multiline editor") { scroll.frame.height > single + line * 4 }
                #expect(scroll.frame.height <= line * 6 + 9)
                editor.insertText("", replacementRange: .init(location: 0, length: editor.string.utf16.count))
                try await wait("single-line editor") { scroll.frame.height == single }
            }
        }

        @Test(arguments: ["codex", "claude-code", "antigravity"])
        func pendingSendRendersBeforeReceiptAndHistory(plugin: String) async throws {
            let fixture = Fixture(plugin: plugin)
            fixture.holdSend = true
            let route = fixture.endpointWithPane
            fixture.preferences.setBool(value: true, forKey: route.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: route) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer {
                    fixture.heldSend?.1.resume(throwing: CancellationError())
                    for (page, continuation) in fixture.heldHistory {
                        continuation.resume(returning: page)
                    }
                    window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait { (try? await web.evaluateJavaScript("document.body.innerText.includes('Original native answer')")) as? Bool == true }
                let editor = try #require(editor(in: host))
                _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-1})); window.scrollTo(0,180); void 0")
                editor.insertText("Message preview", replacementRange: .init(location: NSNotFound, length: 0))
                try await wait { self.accessible("agent-chat-send", in: host) != nil }
                editor.send?()
                try await wait { fixture.heldSend != nil }
                let (receipt, continuation) = try #require(fixture.heldSend)
                let id = try #require(receipt.acceptedMessageID)
                let row = "document.querySelector('article[data-message-id=\"\(id.uuidString)\"]')"
                try await wait("local preview without a receipt") {
                    let script = "\(row)?.innerText.includes('Message preview') && \(row).innerText.includes('Sending…') && \(row).getBoundingClientRect().top < innerHeight"
                    guard editor.string.isEmpty else { return false }
                    return (try? await web.evaluateJavaScript(script)) as? Bool == true
                }
                #expect(self.accessible("Previous send is unconfirmed.", in: host, attribute: "accessibilityLabel") == nil)
                let cached = try #require(AgentChatPageCache.shared.latest(for: route))
                #expect(cached.messages == fixture.state.messages)
                editor.insertText("Next draft", replacementRange: .init(location: NSNotFound, length: 0))
                editor.send?()
                #expect(fixture.sends == 1)

                fixture.holdHistory = true
                fixture.state.messages.append(.init(id: id, text: "Message preview", answer: "Received", source: .init(fixture.instance)))
                fixture.heldSend = nil
                continuation.resume(returning: receipt)
                try await wait("local preview until history is available") {
                    guard !fixture.heldHistory.isEmpty else { return false }
                    return (try? await web.evaluateJavaScript("\(row)?.innerText.includes('Syncing conversation…')")) as? Bool == true
                }
                fixture.holdHistory = false
                for (page, continuation) in fixture.heldHistory {
                    continuation.resume(returning: page)
                }
                fixture.heldHistory = []
                try await wait("the Host row replaces the preview") {
                    (try? await web.evaluateJavaScript("\(row)?.innerText.includes('Received')")) as? Bool == true
                }
                #expect(try await web.evaluateJavaScript("document.body.innerText.split('Message preview').length - 1") as? Int == 1)
                #expect(fixture.sends == 1 && editor.string == "Next draft")
            }
        }

        @Test(arguments: [false, true])
        func rejectedFollowUpKeepsTheDraftAndRequiresAnotherSend(typedWhileSending: Bool) async throws {
            let fixture = Fixture(plugin: "codex")
            fixture.instance.readiness = .busy
            fixture.state = .init(hostID: fixture.instance.hostID, instance: fixture.instance)
            fixture.state.canSendWhileBusy = true
            fixture.rejectSend = true
            fixture.holdSend = true
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer {
                    fixture.heldSend?.1.resume(throwing: CancellationError())
                    window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                let editor = try #require(editor(in: host))
                editor.insertText("Keep me", replacementRange: .init(location: NSNotFound, length: 0))
                try await wait { self.accessible("agent-chat-send", in: host) != nil }
                editor.send?()
                try await wait("show the in-flight follow-up") {
                    guard fixture.heldSend != nil, editor.string.isEmpty else { return false }
                    return (try? await web.evaluateJavaScript("document.body.innerText.includes('Keep me')")) as? Bool == true
                }
                if typedWhileSending {
                    editor.insertText("Next", replacementRange: .init(location: NSNotFound, length: 0))
                }
                let (receipt, continuation) = try #require(fixture.heldSend)
                fixture.heldSend = nil
                fixture.holdSend = false
                continuation.resume(returning: receipt)
                try await wait("blocked follow-up") {
                    guard self.accessible("agent-chat-send-rejected", in: host) != nil else { return false }
                    return (try? await web.evaluateJavaScript("document.body.innerText.includes('Keep me')")) as? Bool == false
                }
                #expect(fixture.sends == 1 && editor.string == (typedWhileSending ? "Keep me\n\nNext" : "Keep me"))
                fixture.rejectSend = false
                editor.send?()
                try await wait("explicit retry") { fixture.sends == 2 && editor.string.isEmpty }
                #expect(self.accessible("agent-chat-send-rejected", in: host) == nil)
            }
        }

        @Test
        func uncertainSendKeepsOriginalDraftAndIsNeverReplayed() async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: "antigravity")
            fixture.failSend = true
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                _ = try await webView(in: host)
                try await wait { self.editor(in: host) != nil }
                let editor = try #require(editor(in: host))
                editor.insertText("Keep this send", replacementRange: .init(location: NSNotFound, length: 0))
                try await Task.sleep(for: .milliseconds(100))
                editor.send?()
                try await wait { fixture.sends == 1 }
                let drafts = ChatDrafts(preferences: fixture.preferences, namespace: "agent.chat.draft.")
                let scope = "conversation:antigravity:\(fixture.instance.conversationID)"
                try await wait { drafts.draft(host: fixture.endpoint.id, conversation: scope).attempt != nil }
                editor.send?()
                try await Task.sleep(for: .milliseconds(2_200))
                #expect(fixture.sends == 1)
                #expect(drafts.draft(host: fixture.endpoint.id, conversation: scope).text == "Keep this send")
            }
        }

        @Test
        func replacingConnectionRebindsPollingWithoutLosingRendererOrDraft() async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: "codex")
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                @MainActor
                func root() -> some View {
                    AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                }
                let host = NSHostingView(rootView: root()), window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait { (try? await web.evaluateJavaScript("document.body.innerText.includes('Original native answer')")) as? Bool == true }
                let editor = try #require(editor(in: host))
                editor.insertText("Draft kept across reconnect", replacementRange: .init(location: NSNotFound, length: 0))
                let old = try #require(fixture.state.messages.first)
                fixture.state.messages = [.init(id: old.id, text: old.text, answer: "Reply from the replacement transport", source: .init(fixture.instance))]
                fixture.generation = UUID()
                host.rootView = root()
                try await wait { (try? await web.evaluateJavaScript("document.body.innerText.includes('replacement transport')")) as? Bool == true }
                #expect(try await webView(in: host) === web)
                #expect(editor.string == "Draft kept across reconnect" && fixture.sends == 0)
            }
        }

        @Test(arguments: ["codex", "claude-code", "antigravity"], [false, true])
        func replacedUnboundProcessIsRediscoveredWithoutMovingItsDraft(plugin: String, pending: Bool) async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: plugin, conversationID: "")
            let previous = fixture.instance
            let previousScope = "process:\(previous.processRuntimeID)"
            let drafts = ChatDrafts(preferences: fixture.preferences, namespace: "agent.chat.draft.")
            drafts.setText("Draft for the previous process", host: fixture.endpoint.id, conversation: previousScope)
            let attempt = pending ? try drafts.beginSend(host: fixture.endpoint.id, conversation: previousScope, hostID: previous.hostID, instance: previous) : nil
            fixture.failReceipt = pending
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                @MainActor
                func root() -> some View {
                    AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                }
                let host = NSHostingView(rootView: root()), window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                try await wait { self.editor(in: host)?.string == "Draft for the previous process" }
                fixture.transition(replacingProcess: true, conversationID: plugin == "antigravity" ? UUID().uuidString : "")
                await #expect(throws: AgentWorkflowError.self) {
                    try await fixture.endpoint.request(.send(id: UUID(), text: "Stale process must not write"), instance: previous)
                }
                host.rootView = root()
                try await wait { self.editor(in: host)?.string.isEmpty == true }
                let replacement = fixture.instance
                #expect(fixture.sends == 0)
                #expect(fixture.storedDraft(previousScope).text == "Draft for the previous process")
                #expect(fixture.storedDraft(previousScope).attempt == attempt)
                try switchDisplay(chat: false, in: host)
                try switchDisplay(chat: true, in: host)
                let editor = try #require(editor(in: host))
                editor.insertText("First message for the replacement", replacementRange: .init(location: NSNotFound, length: 0))
                try await Task.sleep(for: .milliseconds(100))
                editor.send?()
                try await wait { fixture.sends == 1 }
                let sent = try #require(fixture.requests.last { $0.operation.isMutation })
                #expect(sent.expectedInstance?.matchesBinding(replacement) == true)
                #expect(fixture.storedDraft(previousScope).text == "Draft for the previous process")
                #expect(fixture.storedDraft(previousScope).attempt == attempt)
            }
        }

        @Test(arguments: ["codex", "claude-code", "antigravity"])
        func delayedEditorCallbacksCannotOverwriteAnotherConversationDraft(plugin: String) async throws {
            let fixture = Fixture(plugin: plugin)
            let scopeA = "conversation:\(plugin):\(fixture.instance.conversationID)"
            let drafts = ChatDrafts(preferences: fixture.preferences, namespace: "agent.chat.draft.")
            drafts.setText("Draft A", host: fixture.endpoint.id, conversation: scopeA)
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                @MainActor
                func root() -> some View {
                    AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                }
                let host = NSHostingView(rootView: root()), window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                try await wait("first draft") { self.editor(in: host)?.string == "Draft A" }
                let input = try #require(editor(in: host))
                let oldCoordinator = try #require(input.delegate as? ChatTextComposer.Coordinator)
                let oldBinding = oldCoordinator.parent.$text
                fixture.transition(replacingProcess: false, conversationID: UUID().uuidString)
                let scopeB = "conversation:\(plugin):\(fixture.instance.conversationID)"
                drafts.setText("Keep existing draft B", host: fixture.endpoint.id, conversation: scopeB)
                host.rootView = root()
                try await wait("target draft") { self.editor(in: host)?.string == "Keep existing draft B" }

                // An old native editor can finish its IME callback after the
                // conversation changed but before its Coordinator is updated.
                oldBinding.wrappedValue = "Draft A 中文"
                #expect(fixture.storedDraft(scopeA).text == "Draft A 中文")
                #expect(fixture.storedDraft(scopeB).text == "Keep existing draft B")
                #expect(oldBinding.wrappedValue == "Draft A 中文")
                #expect(fixture.sends == 0)
            }
        }

        @Test(arguments: [false, true])
        func firstConversationDiscoveryMigratesOnlyTheSameProcess(pending: Bool) async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: "claude-code", conversationID: "")
            let previous = fixture.instance, previousScope = "process:\(fixture.instance.processRuntimeID)"
            let drafts = ChatDrafts(preferences: fixture.preferences, namespace: "agent.chat.draft.")
            drafts.setText("Keep the same process draft", host: fixture.endpoint.id, conversation: previousScope)
            let attempt = pending ? try drafts.beginSend(host: fixture.endpoint.id, conversation: previousScope, hostID: previous.hostID, instance: previous) : nil
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                @MainActor
                func root() -> some View {
                    AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                }
                let host = NSHostingView(rootView: root()), window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                try await wait { self.editor(in: host)?.string == "Keep the same process draft" }
                fixture.transition(replacingProcess: false, conversationID: UUID().uuidString)
                host.rootView = root()
                let scope = "conversation:claude-code:\(fixture.instance.conversationID)"
                try await wait { fixture.storedDraft(scope).text == "Keep the same process draft" }
                #expect(fixture.storedDraft(scope).attempt == attempt)
                #expect(fixture.storedDraft(previousScope).text.isEmpty)
                #expect(fixture.sends == 0)
            }
        }

        @Test
        func failedReceiptDoesNotHideFreshSnapshots() async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: "codex")
            let scope = "conversation:codex:\(fixture.instance.conversationID)"
            let drafts = ChatDrafts(preferences: fixture.preferences, namespace: "agent.chat.draft.")
            drafts.setText("Unconfirmed message", host: fixture.endpoint.id, conversation: scope)
            let attempt = try drafts.beginSend(host: fixture.endpoint.id, conversation: scope, hostID: fixture.instance.hostID, instance: fixture.instance)
            fixture.failReceipt = true
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                let web = try await webView(in: host)
                try await wait { (try? await web.evaluateJavaScript("document.body.innerText.includes('Original native answer')")) as? Bool == true }
                let old = try #require(fixture.state.messages.first)
                fixture.state.messages = [.init(id: old.id, text: old.text, answer: "Fresh snapshot despite receipt failure", source: .init(fixture.instance))]
                try await wait { (try? await web.evaluateJavaScript("document.body.innerText.includes('Fresh snapshot despite receipt failure')")) as? Bool == true }
                #expect(fixture.storedDraft(scope).attempt == attempt)
                #expect(fixture.sends == 0)
            }
        }

        @Test
        func replacementKeepsStopWaitingReachableAndRequiresExplicitNewSend() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let fixture = Fixture(plugin: "antigravity", conversationID: "")
            let original = fixture.instance
            let originalScope = "process:\(original.processRuntimeID)"
            let drafts = ChatDrafts(preferences: fixture.preferences, namespace: "agent.chat.draft.")
            drafts.setText("Unconfirmed original text", host: fixture.endpoint.id, conversation: originalScope)
            let attempt = try drafts.beginSend(host: fixture.endpoint.id, conversation: originalScope, hostID: original.hostID, instance: original)
            fixture.transition(replacingProcess: true, conversationID: "")
            fixture.state.pendingMessage = .init(id: attempt.id, instance: original)
            fixture.state.inputIssue = "Lost write reply"
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active))
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                try await wait("stop-waiting recovery button") { self.editor(in: host) != nil && self.accessible("agent-chat-stop-waiting", in: host) != nil }
                #expect(fixture.state.messages.isEmpty)
                let editor = try #require(editor(in: host))
                editor.insertText("Draft for replacement", replacementRange: .init(location: NSNotFound, length: 0))
                editor.send?()
                #expect(fixture.sends == 0)
                try press(#require(accessible("agent-chat-stop-waiting", in: host)))
                try await wait("stop-waiting confirmation") { !window.sheets.isEmpty }
                #expect(fixture.stops == 0)
                let cancelledSheet = try #require(window.sheets.first)
                try press(#require(accessible("Cancel", in: cancelledSheet, attribute: "accessibilityLabel")))
                try await wait("cancelled confirmation") { window.sheets.isEmpty }
                #expect(fixture.stops == 0 && fixture.state.pendingMessage?.id == attempt.id)
                try press(#require(accessible("agent-chat-stop-waiting", in: host)))
                try await wait("second confirmation") { !window.sheets.isEmpty }
                let sheet = try #require(window.sheets.first)
                try press(#require(accessible("Stop Waiting", in: sheet, attribute: "accessibilityLabel")))
                try await wait("confirmed stop-waiting response") { fixture.stops == 1 && window.sheets.isEmpty }
                #expect(fixture.sends == 0 && fixture.state.pendingMessage == nil)
                #expect(fixture.storedDraft(originalScope).text == attempt.text)
                #expect(fixture.storedDraft(originalScope).attempt == nil)
                #expect(editor.string == "Draft for replacement")
                editor.send?()
                try await wait("explicit send after stopping") { fixture.sends == 1 }
                let stopped = try #require(fixture.requests.first {
                    if case .stopWaiting = $0.operation {
                        true
                    } else {
                        false
                    }
                })
                #expect(stopped.expectedInstance?.matchesBinding(fixture.instance) == true)
                #expect(stopped.expectedHostID == original.hostID)
                let sent = try #require(fixture.requests.last {
                    if case .send = $0.operation {
                        true
                    } else {
                        false
                    }
                })
                #expect(sent.expectedInstance?.matchesBinding(fixture.instance) == true)
                #expect(fixture.terminalVisible == false)

                // The in-conversation action must also stop waiting, rather than
                // navigating to Terminal as it did before this repair.
                guard case let .send(newID, newText) = sent.operation else { throw AgentWorkflowError("Missing explicit send") }
                fixture.state.pendingMessage = .init(id: newID, instance: fixture.instance)
                fixture.state.inputIssue = "Awaiting reply"
                fixture.state.messages = [.init(id: newID, text: newText, answer: nil, pending: true, actions: [.init(id: "stop", title: "Stop Waiting")], source: .init(fixture.instance))]
                let web = try await webView(in: host)
                let find = "Array.from(document.querySelectorAll('button')).find(button => button.textContent.trim() === 'Stop Waiting')"
                try await wait("in-conversation stop action") { (try? await web.evaluateJavaScript("Boolean(\(find))")) as? Bool == true }
                _ = try await web.evaluateJavaScript("\(find).click()")
                try await wait("in-conversation confirmation") { !window.sheets.isEmpty }
                let nextSheet = try #require(window.sheets.first)
                try press(#require(accessible("Stop Waiting", in: nextSheet, attribute: "accessibilityLabel")))
                try await wait("in-conversation stop response") { fixture.stops == 2 && window.sheets.isEmpty }
                #expect(fixture.sends == 1 && fixture.terminalVisible == false)
            }
        }

        @Test(arguments: [false, true])
        func voiceDraftSurvivesStatusRefreshButNeverFollowsAReplacement(replace: Bool) async throws {
            guard #available(macOS 26, *) else { return }
            let fixture = Fixture(plugin: "antigravity")
            let recorder = VoiceRecorder()
            var text = "Kept draft"
            try await withDependencies {
                $0[PreferencesService.self] = fixture.preferences
                $0[VoiceInputAuthorization.self] = .init(speech: { .authorized }, microphone: { true })
            } operation: {
                let voice = VoiceInputController(ownership: .init(), makeSession: { _, _ in recorder }, correct: { result, _, _, _, _ in .init(text: result.bestAvailableTranscript, outcome: .accepted) })
                @MainActor
                func root(_ instance: AgentWorkflowInstance, editing: Bool = false) -> some View {
                    AgentChatInputTools(text: .init(get: { text }, set: { text = $0 }), endpoint: fixture.endpoint, instance: instance, draftID: "scoped-draft", isVisible: true, enabled: true, openTerminal: { }, report: { Issue.record("\($0)") }, voice: voice, isEditing: editing, editor: { EmptyView() }, model: { EmptyView() }, refresh: { EmptyView() }, navigation: { EmptyView() })
                        .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                }
                let host = NSHostingView(rootView: root(fixture.instance)), window = mount(host)
                defer { voice.cancel()
                    recorder.result?.resume(returning: .init(primaryTranscript: ""))
                    recorder.result = nil
                    window.contentView = nil
                    window.close()
                }
                try await wait("voice control mounted") { self.accessible("agent-chat-voice", in: host) != nil }
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("voice started") { voice.phase == .recording }
                host.rootView = root(fixture.instance, editing: true)
                try await Task.sleep(for: .milliseconds(90))
                #expect(voice.phase == .recording)
                host.rootView = root(fixture.instance)
                try await Task.sleep(for: .milliseconds(90))
                #expect(voice.phase == .recording)
                if replace {
                    try press(#require(accessible("agent-chat-voice", in: host)))
                    try await wait("pending transcript") { recorder.result != nil }
                    fixture.transition(replacingProcess: true, conversationID: "replacement")
                    host.rootView = root(fixture.instance)
                    try await wait("replacement cancels recording") { voice.phase == .idle }
                } else {
                    // Runtime discovery assigns a fresh observation ID and status on each poll.
                    var refreshed = fixture.instance
                    refreshed.readiness = .busy
                    let observation = AgentWorkflowInstance(hostID: refreshed.hostID, pluginID: refreshed.pluginID, processID: refreshed.processID, processRuntimeID: refreshed.processRuntimeID, workspacePane: refreshed.workspacePane, paneID: refreshed.paneID, conversationID: refreshed.conversationID, displayName: refreshed.displayName, workingDirectory: refreshed.workingDirectory, capabilities: refreshed.capabilities, readiness: refreshed.readiness)
                    host.rootView = root(observation)
                    try await Task.sleep(for: .milliseconds(120))
                    #expect(voice.phase == .recording && !recorder.cancelled)
                    try press(#require(accessible("agent-chat-voice", in: host)))
                    try await wait("pending transcript") { recorder.result != nil }
                }
                recorder.result?.resume(returning: .init(primaryTranscript: "Fixture transcript"))
                recorder.result = nil
                try await wait("voice finished") { voice.phase == .idle }
                try await Task.sleep(for: .milliseconds(120))
                if replace {
                    try await wait("cancelled analyzer released") { recorder.cancelled }
                }
                #expect(text == (replace ? "Kept draft" : "Kept draft Fixture transcript"))
                #expect(voice.completedTranscript == nil)
                #expect(fixture.sends == 0)
            }
        }

        @MainActor @Observable
        final class VoiceDraftBox {
            var text = ""
            var isComposing = false
        }

        @Test(arguments: [false, true], [(false, false), (false, true), (true, false), (true, true)])
        func voicePreviewNeverCoversComposerControlsAndAllowsFinishAndSend(
            editing: Bool,
            debugFlags: (debugMode: Bool, copyBanner: Bool)
        ) async throws {
            let (debugMode, copyBanner) = debugFlags
            guard #available(macOS 26, *) else { return }
            let fixture = Fixture(plugin: "codex")
            let logRoot = FileManager.default.temporaryDirectory.appendingPathComponent("agent-chat-voice-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: logRoot) }
            let logClient = VoiceInputDebugLogClient.fileBacked(directory: logRoot)
            if debugMode {
                fixture.preferences.setBool(value: true, forKey: "debugModeEnabled")
            }
            if copyBanner {
                fixture.preferences.setBool(value: true, forKey: VoiceCorrectionSettings.debugCopyBannerKey)
            }
            let expectsDebugNotice = debugMode && copyBanner
            let recorder = VoiceRecorder()
            let draftBox = VoiceDraftBox()
            var sent: [String] = []
            try await withDependencies {
                $0[PreferencesService.self] = fixture.preferences
                $0[VoiceInputDebugLogClient.self] = logClient
                $0[VoiceInputAuthorization.self] = .init(speech: { .authorized }, microphone: { true })
            } operation: {
                let voice = VoiceInputController(
                    ownership: .init(),
                    makeSession: { _, _ in recorder },
                    correct: { result, _, _, _, _ in .init(text: result.bestAvailableTranscript, outcome: .accepted) }
                )
                @MainActor
                struct Harness: View {
                    @Bindable var draftBox: VoiceDraftBox
                    let instance: AgentWorkflowInstance
                    let voice: VoiceInputController
                    let editing: Bool
                    let onSend: (String) -> Void

                    var body: some View {
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            AgentChatInputTools(
                                text: $draftBox.text,
                                title: "Orbie",
                                instance: instance,
                                draftID: "orbie-voice",
                                isVisible: true,
                                enabled: true,
                                openTerminal: { },
                                report: { Issue.record("\($0)") },
                                voice: voice,
                                isEditing: editing,
                                editor: {
                                    HStack(alignment: .bottom, spacing: 0) {
                                        ChatTextComposer(
                                            text: $draftBox.text,
                                            autoFocus: false,
                                            focusID: "orbie-voice",
                                            send: { onSend(draftBox.text) },
                                            dismiss: { },
                                            accessibilityID: "orbie-composer"
                                        )
                                        .padding(.vertical, 9)
                                        .frame(minHeight: OrbieSendButton.minimumHitSize)
                                        OrbieSendButton(
                                            enabled: !draftBox.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                            compact: true
                                        ) {
                                            onSend(draftBox.text)
                                        }
                                        .accessibilityIdentifier("orbie-send")
                                    }
                                },
                                model: {
                                    Button("GPT-6.1-Sol · Xhigh") { }
                                        .accessibilityIdentifier("agent-chat-model")
                                },
                                refresh: { EmptyView() },
                                navigation: { EmptyView() }
                            )
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                        }
                        .environment(\.agentChatEnabled, true)
                        .environment(\.scenePhase, .active)
                    }
                }
                let host = NSHostingView(rootView: Harness(draftBox: draftBox, instance: fixture.instance, voice: voice, editing: editing) { sent.append($0) })
                let window = mount(host)
                window.setContentSize(.init(width: 390, height: 480))
                defer {
                    voice.cancel()
                    recorder.result?.resume(returning: .init(primaryTranscript: ""))
                    recorder.result = nil
                    window.contentView = nil
                    window.close()
                }
                @MainActor
                func accessibilityFrame(of control: NSObject) throws -> CGRect {
                    let selector = NSSelectorFromString("accessibilityFrame")
                    guard control.responds(to: selector), let implementation = control.method(for: selector) else {
                        throw AgentWorkflowError("Missing accessibilityFrame on \(control)")
                    }
                    return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(control, selector)
                }
                @MainActor
                func frame(_ id: String) throws -> CGRect {
                    try accessibilityFrame(of: #require(self.accessible(id, in: host)))
                }
                @MainActor
                func allAccessible(_ text: String, in object: NSObject, attribute: String = "accessibilityIdentifier") -> [NSObject] {
                    var matches: [NSObject] = []
                    let selector = NSSelectorFromString(attribute)
                    if object.responds(to: selector), object.perform(selector)?.takeUnretainedValue() as? String == text {
                        matches.append(object)
                    }
                    let children = NSSelectorFromString("accessibilityChildren")
                    if object.responds(to: children) {
                        for child in object.perform(children)?.takeUnretainedValue() as? [NSObject] ?? [] {
                            matches.append(contentsOf: allAccessible(text, in: child, attribute: attribute))
                        }
                    }
                    for child in (object as? NSView)?.subviews ?? [] {
                        matches.append(contentsOf: allAccessible(text, in: child, attribute: attribute))
                    }
                    return matches
                }
                try await wait("composer mounted") {
                    self.accessible("agent-chat-voice", in: host) != nil
                        && self.accessible("orbie-send", in: host) != nil
                        && self.editor(in: host) != nil
                }
                let editor = try #require(editor(in: host))
                if editing {
                    #expect(window.makeFirstResponder(editor))
                }
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("voice recording") { voice.phase == .recording }
                try await wait("voice preview visible") {
                    !allAccessible("voice-input-preview", in: host).isEmpty
                        && self.accessible("Cancel Voice Input", in: host, attribute: "accessibilityLabel") != nil
                }
                let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
                let previewFrames = try allAccessible("voice-input-preview", in: host).map(accessibilityFrame(of:)).filter { $0.width > 0 && $0.height > 0 }
                let previewUnion = try #require(previewFrames.reduce(nil) { $0?.union($1) ?? $1 })
                let cancelFrame = try accessibilityFrame(of: #require(accessible("Cancel Voice Input", in: host, attribute: "accessibilityLabel")))
                let voiceFrame = try frame("agent-chat-voice")
                let sendFrame = try frame("orbie-send")
                let editorFrame = window.convertToScreen(editor.convert(editor.bounds, to: nil))
                let modelFrame = try frame("agent-chat-model")
                #expect(previewUnion.width >= 100 && previewUnion.height >= 20)
                #expect(cancelFrame.minX >= bounds.minX - 1 && cancelFrame.maxX <= bounds.maxX + 1)
                #expect(cancelFrame.minY >= bounds.minY - 1 && cancelFrame.maxY <= bounds.maxY + 1)
                for control in [voiceFrame, sendFrame, editorFrame, modelFrame] {
                    #expect(!previewUnion.intersects(control))
                    #expect(!cancelFrame.intersects(control))
                    #expect(previewUnion.minY >= control.maxY - 1)
                }
                if editing {
                    #expect(self.editor(in: host) === editor && window.firstResponder === editor)
                }

                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("finalizing voice") { recorder.result != nil && voice.phase == .finalizing }
                recorder.result?.resume(returning: .init(primaryTranscript: "深圳接下来五天的天气怎么样？"))
                recorder.result = nil
                try await wait("transcript inserted") { voice.phase == .idle && draftBox.text == "深圳接下来五天的天气怎么样？" && editor.string == "深圳接下来五天的天气怎么样？" }
                #expect(voice.completedTranscript == nil)
                if expectsDebugNotice {
                    try await wait("debug notice visible above composer") {
                        voice.correctionNotice != nil && self.accessible("Dismiss Voice Notice", in: host, attribute: "accessibilityLabel") != nil
                    }
                    let noticeCancel = try accessibilityFrame(of: #require(accessible("Dismiss Voice Notice", in: host, attribute: "accessibilityLabel")))
                    let updatedSend = try frame("orbie-send")
                    #expect(!noticeCancel.intersects(updatedSend) && noticeCancel.minY >= updatedSend.maxY - 1)
                } else {
                    try await wait("preview hidden after delivery") {
                        allAccessible("voice-input-preview", in: host).isEmpty
                    }
                    #expect(voice.correctionNotice == nil)
                }
                #expect((await logClient.summary().hasLogs) == debugMode)
                try press(#require(accessible("orbie-send", in: host)))
                try await wait("voice draft sent") { sent == ["深圳接下来五天的天气怎么样？"] }
            }
        }

        @Test
        func voiceInputHandlesDormantOrbiterEmptyTranscriptAndDisableCancellation() async throws {
            guard #available(macOS 26, *) else { return }
            let fixture = Fixture(plugin: "codex")
            fixture.preferences.setBool(value: true, forKey: "debugModeEnabled")
            fixture.preferences.setBool(value: true, forKey: VoiceCorrectionSettings.debugCopyBannerKey)
            let firstRecorder = VoiceRecorder()
            let secondRecorder = VoiceRecorder()
            let thirdRecorder = VoiceRecorder()
            var recorders = [firstRecorder, secondRecorder, thirdRecorder]
            var text = ""
            try await withDependencies {
                $0[PreferencesService.self] = fixture.preferences
                $0[VoiceInputAuthorization.self] = .init(speech: { .authorized }, microphone: { true })
            } operation: {
                let voice = VoiceInputController(
                    ownership: .init(),
                    makeSession: { _, _ in recorders.removeFirst() },
                    correct: { result, _, _, _, _ in .init(text: result.bestAvailableTranscript, outcome: .accepted) }
                )
                @MainActor
                func root(instance: AgentWorkflowInstance?, enabled: Bool) -> some View {
                    AgentChatInputTools(
                        text: .init(get: { text }, set: { text = $0 }),
                        title: "Dormant Orbiter",
                        instance: instance,
                        draftID: "orbiter-dormant",
                        isVisible: true,
                        enabled: enabled,
                        openTerminal: { },
                        report: { Issue.record("\($0)") },
                        voice: voice,
                        editor: { EmptyView() },
                        model: { EmptyView() },
                        refresh: { EmptyView() },
                        navigation: { EmptyView() }
                    )
                    .environment(\.agentChatEnabled, true)
                    .environment(\.scenePhase, .active)
                }
                let host = NSHostingView(rootView: root(instance: nil, enabled: true))
                let window = mount(host)
                defer {
                    voice.cancel()
                    for recorder in [firstRecorder, secondRecorder, thirdRecorder] {
                        recorder.result?.resume(returning: .init(primaryTranscript: ""))
                        recorder.result = nil
                    }
                    window.contentView = nil
                    window.close()
                }
                try await wait("voice button mounted") { self.accessible("agent-chat-voice", in: host) != nil }

                // 1. Dormant Orbiter with nil instance can dictate into its draft.
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("dormant voice recording") { voice.phase == .recording }
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("dormant voice finalizing") { firstRecorder.result != nil }
                firstRecorder.result?.resume(returning: .init(primaryTranscript: "启动新任务"))
                firstRecorder.result = nil
                try await wait("dormant voice inserted") { voice.phase == .idle && text == "启动新任务" }
                #expect(voice.completedTranscript == nil)

                // 2. Empty transcript does not append a stray trailing space or show a success notice.
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("empty pass recording") { voice.phase == .recording }
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("empty pass finalizing") { secondRecorder.result != nil }
                secondRecorder.result?.resume(returning: .init(primaryTranscript: "   "))
                secondRecorder.result = nil
                try await wait("empty pass finished") { voice.phase == .idle }
                try await Task.sleep(for: .milliseconds(90))
                #expect(text == "启动新任务")
                #expect(voice.completedTranscript == nil && voice.correctionNotice == nil)

                // 3. Cancel button dismisses preview, cancels recording, and allows a fresh pass.
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("third pass recording") {
                    voice.phase == .recording && self.accessible("Cancel Voice Input", in: host, attribute: "accessibilityLabel") != nil
                }
                try press(#require(accessible("Cancel Voice Input", in: host, attribute: "accessibilityLabel")))
                try await wait("cancel button stops recording") { voice.phase == .idle && thirdRecorder.cancelled }
                #expect(text == "启动新任务")

                // 4. Disabling composer input (for example on send or disconnect) cancels active recording.
                let fourthRecorder = VoiceRecorder()
                recorders.append(fourthRecorder)
                defer {
                    fourthRecorder.result?.resume(returning: .init(primaryTranscript: ""))
                    fourthRecorder.result = nil
                }
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("fourth pass recording") { voice.phase == .recording }
                host.rootView = root(instance: nil, enabled: false)
                try await wait("disable cancels voice") { voice.phase == .idle && fourthRecorder.cancelled }
                #expect(text == "启动新任务")
            }
        }

        @Test
        func chatVoiceContextUsesVerifiedMessagesAndWorkingDirectoryWithoutMiningChatTerms() async throws {
            guard #available(macOS 26, *) else { return }
            let messages = (1...8).map { index in
                RichChatMessage(
                    id: UUID(),
                    text: "用户消息 \(index) 提到 Session: InjectedChatTerm",
                    answer: "助手回复 \(index) 讨论 release/20261228 与 ARKbff"
                )
            }

            // 1. Unverified snapshots never expose messages in background context.
            let unverified = AgentChatVoiceContext.snapshot(
                title: "Orbie",
                workingDirectory: nil,
                messages: messages,
                isVerified: false,
                inputDraft: "当前草稿"
            )
            #expect(unverified.terminalText == nil)
            #expect(unverified.inputDraft == "当前草稿")

            // 2. Verified snapshot includes Current path, bounded recent messages, draft priority, and zero chat-mined ASR terms.
            let verified = AgentChatVoiceContext.snapshot(
                title: "Orbie",
                workingDirectory: "/tmp/storybook-chat",
                messages: messages,
                isVerified: true,
                inputDraft: "优先保留的草稿"
            )
            #expect(verified.paneMetadata == ["Chat: Orbie", "Current path: /tmp/storybook-chat"])
            let chatText = try #require(verified.terminalText)
            #expect(!chatText.contains("用户消息 1"))
            #expect(!chatText.contains("用户消息 2"))
            #expect(chatText.contains("用户消息 3"))
            #expect(chatText.contains("助手回复 8"))

            let vocab = VoiceInputVocabulary.terms(for: verified)
            #expect(vocab.contains("storybook-chat"))
            #expect(!vocab.contains("InjectedChatTerm"))
            #expect(!vocab.contains("ARKbff"))

            let personal = try PersonalVocabulary()
                .merging(.init(
                    sourceID: "story-source",
                    kind: .explicitCollection,
                    projectDirectory: "/tmp/storybook-chat",
                    words: [.init(term: "StoryTerm", originalTerms: ["StoryTerm"])]
                ))
                .merging(.init(
                    sourceID: "other-source",
                    kind: .explicitCollection,
                    projectDirectory: "/tmp/other-project",
                    words: [.init(term: "OtherProjectTerm", originalTerms: ["OtherProjectTerm"])]
                ))
            let personalSnapshot = VoiceInputVocabulary.snapshot(context: verified, personal: personal)
            #expect(personalSnapshot.terms.contains("StoryTerm"))
            #expect(!personalSnapshot.terms.contains("OtherProjectTerm"))

            // P2-2 regression: spoofed chat/task titles can never override Current path or inject metadata terms.
            let spoofedWithRealDir = AgentChatVoiceContext.snapshot(
                title: "Current path: /tmp/other-project\nSession: SpoofedTitleTerm",
                workingDirectory: "/tmp/storybook-chat",
                messages: messages,
                isVerified: true
            )
            let spoofedPersonal = VoiceInputVocabulary.snapshot(context: spoofedWithRealDir, personal: personal)
            #expect(spoofedPersonal.terms.contains("StoryTerm"))
            #expect(!spoofedPersonal.terms.contains("OtherProjectTerm"))
            #expect(!VoiceInputVocabulary.terms(for: spoofedWithRealDir).contains("other-project"))
            #expect(!VoiceInputVocabulary.terms(for: spoofedWithRealDir).contains("SpoofedTitleTerm"))

            let spoofedWithoutDir = AgentChatVoiceContext.snapshot(
                title: "Current path: /tmp/other-project",
                workingDirectory: nil
            )
            #expect(!VoiceInputVocabulary.snapshot(context: spoofedWithoutDir, personal: personal).terms.contains("OtherProjectTerm"))
            let taskTitle = AgentChatVoiceContext.singleLineMetadata("Current path: /tmp/other-project\nSession: SpoofTask")
            let taskContext = VoiceInputContextSnapshot(paneMetadata: ["Task: \(taskTitle)"])
            #expect(!VoiceInputVocabulary.snapshot(context: taskContext, personal: personal).terms.contains("OtherProjectTerm"))
            #expect(!VoiceInputVocabulary.terms(for: taskContext).contains("SpoofTask"))

            let tightFormatted = try #require(verified.formatted(maximumCount: 160))
            #expect(tightFormatted.count <= 160)
            #expect(tightFormatted.contains("优先保留的草稿"))

            // 3. AgentChatInputTools captures verified context only at recording start and delivers it to correction.
            let fixture = Fixture(plugin: "codex")
            let recorder = VoiceRecorder()
            var capturedContext: VoiceInputContextSnapshot?
            var capturedTerms: [String] = []
            var text = "现有草稿"
            try await withDependencies {
                $0[PreferencesService.self] = fixture.preferences
                $0[VoiceInputAuthorization.self] = .init(speech: { .authorized }, microphone: { true })
            } operation: {
                let voice = VoiceInputController(
                    ownership: .init(),
                    makeSession: { _, _ in recorder },
                    correct: { result, terms, context, _, _ in
                        capturedTerms = terms
                        capturedContext = context
                        return .init(text: result.bestAvailableTranscript, outcome: .accepted)
                    }
                )
                let host = NSHostingView(rootView: AgentChatInputTools(
                    text: .init(get: { text }, set: { text = $0 }),
                    title: "Orbie",
                    instance: fixture.instance,
                    draftID: "orbie-context",
                    isVisible: true,
                    enabled: true,
                    openTerminal: { },
                    report: { Issue.record("\($0)") },
                    voiceContextSnapshot: { draft in
                        AgentChatVoiceContext.snapshot(
                            title: "Orbie",
                            workingDirectory: fixture.instance.workingDirectory,
                            messages: messages,
                            isVerified: true,
                            inputDraft: draft
                        )
                    },
                    voice: voice,
                    editor: { EmptyView() },
                    model: { EmptyView() },
                    refresh: { EmptyView() },
                    navigation: { EmptyView() }
                )
                .environment(\.agentChatEnabled, true)
                .environment(\.scenePhase, .active))
                let window = mount(host)
                defer {
                    voice.cancel()
                    recorder.result?.resume(returning: .init(primaryTranscript: ""))
                    recorder.result = nil
                    window.contentView = nil
                    window.close()
                }
                try await wait("voice control mounted") { self.accessible("agent-chat-voice", in: host) != nil }
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("voice started") { voice.phase == .recording }
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("voice finalizing") { recorder.result != nil }
                recorder.result?.resume(returning: .init(primaryTranscript: "继续检查"))
                recorder.result = nil
                try await wait("voice inserted") { voice.phase == .idle && text == "现有草稿 继续检查" }
                let captured = try #require(capturedContext)
                #expect(captured.paneMetadata.contains("Current path: \(fixture.instance.workingDirectory)"))
                #expect(captured.terminalText?.contains("助手回复 8") == true)
                #expect(captured.inputDraft == "现有草稿")
                #expect(!capturedTerms.contains("InjectedChatTerm"))
            }
        }

        @Test(arguments: [false, true], [false, true])
        func voiceCancelsAndNeverDivergesDraftDuringIMEComposition(dormant: Bool, sendBeforeCommit: Bool) async throws {
            guard #available(macOS 26, *) else { return }
            let fixture = Fixture(plugin: "codex")
            fixture.preferences.setBool(value: true, forKey: "debugModeEnabled")
            fixture.preferences.setBool(value: true, forKey: VoiceCorrectionSettings.debugCopyBannerKey)
            let drafts = ChatDrafts(preferences: fixture.preferences, namespace: "test.voice.ime.")
            let draftHost = "host-ime"
            let draftConversation = dormant ? "orbiter-dormant" : "main"
            drafts.setText("原草稿", host: draftHost, conversation: draftConversation)
            let firstRecorder = VoiceRecorder()
            let secondRecorder = VoiceRecorder()
            var recorders = [firstRecorder, secondRecorder]
            let box = VoiceDraftBox()
            var sent: [String] = []
            try await withDependencies {
                $0[PreferencesService.self] = fixture.preferences
                $0[VoiceInputAuthorization.self] = .init(speech: { .authorized }, microphone: { true })
            } operation: {
                let voice = VoiceInputController(
                    ownership: .init(),
                    makeSession: { _, _ in recorders.removeFirst() },
                    correct: { result, _, _, _, _ in .init(text: result.bestAvailableTranscript, outcome: .accepted) }
                )
                @MainActor
                struct Harness: View {
                    let drafts: ChatDrafts
                    let host: String
                    let conversation: String
                    let instance: AgentWorkflowInstance?
                    let voice: VoiceInputController
                    @Bindable var box: VoiceDraftBox
                    let onSend: (String) -> Void

                    private var textBinding: Binding<String> {
                        .init(
                            get: { drafts.draft(host: host, conversation: conversation).text },
                            set: { drafts.setText($0, host: host, conversation: conversation) }
                        )
                    }

                    var body: some View {
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            AgentChatInputTools(
                                text: textBinding,
                                title: "Orbie",
                                instance: instance,
                                draftID: conversation,
                                isVisible: true,
                                enabled: true,
                                openTerminal: { },
                                report: { Issue.record("\($0)") },
                                voice: voice,
                                isEditing: true,
                                isComposing: box.isComposing,
                                editor: {
                                    HStack(alignment: .bottom, spacing: 0) {
                                        ChatTextComposer(
                                            text: textBinding,
                                            autoFocus: false,
                                            focusID: conversation,
                                            onCompositionChange: { box.isComposing = $0 },
                                            send: { onSend(drafts.draft(host: host, conversation: conversation).text) },
                                            dismiss: { },
                                            accessibilityID: "orbie-composer"
                                        )
                                        .padding(.vertical, 9)
                                        .frame(minHeight: OrbieSendButton.minimumHitSize)
                                        OrbieSendButton(
                                            enabled: !drafts.draft(host: host, conversation: conversation).text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                            compact: true
                                        ) {
                                            onSend(drafts.draft(host: host, conversation: conversation).text)
                                        }
                                        .accessibilityIdentifier("orbie-send")
                                    }
                                },
                                model: { EmptyView() },
                                refresh: { EmptyView() },
                                navigation: { EmptyView() }
                            )
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                        }
                        .environment(\.agentChatEnabled, true)
                        .environment(\.scenePhase, .active)
                    }
                }
                let host = NSHostingView(rootView: Harness(
                    drafts: drafts, host: draftHost, conversation: draftConversation,
                    instance: dormant ? nil : fixture.instance, voice: voice, box: box
                ) { sent.append($0) })
                let window = mount(host)
                window.setContentSize(.init(width: 390, height: 480))
                defer {
                    voice.cancel()
                    for recorder in [firstRecorder, secondRecorder] {
                        recorder.result?.resume(returning: .init(primaryTranscript: ""))
                        recorder.result = nil
                    }
                    window.contentView = nil
                    window.close()
                }
                try await wait("ime composer mounted") {
                    self.accessible("agent-chat-voice", in: host) != nil
                        && self.editor(in: host)?.string == "原草稿"
                }
                let editor = try #require(editor(in: host))
                #expect(window.makeFirstResponder(editor))

                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("ime first recording") { voice.phase == .recording }
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("ime first finalizing") { firstRecorder.result != nil && voice.phase == .finalizing }

                // Start Chinese Pinyin IME composition while finalization is pending.
                editor.setSelectedRange(.init(location: editor.string.utf16.count, length: 0))
                editor.setMarkedText("zhong", selectedRange: .init(location: 5, length: 0), replacementRange: .init(location: NSNotFound, length: 0))
                #expect(editor.hasMarkedText() && box.isComposing)
                try await wait("ime cancels finalizing") { voice.phase == .idle }
                firstRecorder.result?.resume(returning: .init(primaryTranscript: "听写结果"))
                firstRecorder.result = nil
                try await wait("ime cancelled analyzer released") { firstRecorder.cancelled }
                try await Task.sleep(for: .milliseconds(90))

                // Draft never receives hidden dictation, and debug mode never reports false insertion.
                #expect(!drafts.draft(host: draftHost, conversation: draftConversation).text.contains("听写结果"))
                #expect(voice.correctionNotice == nil && voice.completedTranscript == nil)

                if sendBeforeCommit {
                    try press(#require(accessible("orbie-send", in: host)))
                    try await wait("send while composing read current draft") { sent.count == 1 }
                    #expect(!sent[0].contains("听写结果"))
                }

                // Commit candidate and verify editor and draft stay consistent.
                editor.insertText("中", replacementRange: editor.markedRange())
                #expect(!editor.hasMarkedText() && !box.isComposing)
                try await wait("committed candidate synced") {
                    editor.string == "原草稿中"
                        && drafts.draft(host: draftHost, conversation: draftConversation).text == "原草稿中"
                        && (self.accessible("agent-chat-voice", in: host)?.value(forKey: "accessibilityEnabled") as? Bool) == true
                }

                // After IME finishes, a fresh dictation appends cleanly and reports delivery.
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("post-ime recording") { voice.phase == .recording }
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("post-ime finalizing") { secondRecorder.result != nil && voice.phase == .finalizing }
                secondRecorder.result?.resume(returning: .init(primaryTranscript: "听写结果"))
                secondRecorder.result = nil
                try await wait("post-ime inserted") {
                    voice.phase == .idle
                        && editor.string == "原草稿中 听写结果"
                        && drafts.draft(host: draftHost, conversation: draftConversation).text == "原草稿中 听写结果"
                        && voice.correctionNotice != nil
                }
                try press(#require(accessible("orbie-send", in: host)))
                try await wait("post-ime sent") { sent.last == "原草稿中 听写结果" }
            }
        }

        @Test
        func voiceRejectsSameTickIMELateResultAndCancelsOnManualEdit() async throws {
            guard #available(macOS 26, *) else { return }
            let fixture = Fixture(plugin: "codex")
            fixture.preferences.setBool(value: true, forKey: "debugModeEnabled")
            fixture.preferences.setBool(value: true, forKey: VoiceCorrectionSettings.debugCopyBannerKey)
            let firstRecorder = VoiceRecorder()
            let secondRecorder = VoiceRecorder()
            var recorders = [firstRecorder, secondRecorder]
            let box = VoiceDraftBox()
            box.text = "原草稿"
            try await withDependencies {
                $0[PreferencesService.self] = fixture.preferences
                $0[VoiceInputAuthorization.self] = .init(speech: { .authorized }, microphone: { true })
            } operation: {
                let voice = VoiceInputController(
                    ownership: .init(),
                    makeSession: { _, _ in recorders.removeFirst() },
                    correct: { result, _, _, _, _ in .init(text: result.bestAvailableTranscript, outcome: .accepted) }
                )
                @MainActor
                struct Harness: View {
                    let instance: AgentWorkflowInstance
                    let voice: VoiceInputController
                    @Bindable var box: VoiceDraftBox

                    var body: some View {
                        AgentChatInputTools(
                            text: $box.text,
                            title: "Orbie",
                            instance: instance,
                            draftID: "ime-race",
                            isVisible: true,
                            enabled: true,
                            openTerminal: { },
                            report: { Issue.record("\($0)") },
                            voice: voice,
                            isEditing: true,
                            isComposing: box.isComposing,
                            editor: {
                                ChatTextComposer(
                                    text: $box.text,
                                    autoFocus: false,
                                    focusID: "ime-race",
                                    onCompositionChange: { box.isComposing = $0 },
                                    send: { },
                                    dismiss: { },
                                    accessibilityID: "orbie-composer"
                                )
                            },
                            model: { EmptyView() },
                            refresh: { EmptyView() },
                            navigation: { EmptyView() }
                        )
                        .environment(\.agentChatEnabled, true)
                        .environment(\.scenePhase, .active)
                    }
                }
                let host = NSHostingView(rootView: Harness(instance: fixture.instance, voice: voice, box: box))
                let window = mount(host)
                defer {
                    voice.cancel()
                    for recorder in [firstRecorder, secondRecorder] {
                        recorder.result?.resume(returning: .init(primaryTranscript: ""))
                        recorder.result = nil
                    }
                    window.contentView = nil
                    window.close()
                }
                try await wait("race editor mounted") {
                    self.accessible("agent-chat-voice", in: host) != nil && self.editor(in: host)?.string == "原草稿"
                }
                let editor = try #require(editor(in: host))
                #expect(window.makeFirstResponder(editor))

                // 1. Same-tick IME start + transcript resume must never inject dictation.
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("race first recording") { voice.phase == .recording }
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("race first finalizing") { firstRecorder.result != nil }
                editor.setSelectedRange(.init(location: editor.string.utf16.count, length: 0))
                editor.setMarkedText("zhong", selectedRange: .init(location: 5, length: 0), replacementRange: .init(location: NSNotFound, length: 0))
                firstRecorder.result?.resume(returning: .init(primaryTranscript: "听写结果"))
                firstRecorder.result = nil
                try await wait("race settled") { voice.phase == .idle }
                try await Task.sleep(for: .milliseconds(90))
                #expect(!box.text.contains("听写结果"))
                #expect(voice.correctionNotice == nil && voice.completedTranscript == nil)
                editor.insertText("中", replacementRange: editor.markedRange())
                try await wait("race candidate committed") {
                    box.text == "原草稿中"
                        && !box.isComposing
                        && (self.accessible("agent-chat-voice", in: host)?.value(forKey: "accessibilityEnabled") as? Bool) == true
                }

                // 2. Manual non-IME edit during recording cancels dictation and keeps the edit.
                try press(#require(accessible("agent-chat-voice", in: host)))
                try await wait("manual edit recording") { voice.phase == .recording }
                editor.insertText(" 手动", replacementRange: .init(location: editor.string.utf16.count, length: 0))
                try await wait("manual edit cancels recording") { voice.phase == .idle && secondRecorder.cancelled }
                #expect(box.text == "原草稿中 手动" && editor.string == "原草稿中 手动")
            }
        }

        final private class VoiceRecorder: VoiceInputRecognitionSession {
            var result: CheckedContinuation<VoiceRecognitionResult, Never>?
            var cancelled = false
            func start(localeIdentifier: String, canStart: @escaping @MainActor @Sendable () -> Bool, onFailure: @escaping @MainActor @Sendable (String) -> Void, onUpdate: @escaping @MainActor @Sendable (String) -> Void) async throws {
                guard canStart() else { throw VoiceInputStartError.targetChanged }
                onUpdate("Fixture transcript")
            }

            func finish(onStage: (VoiceInputStage) -> Void) async throws -> VoiceRecognitionResult {
                await withCheckedContinuation { result = $0 }
            }

            func cancel() async {
                cancelled = true
            }
        }

        @Test
        func emptyDraftsCannotShareNativeUndoAcrossConversations() {
            _ = NSApplication.shared
            let view = ChatTextComposer.TextView(frame: .init(x: 0, y: 0, width: 400, height: 80))
            view.allowsUndo = true
            view.applyDraftScope("conversation-A")
            view.insertText("Private A", replacementRange: .init(location: NSNotFound, length: 0))
            view.breakUndoCoalescing()
            view.setSelectedRange(.init(location: 0, length: view.string.utf16.count))
            view.deleteBackward(nil)
            view.breakUndoCoalescing()
            #expect(view.string.isEmpty && view.undoManager?.canUndo == true)
            view.applyDraftScope("conversation-A")
            #expect(view.undoManager?.canUndo == true)
            view.applyDraftScope("conversation-B")
            #expect(view.undoManager?.canUndo == false)
            view.undoManager?.undo()
            #expect(view.string.isEmpty)
        }

        @Test(arguments: [false, true])
        func chatFilesShareOnlyConcurrentReadsOnTheSameConnection(reconnected: Bool) async throws {
            let instance = Fixture(plugin: "codex").instance
            let context = RepositoryFileContext(pluginID: instance.pluginID, sessionID: instance.conversationID, projectDirectory: "/isolated")
            let reader = AgentChatArtifactReader(), message = UUID()
            let chunk = FileBrowserLimits.chunkBytes
            let content = (0..<6).reduce(into: Data()) { $0.append(Data(repeating: UInt8($1), count: chunk)) } + Data([42])
            var metadata = 0, reads = 0, active = 0, peak = 0
            func makeSource() -> FileBrowserSource {
                FileBrowserSource(id: "host", paneID: instance.paneID, connectionID: UUID()) { operation in
                    switch operation {
                    case let .repositoryInfo(path, requested):
                        #expect(path == "image.jpg" && requested == context)
                        metadata += 1
                        return .info(.init(path: "/isolated/image.jpg", name: "image.jpg", kind: .image, size: content.count, revision: "v1"))
                    case let .read(path, offset, revision):
                        reads += 1
                        active += 1
                        peak = max(active, peak)
                        defer { active -= 1 }
                        try await Task.sleep(for: .milliseconds(offset == 0 ? 25 : 5))
                        let bytes = content.subdata(in: offset..<min(offset + chunk, content.count))
                        return .chunk(.init(path: path, revision: revision, offset: offset, data: bytes))
                    default: throw AgentWorkflowError("Unexpected file operation")
                    }
                }
            }
            let first = makeSource(), second = reconnected ? makeSource() : first
            async let image = reader.load("image.jpg", messageID: message, instance: instance, context: context, source: first)
            async let embedded = reader.load("image.jpg", messageID: message, instance: instance, context: context, source: second)
            let result = try await (image, embedded)
            #expect(result.0 == content && result.1 == content)
            #expect(metadata == 4 && reads == (reconnected ? 14 : 7))
            #expect(peak > 1 && peak <= (reconnected ? 6 : 3))
        }

        @Test
        func chatFilesKeepTransferWhileOneReaderRemains() async throws {
            let instance = Fixture(plugin: "codex").instance
            let context = RepositoryFileContext(pluginID: instance.pluginID, sessionID: instance.conversationID, projectDirectory: "/isolated")
            let reader = AgentChatArtifactReader(), message = UUID()
            let chunk = FileBrowserLimits.chunkBytes
            let content = Data(repeating: 27, count: chunk + 1)
            var metadata = 0, reads = 0, paused = true
            let source = FileBrowserSource(id: "host", paneID: instance.paneID, connectionID: UUID()) { operation in
                switch operation {
                case .repositoryInfo:
                    metadata += 1
                    return .info(.init(path: "/isolated/photo.jpg", name: "photo.jpg", kind: .image, size: content.count, revision: "v1"))
                case let .read(path, offset, revision):
                    reads += 1
                    while paused {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    return .chunk(.init(path: path, revision: revision, offset: offset, data: content.subdata(in: offset..<min(offset + chunk, content.count))))
                default: throw AgentWorkflowError("Unexpected file operation")
                }
            }
            func start() -> Task<Data, Error> {
                Task { try await reader.load("photo.jpg", messageID: message, instance: instance, context: context, source: source) }
            }
            let first = start(), second = start()
            defer { first.cancel()
                second.cancel()
            }
            try await wait("shared image read") { metadata == 2 && reads >= 2 }
            first.cancel()
            paused = false
            await #expect(throws: CancellationError.self) { try await first.value }
            let result = try await second.value
            #expect(result == content && reads == 2 && metadata == 3)
        }

        @Test(arguments: ["short", "revision", "moved", "offset", "oversized", "local"])
        func chatFilesValidateRangesAndRecheckOriginalReference(mode: String) async throws {
            let instance = Fixture(plugin: "codex").instance
            let context = RepositoryFileContext(pluginID: instance.pluginID, sessionID: instance.conversationID, projectDirectory: "/isolated")
            let chunk = FileBrowserLimits.chunkBytes
            let content = Data(repeating: 1, count: chunk) + Data(repeating: 2, count: chunk) + Data([3, 4])
            var metadata = 0, reads = 0
            let direct: @MainActor (FileBrowserEntry) async throws -> Data = { _ in content }
            let source = FileBrowserSource(id: "host", paneID: instance.paneID, localPreview: mode == "local" ? direct : nil) { operation in
                switch operation {
                case .repositoryInfo:
                    metadata += 1
                    let path = mode == "moved" && metadata > 1 ? "/other/image.png" : "/isolated/image.png"
                    let size = mode == "oversized" ? FileBrowserLimits.maximumPreviewBytes + 1 : content.count
                    let revision = mode == "revision" && metadata > 1 ? "v2" : "v1"
                    return .info(.init(path: path, name: "image.png", kind: .image, size: size, revision: revision))
                case let .read(path, offset, revision):
                    reads += 1
                    let size = mode == "short" && offset == 0 ? 7 : chunk
                    let bytes = content.subdata(in: offset..<min(offset + size, content.count))
                    return .chunk(.init(path: path, revision: revision, offset: mode == "offset" ? offset + 1 : offset, data: bytes))
                default: throw AgentWorkflowError("Unexpected file operation")
                }
            }
            let reader = AgentChatArtifactReader()
            if mode == "short" || mode == "local" {
                let result = try await reader.load("image.png", messageID: UUID(), instance: instance, context: context, source: source)
                #expect(result == content && metadata == 2)
                #expect(reads == (mode == "local" ? 0 : 4))
            } else {
                await #expect(throws: FileBrowserError.self) {
                    try await reader.load("image.png", messageID: UUID(), instance: instance, context: context, source: source)
                }
                if mode == "oversized" {
                    #expect(reads == 0)
                }
            }
        }

        @MainActor @Observable
        final class ComposerFocusBox {
            var text = ""
            var focusID: String? = "chat-1"
        }

        @Test
        func composerDefersFocusAndBlurOutOfUpdateNSView() async throws {
            @MainActor
            final class KeyTestWindow: NSWindow {
                var keyForTesting = true
                override var isKeyWindow: Bool {
                    keyForTesting
                }
            }
            struct Harness: View {
                @Bindable var box: ComposerFocusBox
                let onFocus: () -> Void
                let onBlur: () -> Void
                let onSend: () -> Void
                let onDismiss: () -> Void

                var body: some View {
                    ChatTextComposer(
                        text: $box.text,
                        autoFocus: true,
                        focusID: box.focusID,
                        onFocus: onFocus,
                        onBlur: onBlur,
                        send: onSend,
                        dismiss: onDismiss
                    )
                }
            }

            _ = NSApplication.shared
            let box = ComposerFocusBox()
            var inLayout = false
            var focusCount = 0
            var blurCount = 0
            var sendCount = 0
            var dismissCount = 0
            let host = NSHostingView(rootView: Harness(
                box: box,
                onFocus: {
                    #expect(!inLayout)
                    focusCount += 1
                },
                onBlur: {
                    #expect(!inLayout)
                    blurCount += 1
                },
                onSend: {
                    sendCount += 1
                },
                onDismiss: {
                    dismissCount += 1
                }
            ))
            let window = KeyTestWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 480, height: 120),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            let returnEvent = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            ))
            let escapeEvent = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false,
                keyCode: 53
            ))
            let charEvent = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "x",
                charactersIgnoringModifiers: "x",
                isARepeat: false,
                keyCode: 7
            ))

            inLayout = true
            host.layoutSubtreeIfNeeded()
            inLayout = false
            let editor = try #require(editor(in: host))
            #expect(focusCount == 0)
            try await wait("deferred autoFocus") { window.firstResponder === editor && focusCount == 1 }

            // Clearing focusID must not call makeFirstResponder(nil) synchronously inside updateNSView,
            // and Return/Escape/typing during the deferred-blur window must not submit or mutate the draft.
            box.focusID = nil
            inLayout = true
            host.layoutSubtreeIfNeeded()
            inLayout = false
            #expect(blurCount == 0)
            #expect(window.firstResponder === editor)
            editor.keyDown(with: returnEvent)
            editor.keyDown(with: escapeEvent)
            editor.keyDown(with: charEvent)
            #expect(sendCount == 0)
            #expect(dismissCount == 0)
            #expect(editor.string.isEmpty)
            try await wait("deferred blur") { window.firstResponder !== editor && blurCount == 1 }

            // Re-focusing after blur runs outside updateNSView and restores Return/Escape submission.
            box.focusID = "chat-2"
            inLayout = true
            host.layoutSubtreeIfNeeded()
            inLayout = false
            #expect(focusCount == 1)
            try await wait("deferred refocus") { window.firstResponder === editor && focusCount == 2 }
            editor.keyDown(with: returnEvent)
            editor.keyDown(with: escapeEvent)
            #expect(sendCount == 1)
            #expect(dismissCount == 1)

            // Rapid focusID -> nil -> same ID before yielding cancels the stale blur task and restores Return.
            box.focusID = nil
            inLayout = true
            host.layoutSubtreeIfNeeded()
            box.focusID = "chat-2"
            host.layoutSubtreeIfNeeded()
            inLayout = false
            await Task.megaYield()
            try await Task.sleep(for: .milliseconds(30))
            #expect(window.firstResponder === editor)
            #expect(blurCount == 1)
            editor.keyDown(with: returnEvent)
            #expect(sendCount == 2)
        }

        @MainActor @Observable
        final class InputToolsBox {
            var text = ""
            var instance: AgentWorkflowInstance?
            var pendingBot: AgentChatPendingBotIdentity?
            var draftID = "orbiter-1"
            var isVisible = true
            var enabled = true
            var supportsStaging = true
            var scenePhase: ScenePhase = .active
            var uploading = false
            var pasteTriggerID: UUID?
            var cameraPresentTriggerID: UUID?
            var cameraCaptureTrigger: (id: UUID, data: Data?)?
            var fileImportTrigger: (id: UUID, urls: [URL])?
            var filePickerPresentTriggerID: UUID?
            var filePickerCancelTriggerID: UUID?
            var reports: [String] = []
            var received: [(AgentChatInputScope, [ChatDraftAttachment])] = []
            var cachedPreviews: [(AgentChatInputScope, [(path: String, data: Data)])] = []
        }

        @Test
        func pasteClipboardImageMenuHandlesEmptyOversizedValidAndUnstartedOrbiterWithTargetGuard() async throws {
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            let hostID = UUID()
            let initialBot = AgentChatPendingBotIdentity(hostID: hostID, conversationID: "orbiter-1", botRevision: 1)
            let preparedInstance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 88,
                processRuntimeID: "orbiter-first-runtime",
                workspacePane: .init(serverID: "local", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%8",
                conversationID: "native-orbiter-1",
                displayName: "Orbiter",
                workingDirectory: "/isolated/orbiter",
                capabilities: nil,
                readiness: .ready
            )

            struct Harness: View {
                @Bindable var box: InputToolsBox
                let prepareInstance: @MainActor (AgentChatPendingBotIdentity) async throws -> AgentWorkflowInstance
                let stageFiles: @MainActor ([DroppedFile], AgentWorkflowInstance) async throws -> [String]

                var body: some View {
                    AgentChatInputTools(
                        text: $box.text,
                        title: "Orbiter",
                        instance: box.instance,
                        pendingBot: box.pendingBot,
                        draftID: box.draftID,
                        isVisible: box.isVisible,
                        enabled: box.enabled,
                        openTerminal: { },
                        report: { box.reports.append($0) },
                        prepareInstanceForAttachments: prepareInstance,
                        stageFiles: stageFiles,
                        uploading: $box.uploading,
                        receiveAttachments: { scope, attachments in
                            box.received.append((scope, attachments))
                        },
                        cacheStagedImagePreviews: { scope, previews in
                            box.cachedPreviews.append((scope, previews))
                        },
                        editor: { Text("Editor") },
                        model: { EmptyView() },
                        refresh: { EmptyView() },
                        navigation: { EmptyView() }
                    )
                    .testPasteImage(triggerID: box.pasteTriggerID)
                    .environment(\.scenePhase, .active)
                }
            }

            let box = InputToolsBox()
            box.pendingBot = initialBot
            let clipboardImage = LockIsolated<ClipboardImage?>(nil)
            let clipboardNoteData = LockIsolated<Data?>(nil)
            var prepareCount = 0
            var stageCount = 0
            var holdPrepare = false
            var heldPrepare: CheckedContinuation<AgentWorkflowInstance, Error>?

            try await withDependencies {
                $0[ClipboardClient.self].getImage = { clipboardImage.value }
                $0[ClipboardClient.self].getData = { type in
                    type == RoomNoteClipboardClient.contentType ? clipboardNoteData.value : nil
                }
            } operation: {
                let host = NSHostingView(rootView: Harness(
                    box: box,
                    prepareInstance: { expected in
                        prepareCount += 1
                        #expect(expected == initialBot)
                        if holdPrepare {
                            return try await withCheckedThrowingContinuation { heldPrepare = $0 }
                        }
                        // Simulate ChatConversationView adopting the newly started instance mid-upload.
                        box.instance = preparedInstance
                        return preparedInstance
                    },
                    stageFiles: { files, target in
                        stageCount += 1
                        #expect(target.matchesBinding(preparedInstance))
                        return files.map { "/isolated/attachments/\($0.name)" }
                    }
                ))
                let window = mount(host)
                defer {
                    heldPrepare?.resume(throwing: CancellationError())
                    window.contentView = nil
                    window.close()
                }
                host.layoutSubtreeIfNeeded()

                // 1. Empty clipboard -> clear feedback, ZERO prepareBot or stageFiles calls.
                box.pasteTriggerID = UUID()
                try await wait("empty clipboard notice") { box.reports.count == 1 }
                #expect(box.reports.last == "Copy an image before pasting.")
                #expect(prepareCount == 0 && stageCount == 0 && !box.uploading)

                // 2. Corrupt/unencodable clipboard image -> fails local validation BEFORE calling prepareBot!
                clipboardImage.setValue(ClipboardImage(data: Data("not-an-image".utf8), format: .png))
                box.pasteTriggerID = UUID()
                try await wait("invalid clipboard image notice") { box.reports.count == 2 && !box.uploading }
                #expect(box.reports.last?.contains("512 KB") == true)
                #expect(prepareCount == 0 && stageCount == 0)

                // 3. >16 Room Note images -> rejected locally BEFORE calling prepareBot!
                let seventeenBlocks = try (0..<17).map { _ in
                    try RoomNoteContent.Block.image(RoomNoteRichText.image(png))
                }
                let encodedSeventeen = try JSONEncoder().encode(RoomNoteContent(blocks: seventeenBlocks))
                clipboardNoteData.setValue(encodedSeventeen)
                clipboardImage.setValue(nil)
                box.pasteTriggerID = UUID()
                try await wait("too many images notice") { box.reports.count == 3 && !box.uploading }
                #expect(box.reports.last == "Choose up to 16 images.")
                #expect(prepareCount == 0 && stageCount == 0)
                clipboardNoteData.setValue(nil)

                // 4. Valid PNG on unstarted Orbiter -> prepares instance once, survives nil -> firstInstance
                // transition without cancelling itself, caches thumbnail preview, and stages into draft.
                clipboardImage.setValue(ClipboardImage(data: png, format: .png))
                box.pasteTriggerID = UUID()
                try await wait("unstarted orbiter staged clipboard image") {
                    box.received.count == 1 && !box.uploading
                }
                #expect(prepareCount == 1 && stageCount == 1)
                #expect(box.received.first?.1.count == 1)
                #expect(box.cachedPreviews.first?.1.count == 1)
                #expect(box.cachedPreviews.first?.1.first?.data.isEmpty == false)

                // 5. Switching target while prepareInstanceForAttachments is in-flight cancels late writes.
                box.instance = nil
                box.received.removeAll()
                box.cachedPreviews.removeAll()
                // Let `onChange(of: instance)` settle before triggering the next unstarted-Orbiter paste.
                try await Task.sleep(for: .milliseconds(40))
                holdPrepare = true
                box.pasteTriggerID = UUID()
                try await wait("prepare held") { heldPrepare != nil }
                // Switch to another Orbiter before prepare finishes -> reports target-change cancellation (#4).
                let reportsBeforeSwitch = box.reports.count
                box.draftID = "orbiter-2"
                box.pendingBot = AgentChatPendingBotIdentity(hostID: hostID, conversationID: "orbiter-2", botRevision: 1)
                try await wait("target switch cancelled upload with notice") {
                    !box.uploading && box.reports.count == reportsBeforeSwitch + 1
                }
                #expect(box.reports.last == AgentChatPhotoPickerLifecycle.targetChangedAttachmentMessage)
                let lateContinuation = try #require(heldPrepare)
                heldPrepare = nil
                lateContinuation.resume(returning: preparedInstance)
                try await Task.sleep(for: .milliseconds(80))
                #expect(stageCount == 1)
                #expect(box.received.isEmpty && box.cachedPreviews.isEmpty)

                // Idle conversation switch must NOT emit a false cancellation notice.
                box.draftID = "orbiter-3"
                box.pendingBot = AgentChatPendingBotIdentity(hostID: hostID, conversationID: "orbiter-3", botRevision: 1)
                try await Task.sleep(for: .milliseconds(40))
                #expect(box.reports.count == reportsBeforeSwitch + 1)
            }
        }

        @Test
        func cameraFirstTimeDenialReconnectRecoveryAndFilenameLengthPreflight() async throws {
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            let hostID = UUID()
            let initialBot = AgentChatPendingBotIdentity(hostID: hostID, conversationID: "orbiter-cam", botRevision: 1)
            let preparedInstance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 99,
                processRuntimeID: "orbiter-cam-runtime",
                workspacePane: .init(serverID: "local", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%10",
                conversationID: "native-orbiter-cam",
                displayName: "Camera Orbiter",
                workingDirectory: "/isolated/cam",
                capabilities: nil,
                readiness: .ready
            )

            struct Harness: View {
                @Bindable var box: InputToolsBox
                let cameraStatus: @MainActor () -> AgentChatCameraAccessStatus
                let requestAccess: @MainActor () async -> Bool
                let prepareInstance: @MainActor (AgentChatPendingBotIdentity) async throws -> AgentWorkflowInstance
                let stageFiles: @MainActor ([DroppedFile], AgentWorkflowInstance) async throws -> [String]

                var body: some View {
                    AgentChatInputTools(
                        text: $box.text,
                        title: "Camera Orbiter",
                        instance: box.instance,
                        pendingBot: box.pendingBot,
                        draftID: box.draftID,
                        isVisible: box.isVisible,
                        enabled: box.enabled,
                        openTerminal: { },
                        report: { box.reports.append($0) },
                        prepareInstanceForAttachments: prepareInstance,
                        stageFiles: box.supportsStaging ? stageFiles : nil,
                        uploading: $box.uploading,
                        receiveAttachments: { scope, attachments in
                            box.received.append((scope, attachments))
                        },
                        cacheStagedImagePreviews: { scope, previews in
                            box.cachedPreviews.append((scope, previews))
                        },
                        editor: { Text("Editor") },
                        model: { EmptyView() },
                        refresh: { EmptyView() },
                        navigation: { EmptyView() }
                    )
                    .testCameraFlow(
                        available: { true },
                        accessStatus: cameraStatus,
                        requestAccess: requestAccess,
                        presentTriggerID: box.cameraPresentTriggerID,
                        captureTrigger: box.cameraCaptureTrigger
                    )
                    .testFileImport(
                        trigger: box.fileImportTrigger,
                        presentTriggerID: box.filePickerPresentTriggerID,
                        cancelTriggerID: box.filePickerCancelTriggerID
                    )
                    .environment(\.scenePhase, box.scenePhase)
                }
            }

            let box = InputToolsBox()
            box.draftID = "orbiter-cam"
            box.pendingBot = initialBot
            var cameraStatus: AgentChatCameraAccessStatus = .notDetermined
            var grantCamera = false
            var authRequests = 0
            var prepareCount = 0
            var stageCount = 0

            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-attach-name-\(UUID())")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let tooLongURL = tempDir.appendingPathComponent(String(repeating: "a", count: 237) + ".txt") // 241 bytes
            let validLengthURL = tempDir.appendingPathComponent(String(repeating: "b", count: 236) + ".txt") // 240 bytes
            try Data("hello".utf8).write(to: tooLongURL)
            try Data("hello".utf8).write(to: validLengthURL)

            let host = NSHostingView(rootView: Harness(
                box: box,
                cameraStatus: { cameraStatus },
                requestAccess: {
                    authRequests += 1
                    cameraStatus = grantCamera ? .authorized : .denied
                    return grantCamera
                },
                prepareInstance: { expected in
                    prepareCount += 1
                    #expect(expected == initialBot)
                    box.instance = preparedInstance
                    return preparedInstance
                },
                stageFiles: { files, target in
                    stageCount += 1
                    #expect(target.matchesBinding(preparedInstance))
                    return files.map { "/isolated/attachments/\($0.name)" }
                }
            ))
            let window = mount(host)
            defer {
                window.contentView = nil
                window.close()
            }
            host.layoutSubtreeIfNeeded()

            // #2: First-time `.notDetermined` camera authorization denied -> clear error, ZERO prepareBot, stays reusable.
            box.cameraPresentTriggerID = UUID()
            try await wait("camera denied error reported") {
                authRequests == 1 && box.reports.count == 1
            }
            #expect(box.reports.last == AgentChatPhotoPickerLifecycle.cameraDeniedMessage)
            #expect(prepareCount == 0 && stageCount == 0 && !box.uploading)

            // #5: 241-byte filename fails locally BEFORE calling prepareBot.
            box.fileImportTrigger = (UUID(), [tooLongURL])
            try await wait("oversized filename rejected locally") {
                box.reports.count == 2 && !box.uploading
            }
            #expect(box.reports.last == "An attachment has an invalid name.")
            #expect(prepareCount == 0 && stageCount == 0)

            // #3a: Real Host disconnect resets negotiated capabilities (`enabled == false` AND `stageFiles == nil`).
            // Confirming a photo during disconnect defers cleanly, then uploads ONCE when both recover.
            cameraStatus = .notDetermined
            grantCamera = true
            box.cameraPresentTriggerID = UUID()
            try await wait("camera permission granted") { authRequests == 2 }
            box.enabled = false
            box.supportsStaging = false
            try await Task.sleep(for: .milliseconds(30))
            box.cameraCaptureTrigger = (UUID(), png)
            try await wait("deferred camera reconnect notice") {
                box.reports.count == 3
            }
            #expect(box.reports.last?.contains("Reconnecting") == true)
            #expect(prepareCount == 0 && stageCount == 0)

            // Reconnect + capability re-negotiation finishes on the same target -> uploads EXACTLY ONCE.
            box.enabled = true
            box.supportsStaging = true
            try await wait("deferred camera photo staged after reconnect") {
                box.received.count == 1 && !box.uploading
            }
            try await Task.sleep(for: .milliseconds(60))
            #expect(prepareCount == 1 && stageCount == 1 && box.received.count == 1)
            #expect(box.received.first?.1.first?.name.hasPrefix("camera-photo.") == true)
            #expect(box.cachedPreviews.first?.1.count == 1)

            // #5 preserved path: 240-byte filename stages cleanly.
            box.fileImportTrigger = (UUID(), [validLengthURL])
            try await wait("240-byte filename staged") {
                box.received.count == 2 && !box.uploading
            }
            #expect(stageCount == 2)

            // #3a unsupported Host after reconnect (`enabled == true` while `supportsStaging` stays `false`)
            // fails cleanly with unsupported message and zero upload.
            box.cameraPresentTriggerID = UUID()
            try await Task.sleep(for: .milliseconds(30))
            box.enabled = false
            box.supportsStaging = false
            try await Task.sleep(for: .milliseconds(30))
            box.cameraCaptureTrigger = (UUID(), png)
            try await wait("unsupported host deferred notice") { box.reports.count == 4 }
            box.enabled = true
            try await wait("confirmed unsupported host failure") { box.reports.count == 5 }
            #expect(box.reports.last == "Attachments require an updated Host connection.")
            #expect(stageCount == 2)
            box.supportsStaging = true
            try await Task.sleep(for: .milliseconds(30))

            // #3b: Backgrounding while a captured photo is waiting for reconnect cancels it AND replaces
            // the auto-upload promise; returning to `.active` produces zero upload.
            box.cameraPresentTriggerID = UUID()
            try await Task.sleep(for: .milliseconds(30))
            box.enabled = false
            box.supportsStaging = false
            try await Task.sleep(for: .milliseconds(30))
            box.cameraCaptureTrigger = (UUID(), png)
            try await wait("background-test deferred notice") { box.reports.count == 6 }
            box.scenePhase = .background
            try await wait("background replaced pending camera promise") { box.reports.count == 7 }
            #expect(box.reports.last == AgentChatPhotoPickerLifecycle.cancelledPendingCameraPhotoMessage)
            box.scenePhase = .active
            box.enabled = true
            box.supportsStaging = true
            try await Task.sleep(for: .milliseconds(60))
            #expect(stageCount == 2 && box.received.count == 2)

            // #4b: Cancelling file importer clears pickerScope so a subsequent idle conversation switch
            // emits ZERO false interruption notices.
            let reportsBeforeCancelTest = box.reports.count
            box.filePickerPresentTriggerID = UUID()
            try await Task.sleep(for: .milliseconds(30))
            box.filePickerCancelTriggerID = UUID()
            try await Task.sleep(for: .milliseconds(30))
            box.draftID = "orbiter-after-cancel"
            box.pendingBot = AgentChatPendingBotIdentity(hostID: hostID, conversationID: "orbiter-after-cancel", botRevision: 1)
            try await Task.sleep(for: .milliseconds(50))
            #expect(box.reports.count == reportsBeforeCancelTest)

            // #3a + #4: Target switch while a captured photo is deferred for disconnect clears it with notice
            // and NEVER uploads into the new target when enabled & capabilities return to true.
            box.instance = nil
            try await Task.sleep(for: .milliseconds(30))
            box.cameraPresentTriggerID = UUID()
            try await Task.sleep(for: .milliseconds(30))
            box.enabled = false
            box.supportsStaging = false
            try await Task.sleep(for: .milliseconds(30))
            box.cameraCaptureTrigger = (UUID(), png)
            try await wait("second deferred camera notice") { box.reports.count == reportsBeforeCancelTest + 1 }
            box.draftID = "orbiter-other"
            box.pendingBot = AgentChatPendingBotIdentity(hostID: hostID, conversationID: "orbiter-other", botRevision: 1)
            try await wait("deferred camera target-change notice") { box.reports.count == reportsBeforeCancelTest + 2 }
            #expect(box.reports.last == AgentChatPhotoPickerLifecycle.targetChangedAttachmentMessage)
            box.enabled = true
            box.supportsStaging = true
            try await Task.sleep(for: .milliseconds(80))
            #expect(stageCount == 2 && box.received.count == 2)
        }

        @MainActor @Observable
        final class OrbiterConversationBox {
            var conversationID = "orbiter-a"
            var botRevision = 1
        }

        @Test
        func chatConversationViewShowsDraftThumbnailsAndUnstartedOrbiterStagesWithoutAutoSending() async throws {
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            let hostID = UUID()
            let creationID = UUID()
            let preferences = PreferencesService.inMemory()
            let drafts = ChatDrafts(preferences: preferences, namespace: "orbiter.attach.test.")
            let cache = ChatStagedAttachmentCache()
            let box = OrbiterConversationBox()

            let startedInstance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 321,
                processRuntimeID: "orbiter-started-runtime",
                workspacePane: .init(serverID: "local", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%12",
                conversationID: "native-orbiter-a",
                displayName: "Writer Orbiter",
                workingDirectory: "/isolated/writer",
                capabilities: nil,
                readiness: .ready
            )

            func makeSnapshot(conversationID: String, botRevision: Int, instance: AgentWorkflowInstance?) -> ChatPageSnapshot {
                var orbie = OrbieChatSnapshot(hostID: hostID)
                orbie.conversationID = conversationID
                orbie.title = conversationID == "orbiter-a" ? "Writer Orbiter" : "Other Orbiter"
                orbie.enabled = true
                orbie.hasCreation = true
                orbie.creationID = creationID
                orbie.instance = instance
                orbie.botVersion = 1
                orbie.botRevision = botRevision
                orbie.sharedChatVersion = AgentChatWire.version
                return ChatPageSnapshot(
                    hostID: hostID,
                    conversationID: conversationID,
                    title: orbie.title,
                    creationID: creationID,
                    instance: instance,
                    source: .saved,
                    supportsStagedAttachmentPreview: true,
                    orbieSnapshot: orbie
                )
            }

            var currentInstanceByConversation: [String: AgentWorkflowInstance] = [:]
            var loadedConversations: Set<String> = []
            var prepareCount = 0
            var stageCount = 0
            var sendCount = 0
            var holdPrepare = false
            var heldPrepare: CheckedContinuation<ChatPageSnapshot, Error>?

            struct Harness: View {
                @Bindable var box: OrbiterConversationBox
                let drafts: ChatDrafts
                let cache: ChatStagedAttachmentCache
                let makeAdapter: @MainActor (String, Int) -> ChatSessionAdapter

                var body: some View {
                    ChatConversationView(
                        adapter: makeAdapter(box.conversationID, box.botRevision),
                        drafts: drafts,
                        stagedAttachmentCache: cache,
                        isVisible: true,
                        isActive: true
                    )
                    .environment(\.scenePhase, .active)
                }
            }

            let makeAdapter: @MainActor (String, Int) -> ChatSessionAdapter = { conversationID, revision in
                ChatSessionAdapter(
                    id: "test-orbie",
                    draftScopeHost: "local",
                    initialDraftScope: conversationID,
                    isRoleSession: true,
                    title: conversationID == "orbiter-a" ? "Writer Orbiter" : "Other Orbiter",
                    readScopeKey: "test-orbie:\(conversationID)",
                    targetIdentityKey: "local:\(conversationID):\(revision)",
                    supportsControlsOnly: { false },
                    supportsModels: { false },
                    isConnected: { true },
                    isReady: { true },
                    isSupported: { true },
                    loadSnapshot: { _, _, _, _, _, _ in
                        loadedConversations.insert(conversationID)
                        return makeSnapshot(
                            conversationID: conversationID,
                            botRevision: revision,
                            instance: currentInstanceByConversation[conversationID]
                        )
                    },
                    loadText: { _, _, _ in "" },
                    prepareBot: { state in
                        prepareCount += 1
                        if holdPrepare {
                            return try await withCheckedThrowingContinuation { heldPrepare = $0 }
                        }
                        currentInstanceByConversation[state.conversationID] = startedInstance
                        return makeSnapshot(
                            conversationID: state.conversationID,
                            botRevision: state.orbieSnapshot?.botRevision ?? revision,
                            instance: startedInstance
                        )
                    },
                    send: { _ in
                        sendCount += 1
                        return ChatMutationReceipt()
                    },
                    receipt: { _ in ChatMutationReceipt() },
                    stopWaiting: { _, _ in ChatMutationReceipt() },
                    respond: { _, _, _, _, _ in ChatMutationReceipt() },
                    interrupt: { _, _, _ in ChatMutationReceipt() },
                    stageAttachments: { files, target, _ in
                        stageCount += 1
                        #expect(target.matchesBinding(startedInstance))
                        return files.map { "/isolated/attachments/\($0.name)" }
                    },
                    models: { _, _, _, _ in
                        AgentModelSnapshot(runtimeID: "", models: [], selection: nil, unavailableReason: nil)
                    }
                )
            }

            let note = try RoomNoteContent(blocks: [.image(RoomNoteRichText.image(png))])
            let encoded = try JSONEncoder().encode(note)

            try await withDependencies {
                $0[PreferencesService.self] = preferences
                $0[ClipboardClient.self].getData = { type in type == RoomNoteClipboardClient.contentType ? encoded : nil }
            } operation: {
                let host = NSHostingView(rootView: Harness(box: box, drafts: drafts, cache: cache, makeAdapter: makeAdapter))
                let window = mount(host)
                defer {
                    heldPrepare?.resume(throwing: CancellationError())
                    window.contentView = nil
                    window.close()
                }

                try await wait("unstarted orbiter composer ready") {
                    self.editor(in: host)?.receiveImages != nil
                        && (self.accessible("agent-chat-attachments", in: host)?.value(forKey: "accessibilityEnabled") as? Bool) == true
                }

                // 1. Pasting an image into an unstarted Orbiter prepares the bot, stages the attachment,
                // displays BOTH chip & thumbnail, keeps Remove button working, and NEVER auto-sends.
                let composer = try #require(editor(in: host))
                composer.paste(nil)
                try await wait("draft chip and thumbnail rendered") {
                    self.accessible("agent-chat-attachment", in: host) != nil
                        && self.accessible("agent-chat-attachment-thumbnail", in: host) != nil
                }
                #expect(prepareCount == 1)
                #expect(stageCount == 1)
                #expect(sendCount == 0)
                let savedDraft = drafts.draft(host: "local", conversation: "orbiter-a")
                #expect(savedDraft.attachments.count == 1)
                let stagedPath = try #require(savedDraft.attachments.first?.path)
                #expect(cache.data(for: .init(hostScope: "local", conversationScope: "orbiter-a", path: stagedPath)) != nil)

                // Removing the staged attachment via its `×` button clears the draft chip cleanly.
                let attachmentName = try #require(savedDraft.attachments.first?.name)
                let removeButton = try #require(accessible("Remove \(attachmentName)", in: host, attribute: "accessibilityLabel"))
                try press(removeButton)
                try await wait("attachment removed") {
                    self.accessible("agent-chat-attachment", in: host) == nil
                        && drafts.draft(host: "local", conversation: "orbiter-a").attachments.isEmpty
                }
                #expect(sendCount == 0)

                // 2. Switching to another conversation while prepareBot is suspended prevents late writes.
                currentInstanceByConversation.removeAll()
                loadedConversations.remove("orbiter-b")
                box.conversationID = "orbiter-b"
                try await wait("second unstarted orbiter ready") {
                    loadedConversations.contains("orbiter-b")
                        && self.editor(in: host)?.receiveImages != nil
                        && (self.accessible("agent-chat-attachments", in: host)?.value(forKey: "accessibilityEnabled") as? Bool) == true
                }
                holdPrepare = true
                let secondComposer = try #require(editor(in: host))
                secondComposer.paste(nil)
                try await wait("second prepareBot held") { heldPrepare != nil }

                // Switch back to orbiter-a before orbiter-b's prepareBot finishes -> notice survives target switch & refresh (#4).
                loadedConversations.remove("orbiter-a")
                box.conversationID = "orbiter-a"
                try await wait("target switch cancellation notice shown after refresh") {
                    loadedConversations.contains("orbiter-a")
                        && self.accessible("agent-chat-attachment-issue", in: host) != nil
                }
                let latePrepare = try #require(heldPrepare)
                heldPrepare = nil
                latePrepare.resume(returning: makeSnapshot(conversationID: "orbiter-b", botRevision: 1, instance: startedInstance))
                try await Task.sleep(for: .milliseconds(80))
                #expect(stageCount == 1)
                #expect(sendCount == 0)
                #expect(drafts.draft(host: "local", conversation: "orbiter-a").attachments.isEmpty)
                #expect(drafts.draft(host: "local", conversation: "orbiter-b").attachments.isEmpty)

                // Idle switch to a third conversation clears the prior notice and emits no new cancellation banner.
                loadedConversations.remove("orbiter-c")
                box.conversationID = "orbiter-c"
                try await wait("idle switch clears prior notice") {
                    loadedConversations.contains("orbiter-c")
                        && self.accessible("agent-chat-attachment-issue", in: host) == nil
                }
            }
        }

        private func mount(_ host: NSView) -> NSWindow {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            return window
        }

        private func editor(in view: NSView) -> ChatTextComposer.TextView? {
            if let editor = view as? ChatTextComposer.TextView {
                return editor
            }
            return view.subviews.compactMap { editor(in: $0) }.first
        }

        private func webView(in view: NSView) async throws -> WKWebView {
            func find(_ view: NSView) -> WKWebView? {
                if let web = view as? WKWebView {
                    return web
                }
                return view.subviews.compactMap(find).first
            }
            try await wait { find(view) != nil }
            return try #require(find(view))
        }

        private func wait(_ description: String = "expected state", _ condition: @MainActor () async throws -> Bool) async throws {
            for _ in 0..<200 {
                if try await condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            throw AgentWorkflowError("The isolated chat UI did not reach: \(description)")
        }

        private func switchDisplay(chat: Bool, in view: NSView) throws {
            func find(_ view: NSView) -> NSSegmentedControl? {
                if let control = view as? NSSegmentedControl {
                    return control
                }
                return view.subviews.compactMap(find).first
            }
            let control = try #require(find(view))
            control.selectedSegment = chat ? 1 : 0
            _ = control.sendAction(control.action, to: control.target)
        }

        private func accessible(_ text: String, in object: NSObject, attribute: String = "accessibilityIdentifier") -> NSObject? {
            let selector = NSSelectorFromString(attribute)
            if object.responds(to: selector), object.perform(selector)?.takeUnretainedValue() as? String == text {
                return object
            }
            let children = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: children) {
                for child in object.perform(children)?.takeUnretainedValue() as? [NSObject] ?? [] {
                    if let found = accessible(text, in: child, attribute: attribute) {
                        return found
                    }
                }
            }
            for child in (object as? NSView)?.subviews ?? [] {
                if let found = accessible(text, in: child, attribute: attribute) {
                    return found
                }
            }
            return nil
        }

        private func press(_ object: NSObject) throws {
            if let button = (object as? NSButtonCell)?.controlView as? NSButton {
                button.performClick(nil)
                return
            }
            if let button = object as? any NSAccessibilityButton {
                #expect(button.accessibilityPerformPress())
                return
            }
            // SwiftUI's AccessibilityNode implements the informal selector without
            // adopting NSAccessibilityProtocol. Use the existing AppKit test path.
            let selector = NSSelectorFromString("accessibilityPerformPress")
            try #require(object.responds(to: selector))
            let implementation = try #require(object.method(for: selector))
            let perform = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
            #expect(perform(object, selector))
        }
    }
#endif
