#if os(macOS)
    import AppKit
    import ObjectiveC.runtime

    /// Prevents AppKit's `NSMenu.performKeyEquivalent(with:)` from matching `.keyDown`
    /// events that have no keycap character against shortcut-less menu items (`keyEquivalent == ""`).
    ///
    /// SwiftUI registers shortcut-less menu items (starting with `CtrlX -> About CtrlX`)
    /// with `keyEquivalent = ""` and `keyEquivalentModifierMask = []`. When AppKit routes
    /// a `.keyDown` whose `charactersIgnoringModifiers` is empty (such as `Fn`/function,
    /// Caps Lock, dead-key, or IME events) through `NSApp.mainMenu.performKeyEquivalent(with:)`,
    /// the empty string can match the first enabled shortcut-less item and open About CtrlX.
    @MainActor
    public enum MenuKeyEquivalentGuard {
        private static var isInstalled = false

        public nonisolated static func shouldIgnoreKeyEquivalent(_ event: NSEvent) -> Bool {
            guard event.type == .keyDown else { return false }
            return (event.charactersIgnoringModifiers ?? "").isEmpty
        }

        public static func install() {
            guard !isInstalled else { return }
            let selector = #selector(NSMenu.performKeyEquivalent(with:))
            guard let method = class_getInstanceMethod(NSMenu.self, selector) else { return }
            typealias PerformKeyEquivalentIMP = @convention(c) (AnyObject, Selector, NSEvent?) -> ObjCBool
            let original = unsafeBitCast(method_getImplementation(method), to: PerformKeyEquivalentIMP.self)
            let block: @convention(block) (AnyObject, NSEvent?) -> ObjCBool = { target, event in
                if let event, shouldIgnoreKeyEquivalent(event) {
                    return ObjCBool(false)
                }
                return original(target, selector, event)
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
            isInstalled = true
        }
    }
#endif
