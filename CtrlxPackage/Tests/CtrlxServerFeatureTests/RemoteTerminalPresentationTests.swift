import AppKit
import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxServerFeature

@MainActor @Suite(.serialized)
struct RemoteTerminalPresentationTests {
    @Test("Chat toggles cannot expose or focus an uninitialized remote terminal")
    func bootstrapStaysHidden() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
        } operation: {
            _ = NSApplication.shared
            let encryption = try await E2EEService()
            let connection = ViewerConnection(pairedDevice: .init(
                id: "isolated", hostName: "Test", username: "test",
                partnerPublicKey: encryption.publicKey.base64EncodedString(), partnerPublicKeyId: encryption.keyId
            ), e2eeService: encryption)
            let settings = AppSettings()
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 800, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            @MainActor
            func root(visible: Bool) -> some View {
                RemoteTerminalContainerView(paneId: "%1", hostName: "Test", connection: connection, settings: settings, showStatusBar: false)
                    .environment(\.agentChatTerminalVisible, visible)
            }
            let host = NSHostingView(rootView: root(visible: true))
            window.contentView = host
            defer { window.contentView = nil
                window.close()
            }
            for visible in [true, false, true, false, true] {
                host.rootView = root(visible: visible)
                host.layoutSubtreeIfNeeded()
                await Task.megaYield()
                let terminal = try #require(findTerminal(in: host))
                #expect(terminal.isHidden)
                #expect(window.firstResponder !== terminal.terminalView)
            }
        }
    }

    private func findTerminal(in view: NSView) -> InteractiveTerminalView? {
        if let terminal = view as? InteractiveTerminalView {
            return terminal
        }
        return view.subviews.lazy.compactMap { findTerminal(in: $0) }.first
    }
}
