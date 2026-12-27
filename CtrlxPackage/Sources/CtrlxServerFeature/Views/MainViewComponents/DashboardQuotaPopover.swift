import AppKit
import SwiftUI

/// Semitransient presentation lets a single click switch accounts in the same
/// toolbar. SwiftUI's transient popover consumes that click while dismissing.
struct DashboardQuotaPopover<Content: View>: NSViewRepresentable {
    @Binding var width: CGFloat
    @Binding var isPresented: Bool
    var anchorRect: CGRect?
    @ViewBuilder var content: () -> Content

    func makeNSView(context: Context) -> Anchor {
        Anchor()
    }

    func updateNSView(_ view: Anchor, context: Context) {
        view.widthChanged = { newWidth in
            if width != newWidth {
                width = newWidth
            }
        }
        view.dismissed = {
            if isPresented {
                isPresented = false
            }
        }
        let colorScheme = context.environment.colorScheme
        let reduceMotion = context.environment.accessibilityReduceMotion
        view.update(presented: isPresented, anchorRect: anchorRect, animates: !reduceMotion) {
            AnyView(content().environment(\.colorScheme, colorScheme))
        }
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        view.stop()
    }

    final class Anchor: NSView, NSPopoverDelegate {
        var widthChanged: ((CGFloat) -> Void)?
        var dismissed: (() -> Void)?
        private var observation: Task<Void, Never>?
        private var monitor: Any?
        private var lastReportedWidth: CGFloat?
        private let popover = NSPopover()
        private let host = NSHostingController(rootView: AnyView(EmptyView()))

        override init(frame: NSRect) {
            super.init(frame: frame)
            popover.behavior = .semitransient
            popover.animates = true
            popover.contentViewController = host
            popover.delegate = self
        }

        required init?(coder: NSCoder) {
            nil
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observation?.cancel()
            guard window != nil else { stop()
                return
            }
            observation = Task { @MainActor [weak self] in
                self?.reportWidthIfChanged(self?.window?.frame.width ?? 0)
                // Do not retain the owning window across the suspension point.
                for await notification in NotificationCenter.default.notifications(named: NSWindow.didResizeNotification) {
                    guard !Task.isCancelled, let self else { return }
                    if let window = self.window, notification.object as? NSWindow === window {
                        self.reportWidthIfChanged(window.frame.width)
                    }
                }
            }
        }

        func reportWidthIfChanged(_ newWidth: CGFloat) {
            guard lastReportedWidth != newWidth else { return }
            lastReportedWidth = newWidth
            widthChanged?(newWidth)
        }

        func update(presented: Bool, anchorRect: CGRect? = nil, animates: Bool = true, content: () -> AnyView) {
            popover.animates = animates
            guard presented else {
                if popover.isShown {
                    popover.close()
                }
                return
            }
            host.rootView = content()
            let resolvedRect = anchorRect.flatMap { rect in
                rect.width > 0 && rect.height > 0 ? bounds.intersection(rect) : nil
            }
            let targetRect = (resolvedRect?.isEmpty == false ? resolvedRect : nil) ?? bounds
            if popover.isShown {
                if popover.positioningRect != targetRect {
                    popover.positioningRect = targetRect
                }
                return
            }
            guard window != nil else { return }
            popover.show(relativeTo: targetRect, of: self, preferredEdge: .minY)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
                let consumed = MainActor.assumeIsolated {
                    guard let self, self.popover.isShown else { return false }
                    if event.type == .keyDown {
                        if event.keyCode == 53 {
                            self.popover.close()
                            return true
                        }
                    } else if event.window === self.window, !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                        self.popover.close()
                    }
                    return false
                }
                return consumed ? nil : event
            }
        }

        func popoverDidClose(_ notification: Notification) {
            removeMonitor()
            // Delegate callbacks may occur during a SwiftUI update.
            Task { @MainActor [weak self] in
                guard let self, !popover.isShown else { return }
                dismissed?()
            }
        }

        func stop() {
            observation?.cancel()
            observation = nil
            dismissed = nil
            lastReportedWidth = nil
            if popover.isShown {
                popover.close()
            }
            removeMonitor()
        }

        private func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            monitor = nil
        }
    }
}
