#if os(iOS)
    import CtrlxNetworking
    import Dependencies
    import SwiftUI
    import Testing
    import UIKit
    @testable import CtrlxCommon

    @MainActor @Suite(.serialized)
    struct AgentChatDraftIMEUIKitTests {
        @MainActor
        final class Fixture {
            let preferences = PreferencesService.inMemory()
            var instance: AgentWorkflowInstance
            var snapshot: AgentChatSnapshot {
                .init(hostID: instance.hostID, instance: instance)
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
                .init(id: "ime-fixture:\(instance.pluginID)", title: "Agent", target: .init(workspacePane: instance.workspacePane, pluginID: instance.pluginID, conversationID: instance.conversationID), connected: { true }, supported: { true }) { _ in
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
                    AgentChatPane(endpoint: fixture.endpoint) { _ in Color.clear }.environment(\.scenePhase, .active)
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
                    AgentChatPane(endpoint: fixture.endpoint) { _ in Color.clear }.environment(\.scenePhase, .active)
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

        private func wait(_ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while ContinuousClock.now < deadline {
                if ready() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw AgentWorkflowError("The isolated UIKit composer did not reach the expected draft.")
        }
    }
#endif
