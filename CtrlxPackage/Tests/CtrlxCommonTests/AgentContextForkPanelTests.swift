#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxCommon

    @MainActor
    @Suite(.serialized)
    struct AgentContextForkPanelTests {
        @Test("Context Fork is opt-in beside the Agent picker and submits through the shared panel", arguments: [false, true])
        func contextForkControl(supported: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%1", sessionName: "fixture", currentPath: "/repo",
                agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: UUID().uuidString
            )))
            let preparation = AgentForkPreparation(
                source: source, worktree: nil,
                handoffTargets: [.init(pluginID: "codex", displayName: "Codex", isNativeFork: true)],
                handoffPreview: .init(sourcePluginID: "codex", sourceDisplayName: "Codex", totalItemCount: 1, includedItemCount: 1, omittedItemCount: 0, estimatedBytes: 128, targetMaximumInputBytes: 65_536, truncated: false)
            )
            var submitted: ForkAgentSession?
            let configuration = AgentForkConfiguration(
                sources: [source], hostSupportsHandoff: true, hostSupportsSameAgentContextFork: supported,
                prepare: { _ in preparation }, fork: { submitted = $0 }
            )
            let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            try await wait("native mode") { values(host).contains("Codex (Native Fork)") }
            let toggle = nodes(host).first { attribute("accessibilityLabel", $0) as? String == "Use Context Fork" }
            #expect((toggle != nil) == supported)
            guard supported else { return }
            let control = try #require(toggle)
            #expect((attribute("accessibilityValue", control) as? NSNumber)?.boolValue == false)
            let picker = try #require(nodes(host).first { attribute("accessibilityValue", $0) as? String == "Codex (Native Fork)" })
            let pickerFrame = try #require(picker as? NSAccessibilityElementProtocol).accessibilityFrame()
            let toggleFrame = try #require(control as? NSAccessibilityElementProtocol).accessibilityFrame()
            #expect(toggleFrame.minX >= pickerFrame.maxX)
            #expect(abs(toggleFrame.midY - pickerFrame.midY) < 12)
            #expect(action("accessibilityPerformPress", on: control))
            try await wait("context fields") { values(host).contains("Codex (Context Fork)") && values(host).contains("Continuation Instruction") }
            // Switching back restores the native path; enabling again retains an explicit intent.
            #expect(action("accessibilityPerformPress", on: control))
            try await wait("native mode") { values(host).contains("Codex (Native Fork)") }
            #expect(action("accessibilityPerformPress", on: control))
            try await wait("context mode") { values(host).contains("Codex (Context Fork)") }
            let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
            name.stringValue = "context-copy"
            name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
            try await wait("enabled submit") {
                nodes(host).contains { attribute("accessibilityLabel", $0) as? String == "Context Fork" && action("isAccessibilityEnabled", on: $0) }
            }
            let create = try #require(nodes(host).first { attribute("accessibilityLabel", $0) as? String == "Context Fork" })
            #expect(action("accessibilityPerformPress", on: create))
            try await wait("submitted") { submitted != nil }
            #expect(submitted?.useContextFork == true && submitted?.targetPluginID == "codex")
        }

        private func wait(_ stage: String, _ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw AgentForkError("Fork panel did not update: \(stage).")
        }

        private func attribute(_ name: String, _ node: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
        }

        private func action(_ name: String, on node: NSObject) -> Bool {
            let selector = NSSelectorFromString(name)
            guard node.responds(to: selector), let implementation = node.method(for: selector) else { return false }
            let call = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
            return call(node, selector)
        }

        private func nodes(_ root: NSObject) -> [NSObject] {
            var queue = [root], result: [NSObject] = [], seen: Set<ObjectIdentifier> = []
            while !queue.isEmpty {
                let node = queue.removeFirst()
                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                result.append(node)
                queue += attribute("accessibilityChildren", node) as? [NSObject] ?? []
                queue += (node as? NSView)?.subviews ?? []
            }
            return result
        }

        private func values(_ root: NSObject) -> [String] {
            nodes(root).flatMap { [attribute("accessibilityValue", $0), attribute("accessibilityLabel", $0)].compactMap { $0 as? String } }
        }
    }
#endif
