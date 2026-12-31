#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor
    @Suite(.serialized)
    struct ChatModelPickerLayoutTests {
        @Test("macOS Model and Reasoning popover renders header, sections, and choices without left/right clipping at 360×420")
        func macPopoverBoundsHaveNoHorizontalClippingAndSelectModel() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let hostID = UUID()
            let pane = WorkspacePaneIdentity(serverID: "local", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let instance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 42,
                processRuntimeID: "rt-1",
                workspacePane: pane,
                paneID: "%1",
                conversationID: "conv-1",
                displayName: "Orbie",
                workingDirectory: "/work",
                capabilities: nil,
                readiness: .ready
            )
            let initialSelection = AgentModelSelection(model: "gpt-6.3-astra", effort: "medium")
            let snapshot = AgentModelSnapshot(
                runtimeID: "rt-1",
                models: [
                    .init(id: "gpt-6.3-astra", name: "GPT-6.3-Astra", efforts: ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"], defaultEffort: "medium"),
                    .init(id: "gpt-6.2-astra", name: "GPT-6.2-Astra", efforts: ["low", "medium", "high"], defaultEffort: "medium"),
                ],
                selection: initialSelection,
                unavailableReason: nil,
                catalogWarning: nil,
                conversationID: "conv-1"
            )
            var receivedRequests: [AgentModelControls] = []

            let popoverSize = CGSize(width: 360, height: 420)
            let window = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: popoverSize.width, height: popoverSize.height),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let picker = ChatModelPicker(instance: instance) { control in
                receivedRequests.append(control)
                if let selected = control.selection {
                    return AgentModelSnapshot(
                        runtimeID: snapshot.runtimeID,
                        models: snapshot.models,
                        selection: selected,
                        unavailableReason: nil,
                        catalogWarning: nil,
                        conversationID: snapshot.conversationID
                    )
                }
                return snapshot
            }
            .frame(width: popoverSize.width, height: popoverSize.height)
            .transaction { $0.disablesAnimations = true }

            window.contentView = NSHostingView(rootView: picker)
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            let title = try await waitFor("chat-model-picker-title", in: window)
            let refresh = try await waitFor("chat-model-picker-refresh", in: window)
            let done = try await waitFor("chat-model-picker-done", in: window)
            let section = try await waitFor("chat-model-section-gpt-6.3-astra", in: window)
            let lowChoice = try await waitFor("chat-model-choice-gpt-6.3-astra-low", in: window)
            let highChoice = try await waitFor("chat-model-choice-gpt-6.3-astra-high", in: window)

            let container = window.frame
            for (name, node) in [
                ("title", title),
                ("refresh", refresh),
                ("done", done),
                ("section", section),
                ("lowChoice", lowChoice),
                ("highChoice", highChoice),
            ] {
                let frame = axFrame(node)
                #expect(!frame.isEmpty, "Expected non-empty frame for \(name)")
                #expect(
                    frame.minX >= container.minX + 8,
                    "Expected leading inset >= 8pt for \(name) (minX=\(frame.minX), containerMinX=\(container.minX))"
                )
                #expect(
                    frame.maxX <= container.maxX - 8,
                    "Expected trailing inset >= 8pt for \(name) (maxX=\(frame.maxX), containerMaxX=\(container.maxX))"
                )
            }

            // Selecting an effort sends guarded selection payload with expected conversation & selection.
            try await press("chat-model-choice-gpt-6.3-astra-high", in: window)
            for _ in 0..<100 where receivedRequests.count < 2 {
                try await Task.sleep(for: .milliseconds(20))
            }
            let change = try #require(receivedRequests.last)
            #expect(change.selection == .init(model: "gpt-6.3-astra", effort: "high"))
            #expect(change.expectedSelection == initialSelection)
            #expect(change.expectedConversationID == "conv-1")
        }

        private func element(_ id: String, in window: NSWindow) -> AnyObject? {
            var queue: [AnyObject] = [window]
            var seen: Set<ObjectIdentifier> = []
            let idSelector = NSSelectorFromString("accessibilityIdentifier")
            let childrenSelector = NSSelectorFromString("accessibilityChildren")
            while !queue.isEmpty {
                let current = queue.removeFirst()
                guard seen.insert(ObjectIdentifier(current)).inserted else { continue }
                if
                    current.responds(to: idSelector),
                    let value = current.perform(idSelector)?.takeUnretainedValue() as? String,
                    value == id {
                    return current
                }
                if
                    current.responds(to: childrenSelector),
                    let children = current.perform(childrenSelector)?.takeUnretainedValue() as? [AnyObject] {
                    queue.append(contentsOf: children)
                }
            }
            return nil
        }

        private func waitFor(_ id: String, in window: NSWindow) async throws -> AnyObject {
            for _ in 0..<150 {
                if let found = element(id, in: window) {
                    return found
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            return try #require(element(id, in: window), "Timed out waiting for \(id)")
        }

        private func press(_ id: String, in window: NSWindow) async throws {
            let target = try await waitFor(id, in: window)
            let selector = NSSelectorFromString("accessibilityPerformPress")
            let method = try #require(target.method(for: selector))
            let result = unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(target, selector)
            #expect(result, "Expected accessibilityPerformPress to succeed for \(id)")
        }

        private func axFrame(_ node: AnyObject) -> CGRect {
            let selector = NSSelectorFromString("accessibilityFrame")
            guard let method = node.method(for: selector) else { return .zero }
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(node, selector)
        }
    }
#endif
