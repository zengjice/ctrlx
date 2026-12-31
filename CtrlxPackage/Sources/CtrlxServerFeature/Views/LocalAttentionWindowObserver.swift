#if os(macOS)
    import CtrlxServerCore
    import AppKit
    import CoreGraphics
    import CtrlxCommon
    import Dependencies
    import SwiftUI

    /// Point-in-time focus and visibility snapshot of the `NSWindow` hosting a pane
    /// or chat surface on macOS.
    struct LocalAttentionWindowSnapshot: Equatable, Sendable {
        let isAttachedToWindow: Bool
        let isKeyWindow: Bool
        let isVisible: Bool
        let isMiniaturized: Bool
        let isOnActiveSpace: Bool
        let isOccluded: Bool
        let isViewHidden: Bool
        let screenNumber: CGDirectDisplayID?

        static let inactive = Self(
            isAttachedToWindow: false,
            isKeyWindow: false,
            isVisible: false,
            isMiniaturized: false,
            isOnActiveSpace: false,
            isOccluded: true,
            isViewHidden: true,
            screenNumber: nil
        )

        var isActivelyFocusedAndVisible: Bool {
            isAttachedToWindow
                && isKeyWindow
                && isVisible
                && !isMiniaturized
                && isOnActiveSpace
                && !isOccluded
                && !isViewHidden
        }

        @MainActor
        static func capture(window: NSWindow?, isViewHidden: Bool) -> Self {
            guard let window else { return .inactive }
            let screenID = (window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                .map { CGDirectDisplayID($0.uint32Value) }
            return Self(
                isAttachedToWindow: true,
                isKeyWindow: window.isKeyWindow,
                isVisible: window.isVisible,
                isMiniaturized: window.isMiniaturized,
                isOnActiveSpace: window.isOnActiveSpace,
                isOccluded: !window.occlusionState.contains(.visible),
                isViewHidden: isViewHidden,
                screenNumber: screenID
            )
        }
    }

    /// Passive `NSViewRepresentable` anchor that tracks whether its hosting `NSWindow`
    /// is key, visible, un-miniaturized, on the active Space, and unoccluded.
    struct LocalAttentionWindowObserver: NSViewRepresentable {
        /// Called synchronously (for non-SwiftUI bookkeeping like `MirrorWindowManager`
        /// registration) so focus/minimization transitions take effect without a 1-frame race.
        var onImmediate: (@MainActor (LocalAttentionWindowSnapshot) -> Void)?
        /// Called asynchronously on `@MainActor` so SwiftUI `@State` updates never mutate
        /// during view layout/mount passes.
        var onChange: @MainActor (LocalAttentionWindowSnapshot) -> Void

        func makeNSView(context: Context) -> Anchor {
            let anchor = Anchor()
            anchor.onImmediate = onImmediate
            anchor.onChange = onChange
            return anchor
        }

        func updateNSView(_ view: Anchor, context: Context) {
            view.onImmediate = onImmediate
            view.onChange = onChange
        }

        static func dismantleNSView(_ view: Anchor, coordinator: ()) {
            view.stop()
        }

        @MainActor
        final class Anchor: NSView {
            var onImmediate: (@MainActor (LocalAttentionWindowSnapshot) -> Void)?
            var onChange: (@MainActor (LocalAttentionWindowSnapshot) -> Void)?
            private var updateTask: Task<Void, Never>?
            nonisolated(unsafe) private weak var workspaceCenter: NotificationCenter?

            override func hitTest(_ point: NSPoint) -> NSView? {
                nil
            }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                removeWindowObservers()
                if let window {
                    let windowNotifications: [Notification.Name] = [
                        NSWindow.didBecomeKeyNotification,
                        NSWindow.didResignKeyNotification,
                        NSWindow.didMiniaturizeNotification,
                        NSWindow.didDeminiaturizeNotification,
                        NSWindow.didChangeOcclusionStateNotification,
                        NSWindow.didChangeScreenNotification,
                        NSWindow.willCloseNotification,
                    ]
                    for name in windowNotifications {
                        NotificationCenter.default.addObserver(self, selector: #selector(handleWindowNotification(_:)), name: name, object: window)
                    }
                    let workspace = NSWorkspace.shared.notificationCenter
                    workspaceCenter = workspace
                    workspace.addObserver(
                        self,
                        selector: #selector(handleSpaceChange),
                        name: NSWorkspace.activeSpaceDidChangeNotification,
                        object: nil
                    )
                }
                report(closing: false)
            }

            override func viewDidHide() {
                super.viewDidHide()
                report(closing: false)
            }

            override func viewDidUnhide() {
                super.viewDidUnhide()
                report(closing: false)
            }

            @objc
            private func handleWindowNotification(_ notification: Notification) {
                report(closing: notification.name == NSWindow.willCloseNotification)
            }

            @objc
            private func handleSpaceChange() {
                report(closing: false)
            }

            private func report(closing: Bool) {
                let snapshot = closing
                    ? .inactive
                    : LocalAttentionWindowSnapshot.capture(window: window, isViewHidden: isHiddenOrHasHiddenAncestor)
                onImmediate?(snapshot)
                updateTask?.cancel()
                updateTask = Task { @MainActor [weak self] in
                    guard !Task.isCancelled, let self else { return }
                    self.onChange?(snapshot)
                }
            }

            private func removeWindowObservers() {
                NotificationCenter.default.removeObserver(self)
                workspaceCenter?.removeObserver(self)
                workspaceCenter = nil
            }

            func stop() {
                removeWindowObservers()
                updateTask?.cancel()
                updateTask = nil
                onImmediate = nil
                onChange = nil
            }

            deinit {
                NotificationCenter.default.removeObserver(self)
                workspaceCenter?.removeObserver(self)
            }
        }
    }

    /// Injects macOS window-focus and console-presence checks into `AgentReplyReadModifier`
    /// so Mac Agent Chat and Orbie panels do not auto-acknowledge completions while locked,
    /// asleep, idle, minimized, off-Space, occluded, or unfocused.
    private struct MacAgentReplyReadWindowGateModifier: ViewModifier {
        @Dependency(LocalUserPresenceClient.self) private var userPresence
        @State private var isAppActive = NSApp?.isActive == true
        @State private var windowSnapshot = LocalAttentionWindowSnapshot.inactive

        func body(content: Content) -> some View {
            let screenNumber = windowSnapshot.screenNumber
            let presence = userPresence
            content
                .environment(
                    \.agentReplyReadGate,
                    AgentReplyReadGate(
                        isWindowActive: isAppActive && windowSnapshot.isActivelyFocusedAndVisible,
                        isUserPresent: { presence.isUserPresent(screenNumber: screenNumber) },
                        presenceRecoveryEvents: { presence.presenceRecoveryEvents() }
                    )
                )
                .background {
                    LocalAttentionWindowObserver { snapshot in
                        if windowSnapshot != snapshot {
                            windowSnapshot = snapshot
                        }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    isAppActive = true
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    isAppActive = false
                }
        }
    }

    extension View {
        func macAgentReplyReadWindowGate() -> some View {
            modifier(MacAgentReplyReadWindowGateModifier())
        }
    }
#endif
