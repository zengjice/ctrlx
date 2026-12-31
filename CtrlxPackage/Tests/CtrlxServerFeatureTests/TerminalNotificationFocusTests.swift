@testable import CtrlxCore
import AppKit
import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import Dependencies
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor @Suite(.serialized)
struct TerminalNotificationFocusTests {
    @Test("A notification selects its split terminal before window activation", arguments: [nil, "office"] as [String?], [false, true])
    func focusBeforeActivation(hostID: String?, targetOnRight: Bool) async {
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
        } operation: {
            _ = NSApplication.shared
            let window = ActivationWindow(contentRect: .init(x: -10_000, y: -10_000, width: 800, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let router = TerminalQuickActionRouter()
            let left = InteractiveTerminalView(frame: .init(x: 0, y: 0, width: 400, height: 400))
            let right = InteractiveTerminalView(frame: .init(x: 400, y: 0, width: 400, height: 400))
            let terminals = [left, right]
            let endpoints = ["%1", "%2"].map { paneID in
                TerminalQuickActionEndpoint(hostID: hostID, paneID: paneID, isVisible: { true }, enqueue: { _ in
                    Issue.record("Notification focus must not send input")
                })
            }
            defer {
                for terminal in terminals {
                    terminal.stopQuestionChecks()
                    terminal.onBecomeFirstResponder = nil
                    terminal.removeFromSuperview()
                }
                window.close()
            }
            for (terminal, endpoint) in zip(terminals, endpoints) {
                terminal.autoFocusEnabled = false
                terminal.onBecomeFirstResponder = { router.focus(endpoint) }
                window.contentView?.addSubview(terminal)
            }
            let targetIndex = targetOnRight ? 1 : 0
            let previousIndex = 1 - targetIndex
            #expect(terminals[previousIndex].focusTerminal(source: .mouse))
            #expect(!window.isKeyWindow)
            router.requestFocus(hostID: hostID, paneID: endpoints[targetIndex].paneID)
            for (terminal, endpoint) in zip(terminals, endpoints) {
                router.applyRequestedFocus(to: terminal, hostID: hostID, paneID: endpoint.paneID, autoFocus: true)
            }
            await Task.megaYield()
            #expect(window.firstResponder === terminals[targetIndex].terminalView)
            #expect(router.active === endpoints[targetIndex])
            #expect(router.requestedFocus == nil)

            // Notification navigation precedes the coordinator's delayed native-window activation.
            window.activated = true
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            await Task.megaYield()
            #expect(window.firstResponder === terminals[targetIndex].terminalView)
            #expect(router.active === endpoints[targetIndex])

            // Another notification also works while the window is already key.
            router.requestFocus(hostID: hostID, paneID: endpoints[previousIndex].paneID)
            router.applyRequestedFocus(to: terminals[previousIndex], hostID: hostID, paneID: endpoints[previousIndex].paneID, autoFocus: true)
            await Task.megaYield()
            #expect(window.firstResponder === terminals[previousIndex].terminalView)
            #expect(router.active === endpoints[previousIndex])
            #expect(router.requestedFocus == nil)

            // Subsequent user clicks still choose the other visible terminal.
            #expect(terminals[targetIndex].focusTerminal(source: .mouse))
            await Task.megaYield()
            #expect(router.active === endpoints[targetIndex])
        }
    }

    @MainActor
    final private class ActivationWindow: NSWindow {
        var activated = false
        override var isKeyWindow: Bool {
            activated
        }
    }
}
