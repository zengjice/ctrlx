#if os(macOS)
    import AppKit
    import SwiftUI

    /// Native AppKit drag surface for custom window headers and floating utility panels.
    /// Hands single-click drags directly to `NSWindow.performDrag(with:)` (WindowServer
    /// out-of-process drag) instead of SwiftUI `WindowDragGesture`. When
    /// `allowsDoubleClickMaximize` is enabled, double-clicking empty header space toggles
    /// desktop maximize (`visibleFrame`) and restores the previous frame cleanly.
    public struct FloatingPanelDragArea: NSViewRepresentable {
        @MainActor private static let savedFrames = NSMapTable<NSWindow, NSValue>.weakToStrongObjects()

        public let allowsDoubleClickMaximize: Bool

        public init(allowsDoubleClickMaximize: Bool = false) {
            self.allowsDoubleClickMaximize = allowsDoubleClickMaximize
        }

        public func makeNSView(context _: Context) -> DragNSView {
            let view = DragNSView()
            view.allowsDoubleClickMaximize = allowsDoubleClickMaximize
            return view
        }

        public func updateNSView(_ view: DragNSView, context _: Context) {
            view.allowsDoubleClickMaximize = allowsDoubleClickMaximize
        }

        @MainActor
        public static func toggleMaximize(
            for window: NSWindow,
            targetVisibleFrame: NSRect? = nil,
            animate: Bool = true
        ) {
            guard !window.styleMask.contains(.fullScreen), window.styleMask.contains(.resizable) else {
                return
            }
            guard let visibleFrame = targetVisibleFrame ?? window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame,
                  visibleFrame.width > 0, visibleFrame.height > 0 else {
                window.zoom(nil)
                return
            }
            let current = window.frame
            if framesApproximatelyEqual(current, visibleFrame) {
                if let saved = savedFrames.object(forKey: window)?.rectValue,
                   !framesApproximatelyEqual(saved, visibleFrame) {
                    savedFrames.removeObject(forKey: window)
                    window.setFrame(clamped(saved, within: visibleFrame), display: true, animate: animate)
                } else {
                    window.zoom(nil)
                }
            } else {
                savedFrames.setObject(NSValue(rect: current), forKey: window)
                window.setFrame(visibleFrame, display: true, animate: animate)
            }
        }

        private static func framesApproximatelyEqual(_ lhs: NSRect, _ rhs: NSRect, tolerance: CGFloat = 2) -> Bool {
            abs(lhs.minX - rhs.minX) <= tolerance
                && abs(lhs.minY - rhs.minY) <= tolerance
                && abs(lhs.width - rhs.width) <= tolerance
                && abs(lhs.height - rhs.height) <= tolerance
        }

        private static func clamped(_ frame: NSRect, within visibleFrame: NSRect) -> NSRect {
            let width = min(frame.width, visibleFrame.width)
            let height = min(frame.height, visibleFrame.height)
            let x = min(max(frame.minX, visibleFrame.minX), visibleFrame.maxX - width)
            let y = min(max(frame.minY, visibleFrame.minY), visibleFrame.maxY - height)
            return NSRect(x: x, y: y, width: width, height: height)
        }

        final public class DragNSView: NSView {
            public var allowsDoubleClickMaximize = false
            private var pendingDragEvent: NSEvent?

            public override var mouseDownCanMoveWindow: Bool {
                true
            }

            public override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
                true
            }

            public override func mouseDown(with event: NSEvent) {
                guard let window else {
                    super.mouseDown(with: event)
                    return
                }
                if allowsDoubleClickMaximize {
                    if event.clickCount == 2 {
                        pendingDragEvent = nil
                        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                        FloatingPanelDragArea.toggleMaximize(for: window, animate: !reduceMotion)
                        return
                    }
                    // Defer performDrag until mouseDragged so click 1 never enters
                    // WindowServer's drag loop and swallows click 2 of a double-click.
                    pendingDragEvent = event
                    return
                }
                window.performDrag(with: event)
            }

            public override func mouseDragged(with event: NSEvent) {
                guard allowsDoubleClickMaximize, let window, let startEvent = pendingDragEvent else {
                    super.mouseDragged(with: event)
                    return
                }
                pendingDragEvent = nil
                window.performDrag(with: startEvent)
            }

            public override func mouseUp(with event: NSEvent) {
                pendingDragEvent = nil
                super.mouseUp(with: event)
            }
        }
    }
#endif
