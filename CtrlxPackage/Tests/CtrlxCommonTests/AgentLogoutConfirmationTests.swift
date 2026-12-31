#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor
    @Suite(.serialized)
    struct AgentLogoutConfirmationTests {
        @Test("Logout requires confirmation, while Cancel leaves the Agent untouched")
        func confirmOrCancel() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            var pane = PaneState(paneId: "%7", sessionName: "project", currentPath: "/repo", workspaceIdentity: .init(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID()))
            pane.agentSession = .init(paneId: pane.paneId, pluginID: "codex", processRuntimeID: "original")
            pane.claudeSessionID = UUID().uuidString
            var performed: [RestartAgentSession] = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 680, height: 400), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: Fixture(pane: pane, perform: { performed.append($0) }))
            window.orderBack(nil)
            defer { window.close() }

            for confirms in [false, true] {
                try await wait { element("agentLogout.%7", in: window) != nil }
                try press(#require(element("agentLogout.%7", in: window)))
                try await wait { !window.sheets.isEmpty }
                let sheet = try #require(window.sheets.first)
                #expect(performed.isEmpty)
                #expect(element("Log Out and Log In?", in: sheet, attribute: "accessibilityValue") != nil)
                try press(#require(element(confirms ? "Log Out and Log In" : "Cancel", in: sheet, attribute: "accessibilityLabel")))
                try await wait { window.sheets.isEmpty }
                #expect(performed.count == (confirms ? 1 : 0))
            }
            let request = try #require(performed.first)
            #expect(request.logoutBeforeResume)
            #expect(request.source.paneID == pane.paneId)
            #expect(request.source.workspaceIdentity == pane.workspaceIdentity)
            #expect(request.source.sessionID == pane.claudeSessionID)
            #expect(request.runtimeID == "original")
        }

        private struct Fixture: View {
            let pane: PaneState
            let perform: (RestartAgentSession) -> Void
            @State private var pending: AgentLogoutConfirmation?

            var body: some View {
                AgentRestartMenu(panes: [pane], logoutBeforeResume: true) { request in
                    pending = AgentLogoutConfirmation(request: request) { perform(request) }
                }
                .padding()
                .agentLogoutConfirmation($pending)
            }
        }

        private func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(condition(), "Logout confirmation did not reach the expected UI state")
        }

        private func element(_ text: String, in object: NSObject, attribute: String = "accessibilityIdentifier") -> NSObject? {
            let selector = NSSelectorFromString(attribute)
            if object.responds(to: selector), object.perform(selector)?.takeUnretainedValue() as? String == text {
                return object
            }
            let children = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: children) {
                for child in object.perform(children)?.takeUnretainedValue() as? [NSObject] ?? [] {
                    if let found = element(text, in: child, attribute: attribute) {
                        return found
                    }
                }
            }
            for child in (object as? NSView)?.subviews ?? [] {
                if let found = element(text, in: child, attribute: attribute) {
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
            let selector = NSSelectorFromString("accessibilityPerformPress")
            let implementation = try #require(object.method(for: selector))
            let action = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
            _ = action(object, selector)
        }
    }
#endif
