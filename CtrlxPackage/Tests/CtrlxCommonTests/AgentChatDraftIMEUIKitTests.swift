#if os(iOS)
    import CtrlxNetworking
    import Dependencies
    import SwiftUI
    import Testing
    import UIKit
    import WebKit
    @testable import CtrlxCommon

    @MainActor @Suite(.serialized)
    struct AgentChatDraftIMEUIKitTests {
        @MainActor
        final class Fixture {
            let preferences = PreferencesService.inMemory()
            var instance: AgentWorkflowInstance
            var form: AgentChatForm?
            var messages: [RichChatMessage] = []
            var inputIssue: String?
            var readingPane: PaneState?
            var reads = 0
            var nativeKeys: [TmuxKey] = []
            var snapshot: AgentChatSnapshot {
                var state = AgentChatSnapshot(hostID: instance.hostID, instance: instance)
                state.canNavigate = true
                state.navigationSelection = .terminal
                state.messages = messages
                state.inputIssue = inputIssue
                if instance.pluginID == "codex", let form {
                    state.questionForms = [form]
                    state.pendingQuestionCount = 1
                } else {
                    state.form = form
                }
                return state
            }

            init(_ plugin: String) {
                self.instance = .init(hostID: UUID(), pluginID: plugin, processID: 42, processRuntimeID: "ime-fixture", workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "A", displayName: "Agent", workingDirectory: "/fixture", capabilities: nil, readiness: .ready)
            }

            var drafts: ChatDrafts {
                .init(preferences: preferences, namespace: "agent.chat.draft.")
            }

            func scope(_ id: String) -> String {
                "conversation:\(instance.pluginID):\(id)"
            }

            var endpoint: AgentChatEndpoint {
                .init(id: "ime-fixture:\(instance.pluginID)", title: "Agent", pane: { self.readingPane }, acknowledge: { command in
                    guard let pane = self.readingPane, command.matches(pane) else { return }
                    self.reads += 1
                    self.readingPane?.agentSession?.markHandled()
                }, target: .init(workspacePane: instance.workspacePane, pluginID: instance.pluginID, conversationID: instance.conversationID), connected: { true }, supported: { true }, navigate: { key, _, _, _ in self.nativeKeys.append(key) }) { _ in
                    var response = AgentChatResponse(hostID: self.instance.hostID)
                    response.snapshot = self.snapshot
                    return response
                }
            }
        }

        @Test(arguments: ["codex", "claude-code", "antigravity"])
        func conversationChangeSeparatesMarkedTextAndDelayedCallbacks(plugin: String) async throws {
            let fixture = Fixture(plugin)
            fixture.drafts.setText("Draft A", host: fixture.endpoint.id, conversation: fixture.scope("A"))
            fixture.drafts.setText("Keep B", host: fixture.endpoint.id, conversation: fixture.scope("B"))
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                @MainActor
                func root() -> some View {
                    AgentChatPane(endpoint: fixture.endpoint) { _ in Color.clear }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                }
                let controller = UIHostingController(rootView: root())
                let window = try mount(controller)
                defer { close(window) }
                try await wait { editor(in: controller.view)?.text == "Draft A" }
                let previous = try #require(editor(in: controller.view))
                let delegate = try #require(previous.delegate)
                #expect(previous.becomeFirstResponder())
                previous.selectedRange = .init(location: previous.text.utf16.count, length: 0)
                previous.setMarkedText("zhong", selectedRange: .init(location: 5, length: 0))
                try #require(previous.markedTextRange != nil)
                delegate.textViewDidChange?(previous)

                fixture.instance.conversationID = "B"
                controller.rootView = root()
                try await wait { editor(in: controller.view)?.text == "Keep B" }
                let current = try #require(editor(in: controller.view))
                #expect(current !== previous)
                #expect(current.markedTextRange == nil)
                #expect(current.undoManager?.canUndo != true)
                previous.unmarkText()
                delegate.textViewDidChange?(previous)
                #expect(fixture.drafts.draft(host: fixture.endpoint.id, conversation: fixture.scope("B")).text == "Keep B")
                #expect(fixture.drafts.draft(host: fixture.endpoint.id, conversation: fixture.scope("A")).text.contains("zhong"))
            }
        }

        @Test(arguments: ["codex", "claude-code", "antigravity"])
        func sameConversationRefreshKeepsItsNativeComposition(plugin: String) async throws {
            let fixture = Fixture(plugin)
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                @MainActor
                func root() -> some View {
                    AgentChatPane(endpoint: fixture.endpoint) { _ in Color.clear }.environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                }
                let controller = UIHostingController(rootView: root())
                let window = try mount(controller)
                defer { close(window) }
                try await wait { editor(in: controller.view) != nil }
                // Wait for the initial native conversation to be adopted.
                try await Task.sleep(for: .milliseconds(200))
                let input = try #require(editor(in: controller.view))
                #expect(input.becomeFirstResponder())
                input.setMarkedText("pin yin", selectedRange: .init(location: 7, length: 0))
                try #require(input.markedTextRange != nil)
                let text = input.text
                controller.rootView = root()
                try await Task.sleep(for: .milliseconds(1_100))
                #expect(editor(in: controller.view) === input)
                #expect(input.markedTextRange != nil && input.text == text)
                input.unmarkText()
                input.delegate?.textViewDidChange?(input)
                #expect(fixture.drafts.draft(host: fixture.endpoint.id, conversation: fixture.scope("A")).text == text)
            }
        }

        @Test
        func workflowInputKeepsCompositionAndImagePaste() async throws {
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            let note = try RoomNoteContent(blocks: [.image(RoomNoteRichText.image(png))])
            let encoded = try JSONEncoder().encode(note)
            try await withDependencies { $0[ClipboardClient.self].getData = { $0 == RoomNoteClipboardClient.contentType ? encoded : nil } } operation: {
                var text = "Task "
                var images: [AgentWorkflowImageSource] = []
                @MainActor
                func root() -> some View {
                    AgentWorkflowTextInput(title: "Task", text: .init(get: { text }, set: { text = $0 }), isEditable: true, receive: { images = $0 }, accessibilityID: "agent-chat-draft")
                }
                let controller = UIHostingController(rootView: root())
                let window = try mount(controller)
                defer { close(window) }
                try await wait { editor(in: controller.view) != nil }
                let input = try #require(editor(in: controller.view))
                #expect(input.becomeFirstResponder())
                input.selectedRange = .init(location: input.text.utf16.count, length: 0)
                input.setMarkedText("ce shi", selectedRange: .init(location: 6, length: 0))
                try #require(input.markedTextRange != nil)
                let composing = input.text
                controller.rootView = root()
                try await Task.sleep(for: .milliseconds(80))
                #expect(editor(in: controller.view) === input)
                #expect(input.markedTextRange != nil && input.text == composing)
                input.unmarkText()
                input.paste(nil)
                #expect(images.count == 1)
                let image = try #require(images.first)
                #expect(try await image.load().data == png)
            }
        }

        @Test(arguments: [320.0, 390.0], [false, true])
        func focusedComposerKeepsToolsAndNativeEditor(width: Double, largeText: Bool) async throws {
            let fixture = Fixture("codex")
            var pane = PaneState(paneId: fixture.instance.paneID, currentPath: fixture.instance.workingDirectory, agentSession: .init(paneId: fixture.instance.paneID, pluginID: fixture.instance.pluginID, processRuntimeID: fixture.instance.processRuntimeID), claudeSessionID: fixture.instance.conversationID)
            pane.workspaceIdentity = fixture.instance.workspacePane
            fixture.readingPane = pane
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let root = AgentChatPane(endpoint: fixture.endpoint, showsHeader: false) { _ in Color.clear }
                    .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                    .dynamicTypeSize(largeText ? .xxxLarge : .large)
                    .frame(width: width, height: 520)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                let controller = UIHostingController(rootView: root)
                let window = try mount(controller)
                defer { close(window) }
                try await wait { editor(in: controller.view) != nil && element("agent-chat-up", in: controller.view) != nil }
                let input = try #require(editor(in: controller.view))
                @MainActor
                func frame(_ id: String) throws -> CGRect {
                    try #require(element(id, in: controller.view)).accessibilityFrame
                }
                try await wait("idle microphone beside editor") { try frame("agent-chat-voice").midY < frame("agent-chat-model").midY - 10 }
                #expect(input.becomeFirstResponder())
                let draft = String(repeating: "保留中文草稿 👩🏽‍💻\n", count: 15)
                input.insertText(draft)
                try await wait("focus moves microphone to toolbar") { try abs(frame("agent-chat-voice").midY - frame("agent-chat-model").midY) < 3 }
                #expect(editor(in: controller.view) === input && input.isFirstResponder && input.text == draft)
                let order = ["agent-chat-attachments", "agent-chat-model", "agent-chat-commands", "agent-chat-phrases", "agent-chat-refresh", "agent-chat-down", "agent-chat-up", "agent-chat-voice"]
                let frames = try order.map(frame)
                let pinned = try ["agent-chat-attachments", "agent-chat-model", "agent-chat-down", "agent-chat-up", "agent-chat-voice"].map(frame)
                let origin = controller.view.convert(CGPoint.zero, to: nil).x
                for value in pinned {
                    #expect(value.minX >= origin - 1 && value.maxX <= origin + width + 1)
                }
                if width >= 390 {
                    for (left, right) in zip(frames, frames.dropFirst()) {
                        #expect(left.maxX <= right.minX + 1)
                    }
                }
                #expect(try #require(element("agent-chat-down", in: controller.view)).accessibilityActivate())
                #expect(try #require(element("agent-chat-up", in: controller.view)).accessibilityActivate())
                try await wait { fixture.nativeKeys == [.down, .up] }
                #expect(input.text == draft)
                #expect(input.resignFirstResponder())
                try await wait("blur restores microphone") { try frame("agent-chat-voice").midY < frame("agent-chat-model").midY - 10 }
                #expect(editor(in: controller.view) === input && input.text == draft)
            }
        }

        private func element(_ id: String, in object: NSObject) -> NSObject? {
            let identifier = NSSelectorFromString("accessibilityIdentifier")
            if object.responds(to: identifier), object.perform(identifier)?.takeUnretainedValue() as? String == id {
                return object
            }
            let elements = NSSelectorFromString("accessibilityElements")
            if object.responds(to: elements) {
                for child in object.perform(elements)?.takeUnretainedValue() as? [NSObject] ?? [] {
                    if let found = element(id, in: child) {
                        return found
                    }
                }
            }
            for child in (object as? UIView)?.subviews ?? [] {
                if let found = element(id, in: child) {
                    return found
                }
            }
            return nil
        }

        @Test(arguments: [(320.0, 160.0), (320.0, 260.0), (390.0, 160.0), (390.0, 260.0)], [false, true])
        func longChatDraftStaysInsideItsViewport(size: (Double, Double), largeText: Bool) async throws {
            let (width, height) = size
            let fixture = Fixture("codex")
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let root = AgentChatPane(endpoint: fixture.endpoint, showsHeader: false) { _ in Color.clear }
                    .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                    .dynamicTypeSize(largeText ? .xxxLarge : .large)
                    .frame(width: width, height: height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                let controller = UIHostingController(rootView: root)
                controller.traitOverrides.preferredContentSizeCategory = largeText ? .extraExtraExtraLarge : .large
                let window = try mount(controller)
                defer { close(window) }
                try await wait("mount \(size) large=\(largeText)") { (editor(in: controller.view)?.bounds.height ?? 0) > 0 }
                let input = try #require(editor(in: controller.view))
                let single = input.bounds.height
                #expect(input.becomeFirstResponder())
                let long = String(repeating: "中文草稿 👩🏽‍💻 https://example.test/a/long/path/with/many/segments\n", count: 20)
                input.insertText(long)
                try await wait("grow \(size) large=\(largeText), single=\(single), bounds=\(input.bounds), content=\(input.contentSize)") { input.bounds.height > single + 5 && input.contentSize.height > input.bounds.height }
                let line = try #require(input.font?.lineHeight)
                let insets = input.textContainerInset.top + input.textContainerInset.bottom
                #expect(input.bounds.height <= ceil(line * 6 + insets) + 1)
                #expect(input.isScrollEnabled && input.clipsToBounds)
                let frame = input.convert(input.bounds, to: controller.view)
                #expect(frame.minY >= controller.view.safeAreaInsets.top - 1 && frame.maxY <= height + controller.view.safeAreaInsets.top + 1)
                #expect(frame.minX >= -1 && frame.maxX <= width + 1)

                input.selectedRange = .init(location: (input.text as NSString).length, length: 0)
                input.scrollRangeToVisible(input.selectedRange)
                try await wait("tail \(size) large=\(largeText), caret=\(input.caretRect(for: input.endOfDocument)), bounds=\(input.bounds)") { input.contentOffset.y > 0 && input.caretRect(for: input.endOfDocument).intersects(input.bounds) }
                input.insertText("末尾继续编辑")
                try await wait("save \(size) large=\(largeText)") { fixture.drafts.draft(host: fixture.endpoint.id, conversation: fixture.scope("A")).text.hasSuffix("末尾继续编辑") }
                input.selectedRange = .init(location: 0, length: 0)
                input.scrollRangeToVisible(input.selectedRange)
                try await wait("head \(size) large=\(largeText), caret=\(input.caretRect(for: input.beginningOfDocument)), bounds=\(input.bounds)") { input.caretRect(for: input.beginningOfDocument).intersects(input.bounds) }
                input.selectedRange = .init(location: 0, length: (input.text as NSString).length)
                input.insertText("短消息")
                try await wait("shrink \(size) large=\(largeText), single=\(single), bounds=\(input.bounds), content=\(input.contentSize)") { abs(input.bounds.height - single) <= 1 }
                #expect(fixture.drafts.draft(host: fixture.endpoint.id, conversation: fixture.scope("A")).text == "短消息")
            }
        }

        @Test(arguments: ["claude-code", "codex"], [220.0, 240.0])
        func compactQuestionsKeepTheirViewportWithLongDraft(plugin: String, height: Double) async throws {
            let fixture = Fixture(plugin)
            fixture.form = .init(requestID: "compact-question", request: .askUserQuestion(.init(questions: [.init(id: "one", question: "Choose a target", header: "Target", options: [.init(id: "yes", label: "Yes", description: "")], multiSelect: false)])))
            let draft = String(repeating: "中文长草稿\n", count: 15)
            fixture.drafts.setText(draft, host: fixture.endpoint.id, conversation: fixture.scope("A"))
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let root = AgentChatPane(endpoint: fixture.endpoint, showsHeader: true) { _ in Color.clear }
                    .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                    .frame(width: 390, height: height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                let controller = UIHostingController(rootView: root)
                let window = try mount(controller)
                defer { close(window) }
                try await wait("compact form \(plugin) \(height)") { questionScroll(in: controller.view) != nil && editor(in: controller.view)?.text == draft }
                let input = try #require(editor(in: controller.view))
                let scroll = try #require(questionScroll(in: controller.view))
                #expect(scroll.bounds.height >= 28)
                let formFrame = scroll.convert(scroll.bounds, to: controller.view)
                let editorFrame = input.convert(input.bounds, to: controller.view)
                #expect(formFrame.maxY <= editorFrame.minY + 1)
                #expect(editorFrame.maxY <= height + controller.view.safeAreaInsets.top + 1)
                scroll.setContentOffset(.init(x: 0, y: max(0, scroll.contentSize.height - scroll.bounds.height)), animated: false)
                #expect(scroll.contentOffset.y >= scroll.contentSize.height - scroll.bounds.height - 1)
                #expect(fixture.drafts.draft(host: fixture.endpoint.id, conversation: fixture.scope("A")).text == draft)
            }
        }

        @Test(arguments: ["claude-code", "codex"], [false, true])
        func collapsedHistoryWaitsToReadANewReply(plugin: String, longDraft: Bool) async throws {
            let fixture = Fixture(plugin)
            let instance = fixture.instance
            let turn = PluginWorkflowTurn(nativeTurnID: "turn-a", transcriptPath: "/fixture/conversation.jsonl")
            fixture.readingPane = .init(paneId: instance.paneID, agentSession: .init(paneId: instance.paneID, pluginID: plugin, state: .working, processRuntimeID: instance.processRuntimeID), claudeSessionID: instance.conversationID, workspaceIdentity: instance.workspacePane)
            let draft = longDraft ? String(repeating: "中文长草稿\n", count: 15) : "Short draft"
            fixture.drafts.setText(draft, host: fixture.endpoint.id, conversation: fixture.scope("A"))
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                @MainActor
                func root(_ height: Double) -> some View {
                    AgentChatPane(endpoint: fixture.endpoint, showsHeader: true) { _ in Color.clear }
                        .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                        .frame(width: 390, height: height)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                let controller = UIHostingController(rootView: root(220))
                let window = try mount(controller)
                defer { close(window) }
                try await wait("initial history viewport") { editor(in: controller.view)?.text == draft && webView(in: controller.view).map { longDraft ? $0.bounds.height == 0 : $0.bounds.height > 0 } == true }
                let web = try #require(webView(in: controller.view))
                #expect(fixture.reads == 0)
                fixture.readingPane?.agentSession?.completionTurn = turn
                fixture.readingPane?.agentSession?.state = .doneWorking(summary: "Finished")
                fixture.messages = [.init(id: UUID(), text: "Question", answer: "Delayed native reply", source: .init(instance), completionTurn: turn)]
                try await wait("native reply loaded") { try (await web.evaluateJavaScript("document.body.innerText.includes('Delayed native reply')")) as? Bool == true }
                #expect(fixture.reads == (longDraft ? 0 : 1))
                #expect(fixture.readingPane?.agentSession?.state == (longDraft ? .doneWorking(summary: "Finished") : .idle))
                controller.rootView = root(420)
                try await wait("visible reply read") { web.bounds.height > 0 && fixture.reads == 1 }
                controller.rootView = root(430)
                controller.view.layoutIfNeeded()
                #expect(fixture.reads == 1 && fixture.readingPane?.agentSession?.state == .idle)
                #expect(fixture.drafts.draft(host: fixture.endpoint.id, conversation: fixture.scope("A")).text == draft)
            }
        }

        @Test(arguments: ["claude-code", "codex"], [false, true])
        func shortFormsLeaveHistoryReadable(plugin: String, notice: Bool) async throws {
            let fixture = Fixture(plugin)
            fixture.instance.readiness = .awaitingHuman
            fixture.messages = [.init(id: UUID(), text: "Question", answer: "Earlier native answer\n\n" + String(repeating: "A readable paragraph.\n\n", count: 50), source: .init(fixture.instance))]
            if notice {
                fixture.inputIssue = "The Agent is working, waiting for input, or has a terminal draft. Your chat draft is kept."
            }
            func question(_ text: String) -> AgentChatForm {
                .init(requestID: "history-question", request: .askUserQuestion(.init(questions: [.init(id: "one", question: text, header: "Target", options: [.init(id: "a", label: "A", description: ""), .init(id: "b", label: "B", description: "")], multiSelect: false)])))
            }
            fixture.form = question("Which of the options above?")
            fixture.drafts.setText("Short draft", host: fixture.endpoint.id, conversation: fixture.scope("A"))
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let root = AgentChatPane(endpoint: fixture.endpoint, showsHeader: true) { _ in Color.clear }
                    .environment(\.agentChatEnabled, true).environment(\.scenePhase, .active)
                    .frame(width: 390, height: notice ? 490 : 440)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                let controller = UIHostingController(rootView: root)
                let window = try mount(controller)
                defer { close(window) }
                try await wait("short form and history: \(plugin), notice=\(notice), history=\(String(describing: webView(in: controller.view)?.bounds)), form=\(String(describing: questionScroll(in: controller.view)?.bounds)), content=\(String(describing: questionScroll(in: controller.view)?.contentSize))") { webView(in: controller.view).map { $0.bounds.height >= 28 } == true && questionScroll(in: controller.view).map { $0.bounds.height >= 28 } == true }
                let web = try #require(webView(in: controller.view))
                let scroll = try #require(questionScroll(in: controller.view))
                #expect(scroll.bounds.height <= scroll.contentSize.height + 1)
                try await wait("native history loaded") { try (await web.evaluateJavaScript("document.body.innerText.includes('Earlier native answer')")) as? Bool == true }
                _ = try await web.evaluateJavaScript("window.scrollTo(0,180); void 0")
                #expect(try ((await web.evaluateJavaScript("window.scrollY")) as? Double ?? 0) > 0)
                fixture.form = question(String(repeating: "A longer question requiring scrolling.\n", count: 30))
                try await wait("growing form remains scrollable") { scroll.contentSize.height > 400 && scroll.bounds.height <= 320 }
                scroll.setContentOffset(.init(x: 0, y: max(0, scroll.contentSize.height - scroll.bounds.height)), animated: false)
                #expect(scroll.contentOffset.y >= scroll.contentSize.height - scroll.bounds.height - 1)
                #expect(fixture.drafts.draft(host: fixture.endpoint.id, conversation: fixture.scope("A")).text == "Short draft")
            }
        }

        private func webView(in view: UIView) -> WKWebView? {
            if let web = view as? WKWebView {
                return web
            }
            return view.subviews.lazy.compactMap { webView(in: $0) }.first
        }

        private func questionScroll(in view: UIView) -> UIScrollView? {
            if view is WKWebView {
                return nil
            }
            if let scroll = view as? UIScrollView, !(scroll is UITextView) {
                return scroll
            }
            return view.subviews.lazy.compactMap { questionScroll(in: $0) }.first
        }

        private func mount(_ controller: UIViewController) throws -> UIWindow {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.layoutIfNeeded()
            return window
        }

        private func close(_ window: UIWindow) {
            window.endEditing(true)
            window.isHidden = true
            window.rootViewController = nil
        }

        private func editor(in view: UIView) -> UITextView? {
            if let input = view as? UITextView, input.accessibilityIdentifier == "agent-chat-draft" {
                return input
            }
            return view.subviews.lazy.compactMap { editor(in: $0) }.first
        }

        private func wait(_ detail: @autoclosure () -> String = "", _ ready: @MainActor () async throws -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while ContinuousClock.now < deadline {
                if try await ready() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw AgentWorkflowError("The isolated UIKit composer did not reach the expected draft. \(detail())")
        }
    }
#endif
