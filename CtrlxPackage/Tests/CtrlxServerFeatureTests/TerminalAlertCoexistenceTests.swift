#if os(macOS)
    import AppKit
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxCore
    @testable import CtrlxServerCore
    @testable import CtrlxServerFeature
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerWorkflows

    @MainActor
    @Suite(.serialized)
    struct TerminalAlertCoexistenceTests {
        @Test("Close, logout, error and hook alerts remain usable on the same workbench")
        func coexistence() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            var pane = PaneState(paneId: "%7", sessionName: "project", tmuxWindowId: "@7", currentPath: "/repo", workspaceIdentity: .init(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID()))
            pane.agentSession = .init(paneId: pane.paneId, pluginID: "codex", processRuntimeID: "original")
            pane.claudeSessionID = UUID().uuidString
            let terminal = try #require(TmuxWindow.groupPanes([pane]).first)
            var closes = 0
            var logouts = 0
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 680, height: 400), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: Fixture(pane: pane, terminal: terminal, closed: { closes += 1 }, loggedOut: { logouts += 1 }))
            window.orderBack(nil)
            defer { window.close() }

            for (trigger, title, confirm) in [
                ("close-running", "Close Tab?", "Close Anyway"),
                ("close-last", "Close Folder?", "Close Folder"),
                ("agentLogout.%7", "Log Out and Log In?", "Log Out and Log In"),
            ] {
                for confirms in [false, true] {
                    let previousCloses = closes, previousLogouts = logouts
                    try await press(trigger, in: window)
                    try await wait { window.sheets.first.map { element(title, in: $0, attribute: "accessibilityValue") != nil } == true }
                    #expect(closes == previousCloses && logouts == previousLogouts)
                    try await press(confirms ? confirm : "Cancel", in: #require(window.sheets.first), attribute: "accessibilityLabel")
                    try await wait { window.sheets.isEmpty }
                    #expect(closes == previousCloses + (confirms && trigger != "agentLogout.%7" ? 1 : 0))
                    #expect(logouts == previousLogouts + (confirms && trigger == "agentLogout.%7" ? 1 : 0))
                }
            }
            for (trigger, title) in [("error", "Terminal Error"), ("hooks", "Hook Approval")] {
                try await press(trigger, in: window)
                try await wait { window.sheets.first.map { element(title, in: $0, attribute: "accessibilityValue") != nil } == true }
                try await press("OK", in: #require(window.sheets.first), attribute: "accessibilityLabel")
                try await wait { window.sheets.isEmpty }
            }
            // Closing still works after using every other alert on this host.
            try await press("close-running", in: window)
            try await wait { !window.sheets.isEmpty }
            try await press("Cancel", in: #require(window.sheets.first), attribute: "accessibilityLabel")
            try await wait { window.sheets.isEmpty }
            #expect(closes == 2 && logouts == 1)
        }

        private struct Fixture: View {
            let pane: PaneState
            let terminal: TmuxWindow
            let closed: @MainActor () -> Void
            let loggedOut: @MainActor () -> Void
            @State private var error: String?
            @State private var hooks: String?
            @State private var close: CloseConfirmation?
            @State private var logout: AgentLogoutConfirmation?

            var body: some View {
                VStack {
                    Button("Close running tab") {
                        close = .init(target: .remoteWindow(terminal, hostId: "host", binding: .unavailable), runningProcesses: [.init(paneIndex: 0, name: "codex", isForeground: true)])
                    }.accessibilityIdentifier("close-running")
                    Button("Close last tab") {
                        close = .init(
                            target: .remoteSession(sessionName: "project", hostId: "host", binding: .unavailable, confirmedPaneIDs: [pane.paneId]),
                            runningProcesses: [],
                            closesLastWindow: true
                        )
                    }.accessibilityIdentifier("close-last")
                    AgentRestartMenu(panes: [pane], logoutBeforeResume: true) { request in
                        logout = .init(request: request, confirm: loggedOut)
                    }
                    Button("Error") { error = "Read failed" }.accessibilityIdentifier("error")
                    Button("Hooks") { hooks = "Hooks refreshed" }.accessibilityIdentifier("hooks")
                }
                .padding()
                .modifier(AlertsModifier(attachError: $error, hookTrustMessage: $hooks, closeConfirmation: $close, logoutConfirmation: $logout, onPerformClose: { _ in closed() }))
            }
        }

        private func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(condition(), "The expected alert did not appear or dismiss")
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

        private func press(_ text: String, in object: NSObject, attribute: String = "accessibilityIdentifier") async throws {
            try await wait { element(text, in: object, attribute: attribute) != nil }
            let object = try #require(element(text, in: object, attribute: attribute))
            if let button = (object as? NSButtonCell)?.controlView as? NSButton {
                button.performClick(nil)
            } else {
                let selector = NSSelectorFromString("accessibilityPerformPress")
                let implementation = try #require(object.method(for: selector))
                let action = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
                _ = action(object, selector)
            }
        }
    }
#endif
