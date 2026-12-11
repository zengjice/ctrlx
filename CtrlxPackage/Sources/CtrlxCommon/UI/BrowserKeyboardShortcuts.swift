#if os(macOS)
    import AppKit
    import SwiftUI

    public enum BrowserKeyboardShortcut: CaseIterable, Equatable, Sendable {
        case reload
        case focusAddress
        case back
        case forward

        @MainActor
        public static func reload(in window: NSWindow) -> Bool {
            func reload(in view: NSView) -> Bool {
                if let anchor = view as? BrowserKeyboardShortcutView, anchor.handle(.reload) {
                    return true
                }
                return view.subviews.contains { reload(in: $0) }
            }
            return window.contentView.map { reload(in: $0) } ?? false
        }

        private var action: MacShortcutAction {
            switch self {
            case .reload: .refresh
            case .focusAddress: .browserAddress
            case .back: .browserBack
            case .forward: .browserForward
            }
        }

        @MainActor
        static func matching(_ event: NSEvent, settings: MacKeyboardShortcuts? = nil) -> Self? {
            guard settings?.isRecording != true else { return nil }
            return allCases.first { shortcut in
                let binding = if let settings {
                    settings.binding(for: shortcut.action)
                } else {
                    shortcut.action.defaultBinding
                }
                return binding?.matches(event) == true
            }
        }
    }

    private struct BrowserKeyboardActiveKey: EnvironmentKey {
        static let defaultValue = true
    }

    public extension EnvironmentValues {
        var browserKeyboardActive: Bool {
            get { self[BrowserKeyboardActiveKey.self] }
            set { self[BrowserKeyboardActiveKey.self] = newValue }
        }
    }

    public extension View {
        func browserKeyboardShortcuts(isEnabled: Bool, perform: @escaping @MainActor (BrowserKeyboardShortcut) -> Void) -> some View {
            modifier(BrowserKeyboardShortcuts(isEnabled: isEnabled, perform: perform))
        }
    }

    private struct BrowserKeyboardShortcuts: ViewModifier {
        let isEnabled: Bool
        let perform: @MainActor (BrowserKeyboardShortcut) -> Void
        @Environment(\.browserKeyboardActive) private var isActive
        @Environment(\.macKeyboardShortcuts) private var settings

        func body(content: Content) -> some View {
            content.background(BrowserKeyboardAnchor(isActive: isActive, isEnabled: isEnabled, settings: settings, perform: perform))
        }
    }

    private struct BrowserKeyboardAnchor: NSViewRepresentable {
        let isActive: Bool
        let isEnabled: Bool
        let settings: MacKeyboardShortcuts?
        let perform: @MainActor (BrowserKeyboardShortcut) -> Void

        func makeNSView(context: Context) -> BrowserKeyboardShortcutView {
            BrowserKeyboardShortcutView()
        }

        func updateNSView(_ view: BrowserKeyboardShortcutView, context: Context) {
            view.isActive = isActive
            view.isEnabled = isEnabled
            view.settings = settings
            view.perform = perform
        }

        static func dismantleNSView(_ view: BrowserKeyboardShortcutView, coordinator: ()) {
            view.stop()
        }
    }

    /// Intercept before the native page or the global Refresh Sessions menu.
    /// The workbench supplies the focused split; no first-responder changes are needed.
    @MainActor
    final class BrowserKeyboardShortcutView: NSView {
        var isActive = true
        var isEnabled = true
        var settings: MacKeyboardShortcuts?
        var perform: @MainActor (BrowserKeyboardShortcut) -> Void = { _ in }
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return handle(event)
            }
        }

        func handle(_ event: NSEvent) -> NSEvent? {
            guard
                event.window === window,
                let shortcut = BrowserKeyboardShortcut.matching(event, settings: settings) else { return event }
            return handle(shortcut) ? nil : event
        }

        func handle(_ shortcut: BrowserKeyboardShortcut) -> Bool {
            guard
                let window, window.isKeyWindow, window.attachedSheet == nil,
                !isHiddenOrHasHiddenAncestor, isActive else { return false }
            if isEnabled {
                perform(shortcut)
                if shortcut == .focusAddress, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
                    editor.selectAll(nil)
                }
            }
            return true
        }

        func stop() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            monitor = nil
        }
    }
#endif
