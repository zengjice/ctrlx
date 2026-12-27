import AppKit
import SwiftUI

/// Shared native configuration for floating Mac utility panels (Notes, Archived Agents).
/// Uses a hidden-titlebar titled panel (`[.titled, .fullSizeContentView, .nonactivatingPanel, .resizable]`)
/// with an opaque window surface so macOS WindowServer provides hardware rounded corners,
/// native rectangular shadows, and out-of-process `performDrag(with:)` without transparent
/// alpha-shadow recalculation or `NSHostingView` sizing thrash.
enum FloatingUtilityPanelStyle {
    static let styleMask: NSWindow.StyleMask = [.titled, .fullSizeContentView, .nonactivatingPanel, .resizable]

    @MainActor
    static func configure(_ panel: NSPanel, parent: NSWindow, accessibilityIdentifier: String) {
        panel.isReleasedWhenClosed = false
        panel.isMovable = true
        panel.isMovableByWindowBackground = false
        panel.hasShadow = true
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.appearance = parent.effectiveAppearance
        panel.setAccessibilityIdentifier(accessibilityIdentifier)
        if panel.styleMask.contains(.titled) {
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.titlebarSeparatorStyle = .none
            panel.standardWindowButton(.closeButton)?.isHidden = true
            panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
            panel.standardWindowButton(.zoomButton)?.isHidden = true
            panel.isOpaque = true
            panel.backgroundColor = .windowBackgroundColor
        } else {
            panel.isOpaque = false
            panel.backgroundColor = .clear
        }
    }

    @MainActor
    static func makeHostingView<Content: View>(rootView: Content) -> NSHostingView<Content> {
        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        return hosting
    }
}
