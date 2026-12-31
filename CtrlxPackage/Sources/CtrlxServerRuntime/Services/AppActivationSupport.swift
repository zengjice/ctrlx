#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import AppKit

    /// Activates the app and forces all visible normal-level windows to the front.
    /// SwiftUI's openWindow/openSettings defer window creation, so we schedule a
    /// delayed force-front to catch windows after they appear.
    @MainActor
    package func bringCtrlxAppToFront() {
        NSApp?.activate()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            NSApp?.activate()
            for window in NSApp?.windows ?? [] where window.isVisible && window.level == .normal {
                window.orderFrontRegardless()
            }
        }
    }
#endif
