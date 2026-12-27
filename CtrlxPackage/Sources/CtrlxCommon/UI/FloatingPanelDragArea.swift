#if os(macOS)
    import AppKit
    import SwiftUI

    /// Native AppKit drag surface for floating utility panel headers.
    /// Hands `mouseDown` directly to `NSWindow.performDrag(with:)` (WindowServer
    /// out-of-process drag) instead of SwiftUI `WindowDragGesture`.
    public struct FloatingPanelDragArea: NSViewRepresentable {
        public init() { }

        public func makeNSView(context _: Context) -> DragNSView {
            DragNSView()
        }

        public func updateNSView(_: DragNSView, context _: Context) { }

        final public class DragNSView: NSView {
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
                window.performDrag(with: event)
            }
        }
    }
#endif
