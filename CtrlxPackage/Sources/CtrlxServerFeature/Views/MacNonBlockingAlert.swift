#if os(macOS)
    import AppKit
    import CtrlxCommon
    import SwiftUI

    /// Presents macOS alerts without ever calling blocking `NSAlert.runModal()`.
    /// Uses `beginSheetModal(for:)` when a normal visible window is available, or
    /// a lightweight non-blocking floating `NSPanel` when triggered from the menu bar
    /// with no open workspace window.
    @MainActor
    public enum MacNonBlockingAlert {
        public static func present(
            title: String,
            message: String,
            style: NSAlert.Style = .informational,
            primaryButton: String = "OK",
            secondaryButton: String? = nil
        ) async -> Bool {
            if let hostWindow = preferredHostWindow() {
                return await withCheckedContinuation { continuation in
                    let alert = NSAlert()
                    alert.messageText = title
                    alert.informativeText = message
                    alert.alertStyle = style
                    alert.addButton(withTitle: primaryButton)
                    if let secondaryButton {
                        alert.addButton(withTitle: secondaryButton)
                    }
                    alert.beginSheetModal(for: hostWindow) { response in
                        continuation.resume(returning: response == .alertFirstButtonReturn)
                    }
                }
            }
            return await presentFloatingPanel(
                title: title,
                message: message,
                style: style,
                primaryButton: primaryButton,
                secondaryButton: secondaryButton
            )
        }

        private static func preferredHostWindow() -> NSWindow? {
            if let key = NSApp.keyWindow, key.isVisible, !key.isSheet, key.level == .normal {
                return key
            }
            if let main = NSApp.mainWindow, main.isVisible, !main.isSheet, main.level == .normal {
                return main
            }
            return NSApp.windows.first { $0.isVisible && !$0.isSheet && $0.level == .normal }
        }

        static func presentFloatingPanel(
            title: String,
            message: String,
            style: NSAlert.Style,
            primaryButton: String,
            secondaryButton: String?,
            activatesApp: Bool = true,
            onPanelPresented: ((NSPanel, @escaping @MainActor (Bool) -> Void) -> Void)? = nil
        ) async -> Bool {
            await withCheckedContinuation { continuation in
                var resolved = false
                var activePanel: NSPanel? = NSPanel(
                    contentRect: NSRect(x: 0, y: 0, width: 380, height: 180),
                    styleMask: [.titled, .closable, .fullSizeContentView],
                    backing: .buffered,
                    defer: false
                )
                guard let panel = activePanel else {
                    continuation.resume(returning: false)
                    return
                }
                panel.isFloatingPanel = true
                panel.level = .floating
                panel.titleVisibility = .hidden
                panel.titlebarAppearsTransparent = true
                panel.isReleasedWhenClosed = false

                var closeDelegate: PanelCloseDelegate?

                @MainActor
                func finish(_ accepted: Bool) {
                    guard !resolved else { return }
                    resolved = true
                    let closingPanel = activePanel
                    activePanel = nil
                    let retainedDelegate = closeDelegate
                    closeDelegate = nil
                    _ = retainedDelegate
                    closingPanel?.delegate = nil
                    closingPanel?.contentViewController = nil
                    closingPanel?.orderOut(nil)
                    closingPanel?.close()
                    continuation.resume(returning: accepted)
                }

                let delegate = PanelCloseDelegate {
                    finish(false)
                }
                closeDelegate = delegate
                panel.delegate = delegate

                let content = NonBlockingAlertContent(
                    title: title,
                    message: message,
                    isWarning: style == .warning || style == .critical,
                    primaryButton: primaryButton,
                    secondaryButton: secondaryButton,
                    onFinish: finish
                )
                let hosting = NSHostingController(rootView: content)
                panel.contentViewController = hosting
                panel.setContentSize(hosting.sizeThatFits(in: NSSize(width: 380, height: 420)))
                panel.center()
                if activatesApp {
                    NSApp.activate()
                    panel.makeKeyAndOrderFront(nil)
                } else {
                    panel.orderBack(nil)
                }
                onPanelPresented?(panel, finish)
            }
        }
    }

    @MainActor
    final private class PanelCloseDelegate: NSObject, NSWindowDelegate {
        private let onClose: @MainActor () -> Void

        init(onClose: @escaping @MainActor () -> Void) {
            self.onClose = onClose
        }

        func windowWillClose(_: Notification) {
            onClose()
        }
    }

    private struct NonBlockingAlertContent: View {
        let title: String
        let message: String
        let isWarning: Bool
        let primaryButton: String
        let secondaryButton: String?
        let onFinish: @MainActor (Bool) -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 10) {
                    (isWarning ? Symbols.exclamationmarkTriangle.image : Symbols.infoCircle.image)
                        .font(.title2)
                        .foregroundStyle(isWarning ? Color.orange : Color.accentColor)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(title)
                            .font(.headline)
                        Text(message)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack {
                    Spacer()
                    if let secondaryButton {
                        Button(secondaryButton) { onFinish(false) }
                            .keyboardShortcut(.cancelAction)
                    }
                    Button(primaryButton) { onFinish(true) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 380)
        }
    }
#endif
