#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import Dependencies
    import SwiftUI
    import Testing
    import WebKit
    @testable import CtrlxCommon

    @MainActor @Suite(.serialized)
    struct AgentChatPaneTests {
        @MainActor
        final class Fixture {
            let preferences = PreferencesService.inMemory()
            var instance: AgentWorkflowInstance
            var state: AgentChatSnapshot
            var generation = UUID()
            var sends = 0
            var stops = 0
            var terminalCreations = 0
            var terminalVisible = true
            var mode: Bool?
            var supported = true
            var failSend = false
            var failReceipt = false
            var requests: [ManageAgentChat] = []

            init(plugin: String, conversationID: String = UUID().uuidString) {
                self.instance = .init(hostID: UUID(), pluginID: plugin, processID: 123, processRuntimeID: "isolated-runtime", workspacePane: .init(serverID: "isolated", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: conversationID, displayName: "Development", workingDirectory: "/isolated", capabilities: nil, readiness: .ready)
                self.state = .init(hostID: instance.hostID, instance: instance)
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

            var endpoint: AgentChatEndpoint {
                let captured = generation
                return .init(id: "isolated-\(instance.pluginID)", title: instance.displayName, target: .init(workspacePane: instance.workspacePane, pluginID: instance.pluginID, conversationID: instance.conversationID), connected: { true }, supported: { self.supported }, generation: { self.generation }) { request in
                    guard captured == self.generation else { throw AgentWorkflowError("The old transport was closed") }
                    self.requests.append(request)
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
                    if case let .send(id, _) = request.operation {
                        response.acceptedMessageID = id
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

        @Test(arguments: ["codex", "claude-code", "antigravity"])
        func switchingModeKeepsTerminalRendererAndDraft(plugin: String) async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: plugin)
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let root = AgentChatPane(endpoint: fixture.endpoint, onModeChange: { fixture.mode = $0 }) { _ in TerminalProbe(fixture: fixture) }
                    .environment(\.scenePhase, .active)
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
        func unavailableHostKeepsTerminalInputAndDoesNotReadChat() async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: "codex")
            fixture.supported = false
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint, onModeChange: { fixture.mode = $0 }) { _ in TerminalProbe(fixture: fixture) })
                let window = mount(host)
                defer { window.contentView = nil
                    window.close()
                }
                try await wait { fixture.mode == false }
                #expect(fixture.terminalVisible && fixture.sends == 0)
                #expect(editor(in: host)?.focusID == nil)
            }
        }

        @Test
        func uncertainSendKeepsOriginalDraftAndIsNeverReplayed() async throws {
            _ = NSApplication.shared
            let fixture = Fixture(plugin: "antigravity")
            fixture.failSend = true
            fixture.preferences.setBool(value: true, forKey: fixture.endpoint.preferenceKey)
            try await withDependencies { $0[PreferencesService.self] = fixture.preferences } operation: {
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.scenePhase, .active))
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
                    AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.scenePhase, .active)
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
                    AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.scenePhase, .active)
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
                    AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.scenePhase, .active)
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
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.scenePhase, .active))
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
                let host = NSHostingView(rootView: AgentChatPane(endpoint: fixture.endpoint) { _ in TerminalProbe(fixture: fixture) }.environment(\.scenePhase, .active))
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

        private func mount(_ host: NSView) -> NSWindow {
            _ = NSApplication.shared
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
