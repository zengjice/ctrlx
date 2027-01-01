#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import AppKit
    import CtrlxCommon
    import CtrlxNetworking
    import Dependencies
    import OSLog
    import SwiftTerm

    // MARK: - Focus Border Overlay

    /// Provides a focus highlight when multiple terminal panes share a window.
    final private class FocusBorderView: NSView {
        var showsIndicator = false {
            didSet {
                guard showsIndicator != oldValue else { return }
                needsDisplay = true
            }
        }

        var isFocused = false {
            didSet {
                guard isFocused != oldValue else { return }
                needsDisplay = true
            }
        }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func draw(_ dirtyRect: NSRect) {
            guard showsIndicator, isFocused else { return }

            let borderColor = NSColor.controlAccentColor.withAlphaComponent(0.6)
            borderColor.setStroke()

            let borderPath = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
            borderPath.lineWidth = 2
            borderPath.stroke()
        }
    }

    // MARK: - Scroll Event Overlay

    struct TerminalLinkGestureState {
        private(set) var didDrag = false

        /// Starts a new click sequence. A click count above one means a
        /// previously staged single-click action belongs to this same sequence
        /// and must be cancelled.
        mutating func mouseDown(clickCount: Int) -> Bool {
            didDrag = false
            return clickCount > 1
        }

        mutating func mouseDragged() {
            didDrag = true
        }

        /// Returns whether this completed gesture can stage a link activation,
        /// then resets the drag state for every mouse-up return path.
        mutating func mouseUp(clickCount: Int) -> Bool {
            defer { didDrag = false }
            return clickCount == 1 && !didDrag
        }
    }

    /// Maps Control shortcuts before SwiftTerm's text-input machinery sees
    /// them. CtrlX is a tmux input proxy, so these are logical terminal keys,
    /// not text for AppKit to interpret (for example, Ctrl+T as `transpose:`).
    enum TerminalControlKeyMapper {
        static func key(
            charactersIgnoringModifiers: String?,
            keyCode: UInt16,
            modifierFlags: NSEvent.ModifierFlags
        ) -> TmuxKey? {
            let activeModifiers = modifierFlags
                .intersection([.shift, .control, .option, .command])
            guard activeModifiers == .control else { return nil }

            if let character = controlCharacter(from: charactersIgnoringModifiers) {
                return .ctrl(character)
            }

            // Some input methods do not expose a printable
            // `charactersIgnoringModifiers` value for Control shortcuts. Fall
            // back to the hardware key only in that case so normal keyboard
            // layouts still determine the shortcut character.
            guard let character = ansiControlCharacter(for: keyCode) else { return nil }
            return .ctrl(character)
        }

        private static func controlCharacter(from characters: String?) -> Character? {
            guard
                let characters,
                characters.unicodeScalars.count == 1,
                let scalar = characters.unicodeScalars.first
            else { return nil }

            switch scalar.value {
            case 0:
                return " "
            case 1...26:
                return Character(UnicodeScalar(scalar.value + 0x60)!)
            case 0x41...0x5A:
                return Character(String(scalar).lowercased())
            case 0x61...0x7A:
                return Character(scalar)
            case 0x20,
                 0x40,
                 0x5B...0x5F,
                 0x60,
                 0x3F:
                return Character(scalar)
            case 0x36:
                return "^"
            default:
                return nil
            }
        }

        private static func ansiControlCharacter(for keyCode: UInt16) -> Character? {
            switch keyCode {
            case 0: "a"
            case 11: "b"
            case 8: "c"
            case 2: "d"
            case 14: "e"
            case 3: "f"
            case 5: "g"
            case 4: "h"
            case 34: "i"
            case 38: "j"
            case 40: "k"
            case 37: "l"
            case 46: "m"
            case 45: "n"
            case 31: "o"
            case 35: "p"
            case 12: "q"
            case 15: "r"
            case 1: "s"
            case 17: "t"
            case 32: "u"
            case 9: "v"
            case 13: "w"
            case 7: "x"
            case 16: "y"
            case 6: "z"
            case 33: "["
            case 42: "\\"
            case 30: "]"
            case 22: "^"
            case 49: " "
            case 50: "`"
            default: nil
            }
        }
    }

    /// Intercepts events: horizontal scrolls handled here, vertical/mouse forwarded to terminal.
    final private class ScrollEventOverlay: NSView {
        weak var terminalView: TerminalView?
        weak var interactiveView: InteractiveTerminalView?
        var onHorizontalScroll: ((CGFloat) -> Void)?
        var onMouseDown: (() -> Void)?
        var onMouseMoved: ((NSEvent) -> Void)?
        var onMouseExited: (() -> Void)?
        var onCursorUpdate: ((NSEvent) -> Void)?

        private var trackingArea: NSTrackingArea?

        private var scrollAccumulator = TerminalMouseScrollAccumulator()

        func resetScrollGesture() {
            scrollAccumulator.reset()
        }

        /// Last terminal cell that generated a drag SGR sequence.
        /// Used to suppress redundant events when the cursor stays in the same cell.
        private var lastDragPosition: (col: Int, row: Int)?
        private var applicationSelectionOrigin: NSEvent?
        private var mirrorsApplicationSelection = false

        private var linkGesture = TerminalLinkGestureState()
        private var linkOwnsMouseSequence = false
        private var pendingLinkActivationTask: Task<Void, Never>?
        private var pendingContentClickTask: Task<Void, Never>?
        private var contentClickEligible = false
        private let voicePress = MacVoiceInputPress()
        private var voiceOwnsMouseSequence = false
        private enum RightMouseOwner { case menu, terminal, other }
        private var rightMouseOwner = RightMouseOwner.other

        func cancelVoicePress() {
            voicePress.cancel()
        }

        func cancelContentClick() {
            pendingContentClickTask?.cancel()
            pendingContentClickTask = nil
            contentClickEligible = false
        }

        override var acceptsFirstResponder: Bool {
            false
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            bounds.contains(point) ? self : nil
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            // A plain click can also activate its main or detached window.
            guard
                let interactive = interactiveView,
                interactive.onContentClick != nil,
                let event, event.type == .leftMouseDown, canRequestContentFit(for: event) else { return false }
            let point = interactive.convert(event.locationInWindow, from: nil)
            return !interactive.isClickOnInterceptableURL(at: point, allowedSchemes: TerminalURLDetector.defaultAllowedSchemes)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseMoved(with event: NSEvent) {
            // Don't forward motion events when mouse mode is active. SwiftTerm
            // generates motion escape sequences (ESC[<32;col;rowm) that some
            // apps misinterpret as button release events, triggering click actions.
            // Terminal apps primarily need clicks and scrolls, not hover tracking.
            if interactiveView?.shouldReportMouseEvent(event) != true {
                onMouseMoved?(event)
            }
        }

        override func mouseExited(with event: NSEvent) {
            onMouseExited?()
        }

        override func cursorUpdate(with event: NSEvent) {
            onCursorUpdate?(event)
        }

        override func scrollWheel(with event: NSEvent) {
            cancelContentClick()
            voicePress.cancel()
            if
                event.phase.contains(.began) || event.phase.contains(.cancelled)
                || event.momentumPhase.contains(.ended) {
                scrollAccumulator.reset()
            }
            // Synthesize SGR mouse wheel escape sequences
            // and batch them into a single onRawInput call. The Host reuses its
            // existing control connection; batching preserves event order while
            // avoiding one command (or fallback process) per crossed line.
            if
                let interactive = interactiveView,
                interactive.shouldReportScrollEvent(event),
                let tv = terminalView {
                let deltaY = event.scrollingDeltaY
                guard deltaY != 0 else { return }

                let point = tv.convert(event.locationInWindow, from: nil)
                let terminal = tv.getTerminal()
                guard
                    interactive.cellSize.width > 0, interactive.cellSize.height > 0,
                    terminal.cols > 0, terminal.rows > 0 else { return }
                let col = min(max(0, Int(point.x / interactive.cellSize.width)), terminal.cols - 1)
                let row = min(max(0, Int((tv.frame.height - point.y) / interactive.cellSize.height)), terminal.rows - 1)

                // Trackpads report points, including AppKit's native momentum.
                // Compensate for Codex's three-row wheel step; do not amplify
                // motion threefold or add a second momentum implementation.
                // Discrete mouse wheels still send one packet per notch.
                let threshold = event.hasPreciseScrollingDeltas
                    ? max(Double(interactive.cellSize.height), 1) * TerminalMouseScroll.rowsPerEvent(
                        pluginID: interactive.scrollingPluginID,
                        alternateScreen: terminal.isCurrentBufferAlternate
                    )
                    : 1
                let lines = abs(scrollAccumulator.consume(delta: Double(deltaY), pointsPerEvent: threshold))
                guard lines > 0 else { return }

                // Preserve modifiers, including Shift when explicitly captured by the app.
                let flags = event.modifierFlags
                let button = terminal.encodeButton(
                    button: deltaY > 0 ? 4 : 5, release: false,
                    shift: flags.contains(.shift), meta: flags.contains(.option),
                    control: flags.contains(.control)
                )
                // SGR format: ESC [ < Cb ; Cx ; Cy M  (1-indexed coordinates)
                let singleEvent = "\u{1b}[<\(button);\(col + 1);\(row + 1)M"
                let batch = String(repeating: singleEvent, count: lines)
                interactive.onRawInput?(Data(batch.utf8))
                return
            }
            if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) {
                scrollAccumulator.reset()
                onHorizontalScroll?(-event.scrollingDeltaX)
            } else if let interactive = interactiveView, interactive.isFullscreenCodex, let tv = terminalView {
                // SwiftTerm turns alternate-screen local scrolling into arrow
                // keys. Codex treats those as composer history, even when the
                // pointer is over the transcript. Local-only gestures must stay local.
                let threshold = event.hasPreciseScrollingDeltas ? max(Double(interactive.cellSize.height), 1) : 1
                let lines = scrollAccumulator.consume(delta: Double(event.scrollingDeltaY), pointsPerEvent: threshold)
                if lines > 0 {
                    tv.scrollUp(lines: lines)
                } else if lines < 0 {
                    tv.scrollDown(lines: -lines)
                }
            } else {
                scrollAccumulator.reset()
                terminalView?.scrollWheel(with: event)
            }
        }

        private func canRequestContentFit(for event: NSEvent) -> Bool {
            event.clickCount == 1
                && event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty
                && interactiveView?.isEditorActive == false
                && interactiveView?.terminalView.hasMarkedText() == false
        }

        override func mouseDown(with event: NSEvent) {
            cancelContentClick()
            contentClickEligible = canRequestContentFit(for: event)
            voicePress.cancel()
            voiceOwnsMouseSequence = false
            if
                let interactive = interactiveView,
                let router = interactive.voiceInputRouter,
                interactive.isVoiceInputPressCandidate(event) {
                voiceOwnsMouseSequence = true
                onMouseDown?()
                let token = router.token
                var holdID: UUID?
                voicePress.mouseDown(event, begin: { [weak interactive, weak router] in
                    guard
                        let interactive, let router, router.matches(token),
                        router.active === interactive.voiceInputEndpoint,
                        interactive.window?.isKeyWindow == true,
                        interactive.window?.firstResponder === interactive.terminalView,
                        interactive.isVoiceInputPressCandidate(event) else { return false }
                    holdID = router.beginVoiceInputHold()
                    return holdID != nil
                }, finish: { [weak router] cancelled in
                    if let holdID {
                        router?.endVoiceInputHold(holdID, cancelled: cancelled)
                    }
                })
                return
            }
            forwardMouseDown(event)
        }

        private func forwardMouseDown(_ event: NSEvent) {
            lastDragPosition = nil
            applicationSelectionOrigin = nil
            mirrorsApplicationSelection = false
            linkOwnsMouseSequence = false
            if linkGesture.mouseDown(clickCount: event.clickCount) {
                cancelPendingLinkActivation()
            }

            // Own the whole link gesture locally: the app must not open it on
            // mouse-down, and dragging must select text instead of sending
            // motion/release packets for a press the app never received.
            if
                let interactive = interactiveView,
                interactive.shouldReportMouseEvent(event),
                interactive.isClickOnInterceptableURL(
                    at: interactive.convert(event.locationInWindow, from: nil),
                    allowedSchemes: TerminalURLDetector.defaultAllowedSchemes,
                    includePaths: event.modifierFlags.intersection([.shift, .control]).isEmpty
                ) {
                linkOwnsMouseSequence = true
            }
            forwardTerminalMouseEvent(event)
            if
                !linkOwnsMouseSequence,
                let interactive = interactiveView,
                interactive.scrollingPluginID == "antigravity",
                interactive.shouldReportMouseEvent(event),
                event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty {
                applicationSelectionOrigin = event
                if event.clickCount > 1 {
                    forwardTerminalMouseEvent(event, localSelection: true)
                    mirrorsApplicationSelection = true
                }
            }
            onMouseDown?()
        }

        private func forwardTerminalMouseEvent(_ event: NSEvent, localSelection: Bool = false) {
            guard let terminalView else { return }
            let reporting = terminalView.allowMouseReporting
            if linkOwnsMouseSequence || localSelection {
                terminalView.allowMouseReporting = false
            }
            defer { terminalView.allowMouseReporting = reporting }
            switch event.type {
            case .leftMouseDown: terminalView.mouseDown(with: event)
            case .leftMouseDragged: terminalView.mouseDragged(with: event)
            case .leftMouseUp: terminalView.mouseUp(with: event)
            default: break
            }
        }

        private func mirrorApplicationSelection(_ event: NSEvent) {
            guard
                let origin = applicationSelectionOrigin,
                let interactive = interactiveView, interactive.scrollingPluginID == "antigravity",
                interactive.shouldReportMouseEvent(event) else { return }
            if !mirrorsApplicationSelection {
                guard
                    let anchor = NSEvent.mouseEvent(
                        with: .leftMouseDragged, location: origin.locationInWindow,
                        modifierFlags: origin.modifierFlags, timestamp: origin.timestamp,
                        windowNumber: origin.windowNumber, context: nil, eventNumber: origin.eventNumber,
                        clickCount: origin.clickCount, pressure: origin.pressure
                    ) else { return }
                // AGY's composer paints its own selection without copying it.
                // Keep native mouse delivery, and anchor a local copy selection
                // at the original press rather than the first crossed cell.
                forwardTerminalMouseEvent(origin, localSelection: true)
                forwardTerminalMouseEvent(anchor, localSelection: true)
                mirrorsApplicationSelection = true
            }
            forwardTerminalMouseEvent(event, localSelection: true)
        }

        override func mouseDragged(with event: NSEvent) {
            cancelContentClick()
            if voiceOwnsMouseSequence {
                guard let down = voicePress.mouseDragged(event) else { return }
                voiceOwnsMouseSequence = false
                forwardMouseDown(down)
            }
            linkGesture.mouseDragged()
            cancelPendingLinkActivation()
            mirrorApplicationSelection(event)

            // Only synthesize app-owned drags. Shift bypass and disabled reporting
            // must reach SwiftTerm's local selection path, just like down/up.
            // Sending directly also avoids the motion-event filter in
            // send(source:data:) which suppresses SwiftTerm-internal hover tracking.
            if
                !linkOwnsMouseSequence,
                let interactive = interactiveView,
                interactive.shouldReportMouseEvent(event),
                let tv = terminalView {
                let point = tv.convert(event.locationInWindow, from: nil)
                let terminal = tv.getTerminal()
                let col = min(
                    max(0, Int(point.x / interactive.cellSize.width)),
                    terminal.cols - 1
                )
                let row = min(
                    max(0, Int((tv.frame.height - point.y) / interactive.cellSize.height)),
                    terminal.rows - 1
                )
                // Skip if the cursor hasn't moved to a new cell — mouseDragged
                // fires at display refresh rate and each onRawInput spawns a
                // tmux subprocess, so deduplication matters.
                if let last = lastDragPosition, last.col == col, last.row == row {
                    return
                }
                lastDragPosition = (col, row)

                let flags = event.modifierFlags
                let button = terminal.encodeButton(
                    button: event.buttonNumber, release: false,
                    shift: flags.contains(.shift), meta: flags.contains(.option),
                    control: flags.contains(.control)
                ) | 32 // Motion bit, with the same modifiers as press/release.
                let seq = "\u{1b}[<\(button);\(col + 1);\(row + 1)M"
                interactive.onRawInput?(Data(seq.utf8))
                return
            }
            forwardTerminalMouseEvent(event)
        }

        override func mouseUp(with event: NSEvent) {
            if voiceOwnsMouseSequence {
                voiceOwnsMouseSequence = false
                guard let down = voicePress.mouseUp() else { return }
                forwardMouseDown(down)
            }
            let shouldActivateLink = linkGesture.mouseUp(clickCount: event.clickCount)
            defer {
                lastDragPosition = nil
                applicationSelectionOrigin = nil
                mirrorsApplicationSelection = false
                linkOwnsMouseSequence = false
                interactiveView?.scheduleQuestionCheck()
            }

            if shouldActivateLink, let interactive = interactiveView {
                let point = interactive.convert(event.locationInWindow, from: nil)
                if
                    event.modifierFlags.intersection([.shift, .control]).isEmpty,
                    let link = interactive.fileLink(at: point) {
                    let modifiers = event.modifierFlags
                    scheduleLinkActivation(in: interactive) { $0.onOpenPath?(link.path, modifiers) }
                    return
                }
                let allowed = TerminalURLDetector.defaultAllowedSchemes
                if let url = interactive.url(at: point, allowedSchemes: allowed) {
                    let behaviorOverride: BrowserLinkBehavior?
                    if event.modifierFlags.contains(.command) {
                        behaviorOverride = .alwaysInApp
                    } else if event.modifierFlags.contains(.option) {
                        behaviorOverride = .alwaysInDefaultBrowser
                    } else {
                        behaviorOverride = nil
                    }
                    // The first mouse-up of a double or triple click also has
                    // clickCount == 1. Stage the action for the system's own
                    // double-click interval; the next mouse-down cancels it.
                    // This keeps link clicks working without stealing word/row
                    // selection gestures.
                    scheduleLinkActivation(in: interactive) { $0.openURL(url, behaviorOverride: behaviorOverride) }
                    return
                }
            }

            // Mouse tracking keeps the complete press/release. AGY's mirrored
            // local selection can still auto-copy without sending a copy key.
            let reportsMouse = !linkOwnsMouseSequence && interactiveView?.shouldReportMouseEvent(event) == true
            forwardTerminalMouseEvent(event)

            // Auto-copy selection to clipboard when mouse is released
            if
                !reportsMouse || mirrorsApplicationSelection,
                let interactive = interactiveView,
                interactive.autoCopyOnSelect,
                interactive.getSelectedTextTrimmed() != nil {
                interactive.copySelectionToClipboard()
            }

            if
                shouldActivateLink, contentClickEligible,
                event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty {
                scheduleContentClick()
            }
        }

        private func scheduleContentClick() {
            guard let interactive = interactiveView, let window = interactive.window else { return }
            let size = interactive.bounds.size
            // A first mouse-up may still become a double-click selection. Wait just as
            // link activation does; never resize underneath selection or composition.
            pendingContentClickTask = Task { @MainActor [weak self, weak interactive, weak window] in
                do {
                    try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
                } catch {
                    return
                }
                guard let self else { return }
                self.pendingContentClickTask = nil
                guard
                    let interactive, let window,
                    interactive.window === window, window.isKeyWindow, !window.inLiveResize,
                    window.firstResponder === interactive.terminalView,
                    !interactive.isEffectivelyHidden, !interactive.isEditorActive,
                    !interactive.terminalView.hasMarkedText(),
                    interactive.terminalView.getSelection()?.isEmpty != false,
                    interactive.bounds.size == size else { return }
                interactive.onContentClick?()
            }
        }

        private func cancelPendingLinkActivation() {
            pendingLinkActivationTask?.cancel()
            pendingLinkActivationTask = nil
        }

        private func scheduleLinkActivation(in interactive: InteractiveTerminalView, action: @escaping @MainActor (InteractiveTerminalView) -> Void) {
            cancelPendingLinkActivation()
            pendingLinkActivationTask = Task { @MainActor [weak self, weak interactive] in
                do {
                    try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
                } catch {
                    return
                }
                guard let self, let interactive else { return }
                self.pendingLinkActivationTask = nil
                action(interactive)
            }
        }

        override func rightMouseDown(with event: NSEvent) {
            cancelContentClick()
            cancelPendingLinkActivation()
            if let interactive = interactiveView, let items = interactive.contentMenuItems(for: event) {
                rightMouseOwner = .menu
                presentStableContextMenu(items: items, with: event, for: self)
                return
            }
            if interactiveView?.shouldReportMouseEvent(event) == true {
                rightMouseOwner = .terminal
                forwardRightMouseEvent(event)
            } else {
                rightMouseOwner = .other
                super.rightMouseDown(with: event)
            }
        }

        override func rightMouseUp(with event: NSEvent) {
            defer { rightMouseOwner = .other }
            switch rightMouseOwner {
            case .menu: break
            case .terminal: forwardRightMouseEvent(event)
            case .other: super.rightMouseUp(with: event)
            }
        }

        override func rightMouseDragged(with event: NSEvent) {
            if rightMouseOwner == .terminal {
                forwardRightMouseEvent(event)
            }
        }

        private func forwardRightMouseEvent(_ event: NSEvent) {
            // SwiftTerm's Mac view only overrides left mouse handlers. Encode
            // right-button input through its terminal instead of NSResponder.
            guard let interactive = interactiveView, let view = terminalView else { return }
            let terminal = view.getTerminal()
            guard terminal.mouseMode != .off, interactive.cellSize.width > 0, interactive.cellSize.height > 0 else { return }
            let release = event.type == .rightMouseUp
            let motion = event.type == .rightMouseDragged
            if release, terminal.mouseMode == .x10 {
                return
            }
            if motion, terminal.mouseMode != .buttonEventTracking, terminal.mouseMode != .anyEvent {
                return
            }
            let point = view.convert(event.locationInWindow, from: nil)
            let x = min(max(0, Int(point.x / interactive.cellSize.width)), terminal.cols - 1)
            let y = min(max(0, Int((view.bounds.height - point.y) / interactive.cellSize.height)), terminal.rows - 1)
            let flags = event.modifierFlags
            let button = terminal.encodeButton(button: 2, release: release, shift: flags.contains(.shift), meta: flags.contains(.option), control: flags.contains(.control))
            interactive.forwardedMouseButton = terminal.encodeButton(button: 2, release: false, shift: flags.contains(.shift), meta: flags.contains(.option), control: flags.contains(.control))
            defer { interactive.forwardedMouseButton = nil }
            terminal.sendEvent(
                buttonFlags: button | (motion ? 32 : 0),
                x: x,
                y: y,
                pixelX: Int(max(0, point.x)),
                pixelY: Int(max(0, view.bounds.height - point.y))
            )
        }

        override func otherMouseDown(with event: NSEvent) {
            cancelContentClick()
            if interactiveView?.shouldReportMouseEvent(event) == true {
                terminalView?.otherMouseDown(with: event)
            }
        }

        override func otherMouseUp(with event: NSEvent) {
            if interactiveView?.shouldReportMouseEvent(event) == true {
                terminalView?.otherMouseUp(with: event)
            }
        }

        override func otherMouseDragged(with event: NSEvent) {
            if interactiveView?.shouldReportMouseEvent(event) == true {
                terminalView?.otherMouseDragged(with: event)
            }
        }
    }

    // MARK: - Terminal Actions

    /// Selectors for terminal actions that can be dispatched via the responder chain.
    @objc
    public protocol TerminalActions {
        func copyAsRichText(_ sender: Any?)
        func copyWithControlSequences(_ sender: Any?)
    }

    // MARK: - Interactive Terminal View

    /// Terminal wrapper that accepts keyboard input and forwards keystrokes via callback.
    ///
    /// Features:
    /// - Accepts first responder for keyboard input
    /// - Implements `TerminalViewDelegate` to capture typed characters
    /// - Converts raw bytes to `TmuxKey` representations for relay transmission
    /// - Preserves scroll position when new content arrives
    /// - Shows a focus highlight only when multiple panes share a window
    /// - Supports horizontal scrolling for wide terminals
    /// - Opens web links with preferences, or Command/Option destination overrides
    final class InteractiveTerminalView: NSView {
        let terminalView: TerminalView
        private var horizontalScroller: NSScroller?
        private var scrollOverlay: ScrollEventOverlay?
        private var focusBorderView: FocusBorderView?
        private var terminalWidth: CGFloat = 0
        private var horizontalOffset: CGFloat = 0

        /// Callback invoked when the user types. The keys are ready for relay transmission.
        var onInput: (@MainActor ([TmuxKey]) -> Void)?

        /// Callback invoked for raw escape sequences (e.g., mouse events) that must be
        /// sent to tmux as-is, bypassing TmuxKey conversion.
        var onRawInput: (@MainActor (Data) -> Void)?
        fileprivate var forwardedMouseButton: Int?

        /// Pane metadata, not text/title matching. Used for wheel sensitivity,
        /// Codex color adaptation and application-owned selection copying.
        var scrollingPluginID: String? {
            didSet {
                if oldValue != scrollingPluginID {
                    scrollOverlay?.resetScrollGesture()
                    updateExplicitColorTransform()
                }
            }
        }

        /// Sends a guarded intent to the host, not a raw synthetic keypress.
        var onExpandCodexQuestions: (@MainActor (Int, String?) async -> Bool)?
        var codexQuestionID: String? {
            didSet {
                guard oldValue != codexQuestionID else { return }
                cancelQuestionCheck()
                lastQuestionCount = nil
                lastQuestionDiagnostic = nil
                scheduleQuestionCheck()
            }
        }

        private static let questionLogger = Logger(subsystem: "com.jicezeng.ctrlx", category: "CodexQuestions")
        private var lastQuestionDiagnostic: String?
        private var questionCheckTask: Task<Void, Never>?
        private var questionCheckID: UUID?
        private var deferredQuestionCheck: QuestionCheck?
        private var isFeedingTerminalData = false

        private struct QuestionCheck {
            let id: UUID
            let prompt: CodexQuestionPrompt
            let questionID: String?
            let inputRevision: UInt64
        }

        private var lastQuestionCount: Int?
        private var questionInputRevision: UInt64 = 0

        /// Callback invoked when the user pastes an image (Cmd+V with image clipboard
        /// contents). When set, the terminal hands the image off to the host instead
        /// of sending Ctrl+V locally. Used by the remote terminal mirror to forward
        /// images over the relay so the host's foreground app can paste them.
        ///
        /// Return-value contract:
        /// - `true`: handler consumed the paste; the terminal does nothing further.
        /// - `false`: fall back to the local Ctrl+V flow — **not** "skip the paste".
        ///   The local fallback sends `Ctrl+V` into the pane, which makes the
        ///   in-pane app read the *host's* pasteboard. Do not return `false` to
        ///   signal a forward failure: the user would silently get a Ctrl+V into
        ///   the pane against the wrong (unmodified host) clipboard. Failures
        ///   should be surfaced by the handler itself; always return `true` once
        ///   the handler has taken responsibility for the paste.
        var onImagePaste: (@MainActor (ClipboardImage) -> Bool)?
        var onNotePaste: (@MainActor (RoomNoteContent) -> Void)?

        /// Callback invoked when the user drops files from Finder onto the
        /// terminal. The wrapper view extracts file URLs from the dragging
        /// pasteboard and hands them to this callback so the local pane can
        /// paste the paths via tmux's bracketed-paste buffer, and the remote
        /// pane can ship the bytes to its host.
        var onFileDrop: (@MainActor ([URL]) -> Void)?

        /// Callback invoked when the terminal title changes (via OSC 0 or OSC 2 escape sequences).
        var onTitleChange: (@MainActor (String) -> Void)?
        private var lastReportedTitle: String?

        /// Callback invoked when the user clicks a URL in the terminal. The
        /// callback should return `true` if it handled the URL (and the
        /// terminal view should do nothing further) or `false` to fall back to
        /// `NSWorkspace.shared.open(_:)`. The optional behavior overrides
        /// preferences for this click only. An explicit Host request never
        /// falls back to this device's browser.
        var onOpenURL: (@MainActor (URL, BrowserLinkBehavior?) -> Bool)?
        var onOpenPath: (@MainActor (String, NSEvent.ModifierFlags) -> Void)?

        /// When false, the terminal won't auto-grab focus on window add or window-becomes-key.
        /// Used in multi-pane layouts where multiple terminals share one window.
        var autoFocusEnabled = true

        /// Whether keyboard focus should be drawn around this terminal.
        /// Enabled only when multiple panes share a window.
        var showsFocusIndicator = false {
            didSet {
                focusBorderView?.showsIndicator = showsFocusIndicator
            }
        }

        /// Synchronizes input routing and tmux selection, including repeated
        /// mouse-down notifications while this terminal already has focus.
        var onBecomeFirstResponder: (@MainActor () -> Void)?
        /// A programmatic responder transition, delivered once the terminal is visible.
        var onFocusRestored: (@MainActor () -> Void)?
        private var pendingFocusRestoration = false
        /// A completed plain content click, separate from programmatic focus and selections.
        var onContentClick: (@MainActor () -> Void)?
        var onContextMenu: (@MainActor () -> [ContextMenuItem])?

        func contentMenuItems(for event: NSEvent) -> [ContextMenuItem]? {
            guard event.type == .rightMouseDown, !event.modifierFlags.contains(.option), !isEditorActive else { return nil }
            guard var items = onContextMenu?() else { return nil }
            guard !items.isEmpty else { return items }
            let copy = ContextMenuItem.button(title: "Copy Terminal Text", symbol: .docOnClipboard) { [weak self] in
                guard let self else { return }
                let text = String(decoding: terminalView.getTerminal().getBufferAsData(), as: UTF8.self)
                @Dependency(ClipboardClient.self) var clipboard
                clipboard.setString(text)
            }
            let index = items.firstIndex {
                switch $0 {
                case let .button(title, _, _, _, _),
                     let .submenu(title, _, _, _, _):
                    title == AgentHookTrustMenu.title
                case let .destructive(.button(title, _, _, _, _)):
                    title == "Close Tab"
                default: false
                }
            } ?? items.count
            items.insert(copy, at: index)
            return items
        }

        weak var voiceInputRouter: TerminalQuickActionRouter?
        weak var voiceInputEndpoint: TerminalQuickActionEndpoint?

        func cancelVoiceInputPress() {
            scrollOverlay?.cancelVoicePress()
            scrollOverlay?.cancelContentClick()
        }

        fileprivate func isVoiceInputPressCandidate(_ event: NSEvent) -> Bool {
            guard
                voiceInputEndpoint?.isAvailable == true, voiceInputEndpoint?.isReady == true,
                event.clickCount == 1,
                event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty,
                !isEditorActive, !terminalView.hasMarkedText(),
                !terminalView.canScroll || terminalView.scrollPosition == 1,
                terminalView.getSelection()?.isEmpty != false,
                cellSize.width > 0, cellSize.height > 0 else { return false }
            let point = terminalView.convert(event.locationInWindow, from: nil)
            guard terminalView.bounds.contains(point) else { return false }
            return MacTerminalVoiceInputRegion.contains(
                column: Int(point.x / cellSize.width),
                row: Int((terminalView.bounds.height - point.y) / cellSize.height),
                in: getTerminal()
            )
        }

        var preserveUserScroll = false
        var onResize: ((NSSize) -> Void)?

        /// Accessibility identifier exposed to the AX tree (e.g., "terminal-%5")
        var terminalAccessibilityIdentifier: String?

        /// When set, the terminal dimensions are locked to these values.
        /// SwiftTerm's async processSizeChange (triggered by frame updates)
        /// will be overridden to maintain the locked dimensions.
        var lockedDimensions: (cols: Int, rows: Int)?

        /// When true, a prompt editor overlay is active above this terminal.
        /// Keyboard events and auto-focus are suppressed so the editor gets input.
        var isEditorActive = false {
            didSet {
                if isEditorActive {
                    isFocused = false
                }
            }
        }

        // URL detection state
        private var isOverURL = false
        private var urlPreviewField: NSTextField?
        private var highlightedURLRange: (row: Int, startCol: Int, endCol: Int)?
        private var urlHighlightLayer: CALayer?
        private var urlUnderlineLayers: [CALayer] = []
        private var urlRowCache = TerminalURLRowCache()
        private var fileLinkSnapshot = TerminalFileLinkSnapshot()
        private var cachedCellSize: CGSize?
        private var lastMouseGridPosition: (col: Int, row: Int)?

        private struct URLUnderlineLayoutSignature: Equatable {
            let columns: Int
            let rows: Int
            let displayRow: Int
            let cellSize: CGSize
            let terminalFrame: CGRect
            let boundsSize: CGSize
            let horizontalOffset: CGFloat
            let mouseModeActive: Bool
        }

        private struct URLUnderlineDescriptor: Equatable {
            let frame: CGRect
            let isFileLink: Bool
        }

        /// OSC 8 hyperlink payload cache, mirrored from SwiftTerm cells before
        /// we clear them to suppress SwiftTerm's own dashed underline rendering.
        /// See `TerminalPayloadCache` for the full rationale.
        private let payloadCache = TerminalPayloadCache()
        private static let urlUnderlineRefreshInterval = Duration.milliseconds(250)
        private var urlContentGeneration: UInt64 = 0
        private var renderedURLContentGeneration: UInt64?
        private var renderedURLLayoutSignature: URLUnderlineLayoutSignature?
        private var renderedURLUnderlineDescriptors: [URLUnderlineDescriptor] = []
        private var urlUnderlineUpdateTask: Task<Void, Never>?

        /// Testable window-visibility predicate for URL/file-link underline refreshes.
        var isWindowVisibleForURLUnderlines: @MainActor (NSWindow) -> Bool = {
            $0.occlusionState.contains(.visible) && !$0.isMiniaturized
        }

        private(set) var urlUnderlineRefreshCount = 0
        private(set) var urlUnderlineLayerRebuildCount = 0

        private var isVisibleForURLUnderlines: Bool {
            guard !isEffectivelyHidden, let window else { return false }
            return isWindowVisibleForURLUnderlines(window)
        }

        /// ANSI base colors used when copying terminal content as rich text.
        /// Updated together with SwiftTerm by `applyTheme(_:)`.
        private var richCopyANSIColors = TerminalTheme.defaultDark.palette.nativeANSIColors

        /// Avoids forcing a full SwiftTerm redraw on unrelated SwiftUI updates.
        private var appliedTheme: TerminalTheme?
        private var isFocused = false {
            didSet {
                focusBorderView?.isFocused = isFocused
            }
        }

        /// Using nonisolated(unsafe) for notification observer cleanup in deinit
        private nonisolated(unsafe) var windowObservers: [any NSObjectProtocol] = []
        private nonisolated(unsafe) var keyEventMonitor: Any?

        final private class PasteTerminalView: TerminalView {
            var shouldIgnorePaste: (() -> Bool)?
            var pasteAction: (() -> Bool)?

            override func paste(_ sender: Any) {
                if shouldIgnorePaste?() == true {
                    return
                }
                if pasteAction?() != true {
                    super.paste(sender)
                }
            }
        }

        override init(frame: NSRect) {
            let view = PasteTerminalView(frame: NSRect(origin: .zero, size: frame.size))
            self.terminalView = view
            super.init(frame: frame)
            view.shouldIgnorePaste = { [weak self] in
                guard let self else { return true }
                return self.isEffectivelyHidden || self.isEditorActive
            }
            view.pasteAction = { [weak self] in self?.pasteImageNote() ?? false }

            wantsLayer = true
            layer?.masksToBounds = true
            terminalView.autoresizingMask = []
            terminalView.terminalDelegate = self
            addSubview(terminalView)
            setupScrollOverlay()
            setupHorizontalScroller()
            setupFocusBorder()
            registerForDraggedTypes([.fileURL])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        deinit {
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            if let keyEventMonitor {
                NSEvent.removeMonitor(keyEventMonitor)
            }
        }

        // MARK: - Setup

        private func setupScrollOverlay() {
            let overlay = ScrollEventOverlay(frame: bounds)
            overlay.autoresizingMask = [.width, .height]
            overlay.terminalView = terminalView
            overlay.interactiveView = self
            overlay.onHorizontalScroll = { [weak self] delta in
                self?.scrollHorizontally(by: delta)
            }
            overlay.onMouseDown = { [weak self] in
                self?.focusTerminal(source: .mouse)
            }
            overlay.onMouseMoved = { [weak self] event in
                self?.handleMouseMoved(event)
            }
            overlay.onMouseExited = { [weak self] in
                self?.handleMouseExited()
            }
            overlay.onCursorUpdate = { [weak self] event in
                self?.updateCursor(for: event)
            }
            addSubview(overlay)
            scrollOverlay = overlay
        }

        private func setupHorizontalScroller() {
            let scrollerHeight = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay)
            let scrollerFrame = NSRect(
                x: 0,
                y: 0,
                width: bounds.width,
                height: scrollerHeight
            )

            let scroller = NSScroller(frame: scrollerFrame)
            scroller.scrollerStyle = .overlay
            scroller.knobProportion = 1
            scroller.isEnabled = false
            scroller.alphaValue = 0
            scroller.autoresizingMask = [.width]
            scroller.target = self
            scroller.action = #selector(horizontalScrollerActivated)
            addSubview(scroller)

            horizontalScroller = scroller
        }

        private func setupFocusBorder() {
            let borderView = FocusBorderView(frame: bounds)
            borderView.autoresizingMask = [.width, .height]
            borderView.showsIndicator = showsFocusIndicator
            addSubview(borderView)
            focusBorderView = borderView
        }

        /// Returns cached cell size, recalculating only when the font changes.
        var cellSize: CGSize {
            if let cached = cachedCellSize {
                return cached
            }
            let size = FontMetrics.calculateCellSize(font: terminalView.font as CTFont)
            cachedCellSize = size
            return size
        }

        // MARK: - First Responder

        override var acceptsFirstResponder: Bool {
            false
        }

        enum FocusSource {
            case programmatic
            case mouse
        }

        /// Logical hidden state requested for this terminal container.
        /// Hiding is deferred out of SwiftUI's `NSViewRepresentable.updateNSView`
        /// pass when attached to a window so AppKit never re-enters
        /// `NSHostingView`'s `AttributeGraph` update stack while recomputing the
        /// key-view loop.
        private(set) var isTerminalHidden = false
        private var visibilityGeneration: UInt64 = 0

        var isEffectivelyHidden: Bool {
            isTerminalHidden || isHiddenOrHasHiddenAncestor
        }

        private var containsFirstResponder: Bool {
            guard let responder = window?.firstResponder as? NSView else { return false }
            return responder === self || responder.isDescendant(of: self)
        }

        /// Applies terminal visibility without triggering AppKit key-view-loop
        /// recomputation inside SwiftUI's `updateNSView` / `dismantleNSView`.
        func setTerminalHidden(_ hidden: Bool, deferInViewUpdate: Bool = false) {
            isTerminalHidden = hidden
            visibilityGeneration &+= 1
            let generation = visibilityGeneration

            if !hidden {
                if isHidden {
                    isHidden = false
                }
                scheduleURLUnderlineUpdate()
                return
            }

            pendingFocusRestoration = false
            isFocused = false
            scrollOverlay?.cancelContentClick()
            cancelQuestionCheck()
            cancelURLUnderlineUpdate()

            if isHidden {
                return
            }

            if deferInViewUpdate, window != nil {
                Task { @MainActor [weak self] in
                    guard let self, self.visibilityGeneration == generation, self.isTerminalHidden else { return }
                    self.resignFirstResponderAndHide()
                }
            } else {
                resignFirstResponderAndHide()
            }
        }

        private func resignFirstResponderAndHide() {
            if containsFirstResponder {
                window?.makeFirstResponder(nil)
            }
            if !isHidden {
                isHidden = true
            }
        }

        /// Responder callbacks update SwiftUI selection and automatic Fit state.
        /// They must run after, not inside, NSViewRepresentable.updateNSView.
        func restoreFocusAfterViewUpdate(requiresAutoFocus: Bool) {
            Task { @MainActor [weak self] in
                guard
                    let self, self.window?.isKeyWindow == true,
                    !self.isEffectivelyHidden, !self.isEditorActive,
                    !requiresAutoFocus || self.autoFocusEnabled else { return }
                self.focusTerminal()
            }
        }

        @discardableResult
        func focusTerminal(source: FocusSource = .programmatic) -> Bool {
            // Mouse focus must wait for the completed-click gesture checks, including
            // when it supersedes a programmatic focus waiting for remote bootstrap.
            if source == .mouse {
                pendingFocusRestoration = false
            }
            guard let window else { return false }
            let restoresFocus = window.firstResponder !== terminalView
            guard window.makeFirstResponder(terminalView) else { return false }
            if let contentView = window.contentView {
                updateFocusBorders(in: contentView)
            }
            onBecomeFirstResponder?()
            if source == .programmatic, restoresFocus {
                pendingFocusRestoration = true
            }
            completePendingFocusRestoration()
            scheduleQuestionCheck()
            return true
        }

        func completePendingFocusRestoration() {
            guard pendingFocusRestoration else { return }
            guard let window, window.firstResponder === terminalView, !isEditorActive else {
                pendingFocusRestoration = false
                return
            }
            guard !isEffectivelyHidden else { return }
            pendingFocusRestoration = false
            onFocusRestored?()
        }

        private func updateFocusBorders(in view: NSView) {
            if let terminal = view as? InteractiveTerminalView {
                terminal.isFocused = terminal === self
            }
            for subview in view.subviews {
                updateFocusBorders(in: subview)
            }
        }

        func ownsTerminalKeyEvent(
            _ event: NSEvent,
            activeKeyWindow: NSWindow? = NSApp?.keyWindow
        ) -> Bool {
            guard
                !isEffectivelyHidden,
                !isEditorActive,
                let window,
                event.window === window,
                window.attachedSheet == nil,
                window.firstResponder === terminalView else { return false }
            if let activeKeyWindow {
                return activeKeyWindow === window
            }
            return true
        }

        func interceptTerminalKeyDown(_ event: NSEvent) -> Bool {
            guard ownsTerminalKeyEvent(event) else { return false }

            // Pause automation while the user types/composes. A manual opener
            // consumes this queue too, so Escape won't immediately reopen it.
            scrollOverlay?.cancelContentClick()
            if event.keyCode == 123, event.modifierFlags.intersection([.shift, .control, .option, .command]) == .shift {
                lastQuestionCount = currentQuestionPrompt?.count
            }
            questionInputRevision &+= 1
            cancelQuestionCheck()
            scheduleQuestionCheck(delay: .seconds(1))

            if
                let controlKey = TerminalControlKeyMapper.key(
                    charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                    keyCode: event.keyCode,
                    modifierFlags: event.modifierFlags
                ) {
                sendUserInput([controlKey])
                return true
            }

            // SwiftTerm's legacy keyDown path dispatches both Enter and
            // Shift+Enter through `insertNewline:`, collapsing the modifier
            // to plain `\r`. SwiftTerm only preserves the modifier when the
            // inner app pushes kitty mode, which can't happen here because
            // the inner app talks to tmux's PTY, not directly to SwiftTerm.
            let returnChars: Set = ["\r", "\u{3}"]
            guard
                let chars = event.charactersIgnoringModifiers,
                returnChars.contains(chars)
            else { return false }

            let activeModifiers = event.modifierFlags
                .intersection([.shift, .control, .option, .command])
            guard activeModifiers == .shift else { return false }

            sendUserInput([.shiftEnter])
            return true
        }

        /// Direct shortcuts/paste bypass SwiftTerm.keyDown. End selection when
        /// the user sends input, not when the terminal eventually echoes it.
        private func sendUserInput(_ keys: [TmuxKey]) {
            guard !isEffectivelyHidden else { return }
            terminalView.selectNone()
            onInput?(keys)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scrollOverlay?.cancelContentClick()

            // Clean up old observers
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            windowObservers.removeAll()
            if let keyEventMonitor {
                NSEvent.removeMonitor(keyEventMonitor)
                self.keyEventMonitor = nil
            }

            guard let window else {
                pendingFocusRestoration = false
                cancelVoiceInputPress()
                cancelQuestionCheck()
                cancelURLUnderlineUpdate()
                return
            }

            keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.interceptTerminalKeyDown(event) ? nil : event
            }

            // Auto-focus when added to a window (disabled in multi-pane layouts
            // where multiple terminals share one window to avoid focus fighting,
            // and when the prompt editor overlay is active)
            if autoFocusEnabled, !isEditorActive {
                Task { [weak self] in
                    guard let self, self.autoFocusEnabled, !self.isEditorActive, !self.isEffectivelyHidden else { return }
                    self.focusTerminal()
                }
            }

            // Re-focus when window becomes key (e.g., after switching apps)
            windowObservers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let window = self.window else { return }
                    if self.autoFocusEnabled, !self.isEditorActive, !self.isEffectivelyHidden {
                        // In a multi-pane window every pane registers this
                        // observer; if a sibling terminal already holds first
                        // responder we must not steal it. The observers run
                        // in an unspecified order and the last writer wins,
                        // so without this guard the tmux-active pane keeps
                        // overriding the user's explicit click.
                        let currentResponder = window.firstResponder
                        let siblingHasFocus =
                            currentResponder !== self.terminalView &&
                            currentResponder is TerminalView
                        if !siblingHasFocus {
                            self.focusTerminal()
                        }
                    }
                    // If we're already first responder, restore cursor appearance
                    if window.firstResponder === self.terminalView, !self.isEffectivelyHidden {
                        self.terminalView.hasFocus = true
                        self.isFocused = true
                        self.scheduleQuestionCheck()
                    }
                }
            })

            // Show hollow cursor when window loses key status
            windowObservers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.scrollOverlay?.cancelContentClick()
                    self?.terminalView.hasFocus = false
                    self?.isFocused = false
                }
            })

            // Pause underline scans while the window is occluded or minimized, and
            // catch up once visible again.
            for name in [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
            ] {
                windowObservers.append(NotificationCenter.default.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor in
                        self?.handleURLUnderlineVisibilityChanged()
                    }
                })
            }
            handleURLUnderlineVisibilityChanged()
        }

        override func viewDidHide() {
            super.viewDidHide()
            cancelURLUnderlineUpdate()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            scheduleURLUnderlineUpdate()
        }

        // MARK: - Copy Support

        /// Whether to automatically copy selected text to the clipboard when the mouse is released.
        var autoCopyOnSelect = false

        /// Returns the selected text with trailing whitespace trimmed from each line.
        func getSelectedTextTrimmed() -> String? {
            guard let text = terminalView.getSelection() else { return nil }
            return Self.trimTrailingWhitespacePerLine(text)
        }

        /// Copies the current selection to the clipboard as plain text (trimmed).
        func copySelectionToClipboard() {
            guard let text = getSelectedTextTrimmed(), !text.isEmpty else { return }
            @Dependency(ClipboardClient.self) var clipboard
            clipboard.setString(text)
        }

        /// Copies the current selection as rich text (RTF with terminal font/colors/styles).
        @objc
        func copyAsRichText(_ sender: Any?) {
            guard let selectionText = terminalView.getSelection(), !selectionText.isEmpty else { return }

            let terminal = terminalView.getTerminal()
            let baseFont = terminalView.font as NSFont
            let defaultFg = terminalView.nativeForegroundColor
            let defaultBg = terminalView.nativeBackgroundColor
            let colorMapper = TerminalColorMapper(
                defaultFg: defaultFg,
                defaultBg: defaultBg,
                base16: richCopyANSIColors
            )
            let fontMapper = TerminalFontMapper(base: baseFont)

            // Build attributed string for all visible rows.
            // Each row stores its trimmed text and attributed content separately
            // so we can reconstruct with or without newlines for matching.
            var rowTexts: [String] = []
            var rowAttrs: [NSMutableAttributedString] = []

            for row in 0..<terminal.rows {
                guard let line = terminal.getLine(row: row) else { continue }

                let lineText = line.translateToString(trimRight: true)
                let rowAttr = NSMutableAttributedString()
                var charIndex = lineText.startIndex
                var col = 0

                while col < terminal.cols, charIndex < lineText.endIndex {
                    let cd = line[col]
                    let charWidth = Int(max(cd.width, 1))

                    let char = lineText[charIndex]
                    let charStr = String(char)

                    let attrs = buildAttributes(
                        for: cd.attribute,
                        fontMapper: fontMapper,
                        colorMapper: colorMapper,
                        defaultFg: defaultFg,
                        defaultBg: defaultBg
                    )

                    rowAttr.append(NSAttributedString(string: charStr, attributes: attrs))

                    col += charWidth
                    charIndex = lineText.index(after: charIndex)
                }

                rowTexts.append(lineText)
                rowAttrs.append(rowAttr)
            }

            // Join rows with newlines to match getSelection() output.
            // Newlines carry the base font so RTF renderers use consistent line spacing.
            let newlineAttrs: [NSAttributedString.Key: Any] = [
                .font: baseFont,
                .foregroundColor: defaultFg,
                .backgroundColor: defaultBg,
            ]
            let fullPlain = rowTexts.joined(separator: "\n")
            let fullAttributed = NSMutableAttributedString()
            for (index, rowAttr) in rowAttrs.enumerated() {
                if index > 0 {
                    fullAttributed.append(NSAttributedString(string: "\n", attributes: newlineAttrs))
                }
                fullAttributed.append(rowAttr)
            }

            // Find selection within the full terminal text and extract the formatted portion.
            // Search backwards because selections are typically near the bottom of the
            // visible buffer. SwiftTerm's selection coordinates are internal to the package,
            // so string matching is the best available approach. If identical text appears
            // multiple times, the last occurrence (closest to the cursor) is matched.
            let attributed: NSAttributedString
            if let range = fullPlain.range(of: selectionText, options: .backwards) {
                let nsRange = NSRange(range, in: fullPlain)
                attributed = fullAttributed.attributedSubstring(from: nsRange)
            } else {
                // Fallback: apply default formatting to selection text
                attributed = NSAttributedString(
                    string: selectionText,
                    attributes: [
                        .font: baseFont,
                        .foregroundColor: defaultFg,
                        .backgroundColor: defaultBg,
                    ]
                )
            }

            // Trim trailing whitespace per line from the attributed string
            let trimmed = Self.trimTrailingWhitespaceFromAttributedString(attributed)
            let plainText = Self.trimTrailingWhitespacePerLine(selectionText)

            guard let rtfData = trimmed.rtf(from: NSRange(location: 0, length: trimmed.length)) else { return }
            @Dependency(ClipboardClient.self) var clipboard
            clipboard.setRichText(rtfData, plainText)
        }

        /// Copies the current selection with ANSI control sequences preserved.
        @objc
        func copyWithControlSequences(_ sender: Any?) {
            guard let selectionText = terminalView.getSelection(), !selectionText.isEmpty else { return }

            let terminal = terminalView.getTerminal()

            // Build per-row data with trimmed text matching getSelection() output
            var rowTexts: [String] = []
            var rowCells: [[(Character, Attribute)]] = []

            for row in 0..<terminal.rows {
                guard let line = terminal.getLine(row: row) else { continue }

                let lineText = line.translateToString(trimRight: true)
                var cells: [(Character, Attribute)] = []
                var charIndex = lineText.startIndex
                var col = 0

                while col < terminal.cols, charIndex < lineText.endIndex {
                    let cd = line[col]
                    let charWidth = Int(max(cd.width, 1))
                    let char = lineText[charIndex]
                    cells.append((char, cd.attribute))
                    col += charWidth
                    charIndex = lineText.index(after: charIndex)
                }

                rowTexts.append(lineText)
                rowCells.append(cells)
            }

            let fullPlain = rowTexts.joined(separator: "\n")

            // Find the selection range within the full text (search backwards — see copyAsRichText comment)
            guard let matchRange = fullPlain.range(of: selectionText, options: .backwards) else {
                // Fallback: copy plain text without sequences
                let trimmed = Self.trimTrailingWhitespacePerLine(selectionText)
                @Dependency(ClipboardClient.self) var clipboard
                clipboard.setString(trimmed)
                return
            }

            // Map the matched character range back to row/col positions
            let startOffset = fullPlain.distance(from: fullPlain.startIndex, to: matchRange.lowerBound)
            let endOffset = fullPlain.distance(from: fullPlain.startIndex, to: matchRange.upperBound)

            // Build ANSI-escaped text
            var result = ""
            var prevAttr: Attribute?
            var globalOffset = 0

            for (rowIndex, rowText) in rowTexts.enumerated() {
                let rowStart = globalOffset
                let rowEnd = globalOffset + rowText.count

                if rowIndex > 0 {
                    globalOffset += 1 // account for \n separator
                }

                // Check overlap with selection
                let selStart = max(startOffset, rowStart)
                let selEnd = min(endOffset, rowEnd)

                if selStart < selEnd {
                    // This row has selected content
                    let localStart = selStart - rowStart
                    let localEnd = selEnd - rowStart
                    let cells = rowCells[rowIndex]

                    if !result.isEmpty {
                        result += "\n"
                    }

                    for i in localStart..<min(localEnd, cells.count) {
                        let (char, attr) = cells[i]

                        // Only emit SGR when attributes change
                        if attr != prevAttr {
                            result += Self.sgrSequence(for: attr)
                            prevAttr = attr
                        }
                        result.append(char)
                    }
                }

                globalOffset = rowEnd
                if rowIndex < rowTexts.count - 1 {
                    globalOffset += 1 // \n
                }
            }

            // Reset at end
            if prevAttr != nil {
                result += "\u{1B}[0m"
            }

            // Trim trailing whitespace per line
            let trimmed = Self.trimTrailingWhitespacePerLine(result)

            @Dependency(ClipboardClient.self) var clipboard
            clipboard.setString(trimmed)
        }

        /// Builds an SGR escape sequence for the given terminal attribute.
        static func sgrSequence(for attr: Attribute) -> String {
            var params = ["0"] // reset first
            let style = attr.style

            if style.contains(.bold) {
                params.append("1")
            }
            if style.contains(.dim) {
                params.append("2")
            }
            if style.contains(.italic) {
                params.append("3")
            }
            if style.contains(.underline) {
                params.append("4")
            }
            if style.contains(.blink) {
                params.append("5")
            }
            if style.contains(.inverse) {
                params.append("7")
            }
            if style.contains(.invisible) {
                params.append("8")
            }
            if style.contains(.crossedOut) {
                params.append("9")
            }

            // Foreground color
            params.append(contentsOf: sgrColorParams(attr.fg, isFg: true))

            // Background color
            params.append(contentsOf: sgrColorParams(attr.bg, isFg: false))

            // Underline color (SGR 58)
            if let ulColor = attr.underlineColor {
                switch ulColor {
                case let .ansi256(code):
                    params.append(contentsOf: ["58", "5", "\(code)"])
                case let .trueColor(r, g, b):
                    params.append(contentsOf: ["58", "2", "\(r)", "\(g)", "\(b)"])
                default:
                    break
                }
            }

            return "\u{1B}[\(params.joined(separator: ";"))m"
        }

        /// Returns SGR parameters for a foreground or background color.
        static func sgrColorParams(_ color: Attribute.Color, isFg: Bool) -> [String] {
            switch color {
            case .defaultColor,
                 .defaultInvertedColor:
                return [] // default color, no params needed (handled by reset)
            case let .ansi256(code):
                if code < 8 {
                    // Standard colors: 30-37 fg, 40-47 bg
                    return ["\((isFg ? 30 : 40) + Int(code))"]
                } else if code < 16 {
                    // Bright colors: 90-97 fg, 100-107 bg
                    return ["\((isFg ? 90 : 100) + Int(code) - 8)"]
                } else {
                    // Extended 256-color: 38;5;N or 48;5;N
                    return [isFg ? "38" : "48", "5", "\(code)"]
                }
            case let .trueColor(r, g, b):
                return [isFg ? "38" : "48", "2", "\(r)", "\(g)", "\(b)"]
            }
        }

        func buildAttributes(
            for attr: Attribute,
            fontMapper: TerminalFontMapper,
            colorMapper: TerminalColorMapper,
            defaultFg: NSColor,
            defaultBg: NSColor
        ) -> [NSAttributedString.Key: Any] {
            let style = attr.style
            var result: [NSAttributedString.Key: Any] = [:]

            // Font (bold, italic, bold+italic)
            result[.font] = fontMapper.font(for: style)

            // Colors
            var fgColor = colorMapper.mapColor(attr.fg, isFg: true, isBold: style.contains(.bold))
            var bgColor = colorMapper.mapColor(attr.bg, isFg: false, isBold: false)

            if style.contains(.inverse) {
                swap(&fgColor, &bgColor)
            }
            if style.contains(.dim) {
                fgColor = fgColor.withAlphaComponent(0.5)
            }

            result[.foregroundColor] = fgColor
            result[.backgroundColor] = bgColor

            // Underline
            if style.contains(.underline) {
                result[.underlineStyle] = NSUnderlineStyle.single.rawValue
                if let ulColor = attr.underlineColor {
                    result[.underlineColor] = colorMapper.mapColor(ulColor, isFg: true, isBold: false)
                }
            }

            // Strikethrough
            if style.contains(.crossedOut) {
                result[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                result[.strikethroughColor] = fgColor
            }

            return result
        }

        /// Trims trailing whitespace from each line of an attributed string.
        static func trimTrailingWhitespaceFromAttributedString(
            _ attributedString: NSAttributedString
        ) -> NSAttributedString {
            let nsString = attributedString.string as NSString
            let result = NSMutableAttributedString()

            // Split on newlines, tracking UTF-16 offsets for NSRange
            var offset = 0
            let newlineSet = CharacterSet.newlines
            while offset < nsString.length {
                let remaining = NSRange(location: offset, length: nsString.length - offset)
                let newlineRange = nsString.rangeOfCharacter(from: newlineSet, range: remaining)
                let lineEnd = newlineRange.location == NSNotFound
                    ? nsString.length
                    : newlineRange.location

                // Trim trailing spaces/tabs from this line
                var trimmedEnd = lineEnd
                while trimmedEnd > offset {
                    let ch = nsString.character(at: trimmedEnd - 1)
                    if ch == 0x20 || ch == 0x09 {
                        trimmedEnd -= 1
                    } else {
                        break
                    }
                }

                if trimmedEnd > offset {
                    result.append(attributedString.attributedSubstring(from: NSRange(location: offset, length: trimmedEnd - offset)))
                }

                if newlineRange.location != NSNotFound {
                    // Preserve the original newline's attributes (font, colors)
                    result.append(attributedString.attributedSubstring(from: newlineRange))
                    offset = newlineRange.location + newlineRange.length
                } else {
                    break
                }
            }

            return result
        }

        /// Trims trailing whitespace from each line while preserving line structure.
        static func trimTrailingWhitespacePerLine(_ text: String) -> String {
            text.split(separator: "\n", omittingEmptySubsequences: false)
                .map { line in
                    var s = line
                    while s.last?.isWhitespace == true {
                        s = s.dropLast()
                    }
                    return String(s)
                }
                .joined(separator: "\n")
        }

        // MARK: - Keyboard Events

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            // performKeyEquivalent is dispatched depth-first across every view in
            // the window — not just the first responder — and the first view that
            // returns true consumes the event. Verify this terminal's window owns
            // the key event and no child NSPanel/sheet currently holds key focus.
            guard ownsTerminalKeyEvent(event) else { return false }

            // Modified combinations belong to configurable application shortcuts.
            guard event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else {
                return false
            }

            switch event.charactersIgnoringModifiers {
            case "v":
                return pasteClipboard()

            case "c":
                // Copy selected text to clipboard
                if terminalView.getSelection() != nil {
                    copySelectionToClipboard()
                    return true
                }
                if
                    scrollingPluginID == "codex",
                    let onRawInput {
                    // CSI-u preserves Command (Super); TmuxKey conversion would
                    // lose that modifier. Never substitute interrupting Ctrl+C.
                    onRawInput(Data("\u{1b}[99;9u".utf8))
                    return true
                }
                return false

            default:
                return false
            }
        }

        private func pasteImageNote() -> Bool {
            guard !isEffectivelyHidden, !isEditorActive else { return false }
            @Dependency(ClipboardClient.self) var clipboard
            do {
                if let note = try clipboard.imageNoteContent(), let onNotePaste {
                    terminalView.selectNone()
                    onNotePaste(note)
                    return true
                }
            } catch {
                presentError(error)
                return true
            }

            return false
        }

        private func pasteClipboard() -> Bool {
            guard !isEffectivelyHidden, !isEditorActive else { return false }
            if pasteImageNote() {
                return true
            }
            @Dependency(ClipboardClient.self) var clipboard

            // If clipboard has text, send it directly to tmux
            if let clipboardString = clipboard.getString(), !clipboardString.isEmpty {
                sendUserInput([.text(clipboardString)])
                return true
            }

            // If clipboard has an image, hand it off to the remote-paste
            // path when set (viewer of a remote host) — otherwise fall back
            // to the local Ctrl+V flow that lets the in-pane terminal app
            // read the host's pasteboard directly.
            if let image = clipboard.getImage() {
                if let onImagePaste, onImagePaste(image) {
                    return true
                }
                sendUserInput([.ctrl("v")])
                return true
            }

            return false
        }

        // MARK: - File Drop (Drag from Finder)

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            // Don't promise a copy if there's nothing wired to receive it
            // — otherwise AppKit would show a copy cursor that's about to
            // be rejected by `prepareForDragOperation`.
            guard
                !isEffectivelyHidden,
                onFileDrop != nil,
                sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: nil)
            else { return [] }
            return .copy
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            // `draggingUpdated` fires repeatedly during a drag; bail out fast
            // when no drop handler is wired so we don't pay for the pasteboard
            // class read on every event. `draggingEntered` repeats this guard
            // — the explicit early-return here just keeps the hot path from
            // depending on that internal detail.
            guard !isEffectivelyHidden, onFileDrop != nil else { return [] }
            return draggingEntered(sender)
        }

        override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            // No callback wired (no pane yet) — refuse to accept the drop so
            // AppKit shows the user the "rejected" animation instead of
            // silently absorbing the drag.
            !isEffectivelyHidden && onFileDrop != nil
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard
                !isEffectivelyHidden,
                let onFileDrop,
                let urls = sender.draggingPasteboard.readObjects(
                    forClasses: [NSURL.self],
                    options: [.urlReadingFileURLsOnly: true]
                ) as? [URL],
                !urls.isEmpty
            else { return false }
            onFileDrop(urls)
            return true
        }

        /// Test hook: simulate a file drop without going through AppKit's
        /// dragging machinery. Used by `TestAccessibilityServer` so E2E
        /// scenarios can exercise the drop flow even though they can't drag
        /// from a real Finder.
        func simulateFileDrop(_ urls: [URL]) {
            onFileDrop?(urls)
        }

        // MARK: - URL Detection

        /// Bridges SwiftTerm's `Terminal` to the closures expected by `TerminalURLDetector`.
        /// Uses cached payloads (extracted before clearing) instead of live cell payloads.
        /// Converts viewport rows to absolute buffer rows for cache lookup.
        private func urlClosures(for terminal: Terminal) -> (
            lineText: (Int) -> String?,
            cellPayload: (Int, Int) -> String?
        ) {
            let cache = payloadCache
            let yDisp = terminal.buffer.yDisp
            return (
                lineText: { terminal.getLine(row: $0)?.translateToString(trimRight: true) },
                cellPayload: { col, row in cache.cellPayload(col: col, absoluteRow: row + yDisp) }
            )
        }

        private func extractAndClearPayloads(afterFeeding bytes: ArraySlice<UInt8>) {
            payloadCache.update(from: terminalView.getTerminal(), afterFeeding: bytes)
            fileLinkSnapshot.invalidate()
            lastMouseGridPosition = nil
        }

        /// Converts a point in this view's coordinate space to a viewport grid position (col, row).
        /// The returned row is a viewport row suitable for `Terminal.getLine(row:)`.
        private func gridPosition(for point: NSPoint) -> (col: Int, row: Int)? {
            guard cellSize.width > 0, cellSize.height > 0 else { return nil }

            // Translate the click into terminalView's own bottom-left coordinate
            // space. A locked tmux canvas can be inset when it fits or clipped
            // when it overflows, so accounting for its vertical offset is
            // required to map clicks to the real terminal row.
            let terminalLocalY = point.y - terminalView.frame.origin.y
            let terminalPoint = NSPoint(
                x: point.x + horizontalOffset,
                y: terminalLocalY
            )

            let terminal = terminalView.getTerminal()

            // SwiftTerm rows count down from the visual top; AppKit's local y
            // counts up from the bottom, so subtract from frame.height.
            let col = Int(terminalPoint.x / cellSize.width)
            let row = Int((terminalView.frame.height - terminalPoint.y) / cellSize.height)

            let clampedCol = min(max(0, col), terminal.cols - 1)
            let clampedRow = min(max(0, row), terminal.rows - 1)

            return (clampedCol, clampedRow)
        }

        private func handleMouseMoved(_ event: NSEvent) {
            // In mouse mode only file paths bypass the terminal app.
            if isMouseModeActive {
                isOverURL = false
                removeURLHighlight()
                removeURLPreview()
                let point = convert(event.locationInWindow, from: nil)
                if let link = fileLink(at: point) {
                    showURLPreview(link.path)
                    isOverURL = true
                    NSCursor.pointingHand.set()
                }
                return
            }
            let point = convert(event.locationInWindow, from: nil)
            updateURLHighlight(at: point)
        }

        private func handleMouseExited() {
            lastMouseGridPosition = nil
            isOverURL = false
            removeURLHighlight()
            removeURLPreview()
        }

        private func updateURLHighlight(at point: NSPoint) {
            guard let pos = gridPosition(for: point) else {
                lastMouseGridPosition = nil
                isOverURL = false
                removeURLHighlight()
                removeURLPreview()
                return
            }

            // Skip redundant detection when mouse stays in the same cell
            if let last = lastMouseGridPosition, last.col == pos.col, last.row == pos.row {
                return
            }
            lastMouseGridPosition = pos

            let terminal = terminalView.getTerminal()
            if let link = fileLink(at: point), let span = link.spans.first(where: { $0.row == terminal.buffer.yDisp + pos.row }) {
                showURLHighlight(row: pos.row, startCol: span.columns.lowerBound, endCol: span.columns.upperBound)
                showURLPreview(link.path)
                isOverURL = true
                return
            }
            let closures = urlClosures(for: terminal)
            let urls = TerminalURLDetector.detectURLs(
                row: pos.row,
                cols: terminal.cols,
                lineText: closures.lineText,
                cellPayload: closures.cellPayload
            )
            if let detected = urls.first(where: { pos.col >= $0.startCol && pos.col < $0.endCol }) {
                let newRange = (row: pos.row, startCol: detected.startCol, endCol: detected.endCol)
                if
                    highlightedURLRange?.row == newRange.row,
                    highlightedURLRange?.startCol == newRange.startCol,
                    highlightedURLRange?.endCol == newRange.endCol {
                    return // Already highlighting this URL
                }
                highlightedURLRange = newRange
                showURLHighlight(row: pos.row, startCol: detected.startCol, endCol: detected.endCol)
                showURLPreview(detected.url)
                isOverURL = true
            } else {
                isOverURL = false
                removeURLHighlight()
                removeURLPreview()
            }
        }

        private func showURLHighlight(row: Int, startCol: Int, endCol: Int) {
            // row is a viewport row. Calculate rect in terminal view coordinates
            // (NSView: origin at bottom-left, but terminal rows count from top)
            let x = CGFloat(startCol) * cellSize.width - horizontalOffset
            let y = terminalView.frame.height - CGFloat(row + 1) * cellSize.height
            let width = CGFloat(endCol - startCol) * cellSize.width

            let highlightRect = CGRect(x: x, y: y, width: width, height: cellSize.height)

            if urlHighlightLayer == nil {
                let layer = CALayer()
                layer.backgroundColor = NSColor.linkColor.withAlphaComponent(0.15).cgColor
                layer.borderColor = NSColor.linkColor.withAlphaComponent(0.3).cgColor
                layer.borderWidth = 1
                layer.cornerRadius = 2
                terminalView.layer?.addSublayer(layer)
                urlHighlightLayer = layer
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            urlHighlightLayer?.frame = highlightRect
            CATransaction.commit()
        }

        private func removeURLHighlight() {
            urlHighlightLayer?.removeFromSuperlayer()
            urlHighlightLayer = nil
            highlightedURLRange = nil
        }

        private func showURLPreview(_ url: String) {
            if let preview = urlPreviewField {
                preview.stringValue = url
                preview.sizeToFit()
                preview.frame.size.width = min(preview.frame.size.width, bounds.width - 8)
            } else {
                let field = NSTextField(string: url)
                field.isBezeled = false
                field.isEditable = false
                field.isSelectable = false
                field.lineBreakMode = .byTruncatingMiddle
                field.font = NSFont.systemFont(ofSize: 11)
                field.backgroundColor = NSColor.windowBackgroundColor
                field.textColor = NSColor.labelColor
                field.sizeToFit()
                field.frame.origin = CGPoint(x: 4, y: 4)
                field.frame.size.width = min(field.frame.size.width, bounds.width - 8)
                addSubview(field)
                urlPreviewField = field
            }
        }

        private func removeURLPreview() {
            urlPreviewField?.removeFromSuperview()
            urlPreviewField = nil
        }

        /// Whether the terminal application has requested mouse event tracking.
        var isMouseModeActive: Bool {
            terminalView.getTerminal().mouseMode != .off
        }

        /// Match SwiftTerm's per-event routing: Shift selects locally unless the
        /// application explicitly captures it; disabling reporting always stays local.
        fileprivate func shouldReportMouseEvent(_ event: NSEvent) -> Bool {
            guard !isEffectivelyHidden else { return false }
            let terminal = terminalView.getTerminal()
            return terminalView.allowMouseReporting
                && terminal.mouseMode != .off
                && (!event.modifierFlags.contains(.shift) || terminal.mouseShiftCapture)
        }

        fileprivate var isFullscreenCodex: Bool {
            scrollingPluginID == "codex" && terminalView.getTerminal().isCurrentBufferAlternate
        }

        fileprivate func shouldReportScrollEvent(_ event: NSEvent) -> Bool {
            guard !isEffectivelyHidden else { return false }
            let terminal = terminalView.getTerminal()
            let codexVerticalScroll = isFullscreenCodex && abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
            // Codex owns transcript scrolling in fullscreen mode. A snapshot
            // can restore the alternate buffer before its mouse-mode flags;
            // wheel packets remain valid and must not fall back to arrow keys.
            return terminalView.allowMouseReporting
                && (terminal.mouseMode != .off || codexVerticalScroll)
                && (!event.modifierFlags.contains(.shift) || terminal.mouseShiftCapture)
        }

        /// Called by the system's cursor tracking when the cursor enters/moves within the view.
        /// Sets the cursor based on mouse mode and whether the mouse is over a detected URL.
        private func updateCursor(for event: NSEvent) {
            if isOverURL {
                NSCursor.pointingHand.set()
            } else if shouldReportMouseEvent(event) {
                NSCursor.arrow.set()
            } else {
                NSCursor.iBeam.set()
            }
        }

        /// Resolves a URL under the given terminal point without opening it.
        ///
        /// Web URLs use their existing policy. Explicit Host files go through
        /// the pane-aware snapshot, including its live-input-row exclusion.
        fileprivate func url(at point: NSPoint, allowedSchemes: Set<String>) -> URL? {
            guard let pos = gridPosition(for: point) else { return nil }
            let terminal = terminalView.getTerminal()
            let closures = urlClosures(for: terminal)
            guard
                let url = TerminalURLDetector.urlAt(
                    col: pos.col,
                    row: pos.row,
                    cols: terminal.cols,
                    lineText: closures.lineText,
                    cellPayload: closures.cellPayload,
                    allowedSchemes: allowedSchemes
                ) else { return nil }
            return URL(string: url)
        }

        /// Whether the given point lies on a URL we want to intercept (any of
        /// `allowedSchemes`). Used to suppress the mouse-mode press so terminal
        /// apps (e.g. Claude Code) don't act on the click before our
        /// `handleURLClick` runs in `mouseUp` — e.g. opening the URL in the
        /// system default browser via `open(1)`, which would race past the
        /// `browserLinkBehavior` prompt.
        fileprivate func isClickOnInterceptableURL(
            at point: NSPoint,
            allowedSchemes: Set<String>,
            includePaths: Bool = true
        ) -> Bool {
            (includePaths && fileLink(at: point) != nil) || url(at: point, allowedSchemes: allowedSchemes) != nil
        }

        fileprivate func fileLink(at point: NSPoint) -> TerminalFileLink? {
            guard onOpenPath != nil, let pos = gridPosition(for: point) else { return nil }
            let terminal = terminalView.getTerminal()
            let row = terminal.buffer.yDisp + pos.row
            return currentFileLinks().first { $0.contains(column: pos.col, row: row) }
        }

        private func currentFileLinks() -> [TerminalFileLink] {
            guard onOpenPath != nil else { return [] }
            return fileLinkSnapshot.links(terminal: terminalView.getTerminal(), cellPayload: {
                [payloadCache] in payloadCache.cellPayload(col: $0, absoluteRow: $1)
            })
        }

        /// Opens a URL by giving `onOpenURL` first chance to handle it. Falls
        /// back to the `URLOpener` dependency (`NSWorkspace.shared.open` in
        /// production, a file-backed log in E2E tests) when the callback is
        /// absent or declines to handle the URL, unless the user chose Host.
        fileprivate func openURL(_ url: URL, behaviorOverride: BrowserLinkBehavior? = nil) {
            guard !url.isFileURL else { return }
            if onOpenURL?(url, behaviorOverride) == true || behaviorOverride == .alwaysInApp {
                return
            }
            @Dependency(URLOpener.self) var urlOpener
            urlOpener.openInDefaultBrowser(url)
        }

        // MARK: - URL Underlines

        /// Scans visible rows for URLs and draws persistent underline decorations.
        /// Called when terminal content changes or scrolls.
        ///
        /// File paths remain interactive in mouse mode; ordinary web URLs keep
        /// the existing terminal-owned mouse behavior.
        ///
        /// Note: this wrapper view doesn't subclass `TerminalView`, so it has no
        /// `mouseModeChanged` override. Existing underlines are cleared on the
        /// next layout pass (`rangeChanged`/`scrolled`), unlike iOS which
        /// repaints immediately. In practice TUIs always redraw when toggling
        /// mouse tracking, so the latency isn't user-visible.
        private func updateURLUnderlinesIfNeeded() {
            guard isVisibleForURLUnderlines else { return }
            let terminal = terminalView.getTerminal()
            let signature = currentURLUnderlineLayoutSignature
            let contentNeedsRefresh = renderedURLContentGeneration != urlContentGeneration
            let layoutNeedsRefresh = renderedURLLayoutSignature != signature
            guard contentNeedsRefresh || layoutNeedsRefresh else { return }
            lastMouseGridPosition = nil
            renderedURLContentGeneration = urlContentGeneration
            renderedURLLayoutSignature = signature
            urlUnderlineRefreshCount += 1

            var descriptors: [URLUnderlineDescriptor] = []
            if cellSize.width > 0, cellSize.height > 0 {
                if onOpenPath != nil {
                    let start = terminal.buffer.yDisp
                    let links = currentFileLinks()
                    for span in links.flatMap(\.spans) where (start..<(start + terminal.rows)).contains(span.row) {
                        let frame = CGRect(
                            x: CGFloat(span.columns.lowerBound) * cellSize.width - horizontalOffset,
                            y: terminalView.frame.height - CGFloat(span.row - start + 1) * cellSize.height,
                            width: CGFloat(span.columns.count) * cellSize.width,
                            height: 1
                        )
                        descriptors.append(URLUnderlineDescriptor(frame: frame, isFileLink: true))
                    }
                }
                if !isMouseModeActive {
                    urlRowCache.retainViewportRows(in: 0..<terminal.rows)
                    let closures = urlClosures(for: terminal)
                    for row in 0..<terminal.rows {
                        guard let line = terminal.getLine(row: row) else { continue }
                        let urls = urlRowCache.urls(
                            forViewportRow: row,
                            absoluteRow: terminal.buffer.yDisp + row,
                            line: line,
                            cols: terminal.cols
                        ) {
                            TerminalURLDetector.detectURLs(
                                row: row,
                                cols: terminal.cols,
                                lineText: closures.lineText,
                                cellPayload: closures.cellPayload
                            )
                        }
                        for url in urls {
                            let frame = CGRect(
                                x: CGFloat(url.startCol) * cellSize.width - horizontalOffset,
                                y: terminalView.frame.height - CGFloat(row + 1) * cellSize.height,
                                width: CGFloat(url.endCol - url.startCol) * cellSize.width,
                                height: 2
                            )
                            descriptors.append(URLUnderlineDescriptor(frame: frame, isFileLink: false))
                        }
                    }
                }
            }

            if descriptors == renderedURLUnderlineDescriptors, urlUnderlineLayers.count == descriptors.count {
                return
            }

            renderedURLUnderlineDescriptors = descriptors
            urlUnderlineLayerRebuildCount += 1

            for layer in urlUnderlineLayers {
                layer.removeFromSuperlayer()
            }
            urlUnderlineLayers.removeAll(keepingCapacity: true)
            guard !descriptors.isEmpty else { return }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            let fileLinkColor = NSColor.linkColor.withAlphaComponent(0.6).cgColor
            let webLinkColor = NSColor.linkColor.withAlphaComponent(0.9).cgColor
            for descriptor in descriptors {
                let underline = CALayer()
                underline.backgroundColor = descriptor.isFileLink ? fileLinkColor : webLinkColor
                underline.frame = descriptor.frame
                terminalView.layer?.addSublayer(underline)
                urlUnderlineLayers.append(underline)
            }
        }

        private func cancelURLUnderlineUpdate() {
            urlUnderlineUpdateTask?.cancel()
            urlUnderlineUpdateTask = nil
        }

        func handleURLUnderlineVisibilityChanged() {
            if isVisibleForURLUnderlines {
                scheduleURLUnderlineUpdate()
            } else {
                cancelURLUnderlineUpdate()
            }
        }

        /// Terminal output changes link decorations, not view geometry. Scheduling
        /// the scan directly avoids turning every output chunk into a full AppKit /
        /// SwiftUI layout pass while still coalescing bursts on the main run loop.
        private func scheduleURLUnderlineUpdate(contentChanged: Bool = false) {
            if contentChanged {
                urlContentGeneration &+= 1
            }
            guard isVisibleForURLUnderlines else {
                cancelURLUnderlineUpdate()
                return
            }
            guard urlUnderlineUpdateTask == nil else { return }
            let contentNeedsRefresh = renderedURLContentGeneration != urlContentGeneration
            let layoutNeedsRefresh = renderedURLLayoutSignature != currentURLUnderlineLayoutSignature
            guard contentNeedsRefresh || layoutNeedsRefresh else { return }
            urlUnderlineUpdateTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: Self.urlUnderlineRefreshInterval)
                } catch {
                    return
                }
                guard let self else { return }
                self.urlUnderlineUpdateTask = nil
                self.updateURLUnderlinesIfNeeded()
            }
        }

        private var currentURLUnderlineLayoutSignature: URLUnderlineLayoutSignature {
            let terminal = terminalView.getTerminal()
            return URLUnderlineLayoutSignature(
                columns: terminal.cols,
                rows: terminal.rows,
                displayRow: terminal.buffer.yDisp,
                cellSize: cellSize,
                terminalFrame: terminalView.frame,
                boundsSize: bounds.size,
                horizontalOffset: horizontalOffset,
                mouseModeActive: isMouseModeActive
            )
        }

        // MARK: - Horizontal Scrolling

        @objc
        private func horizontalScrollerActivated() {
            guard let scroller = horizontalScroller else { return }
            let maxOffset = terminalWidth - bounds.width

            switch scroller.hitPart {
            case .knob,
                 .knobSlot where maxOffset > 0:
                horizontalOffset = scroller.doubleValue * maxOffset
                updateTerminalPosition()
            case .decrementPage:
                scrollHorizontally(by: -bounds.width * 0.9)
            case .incrementPage:
                scrollHorizontally(by: bounds.width * 0.9)
            default:
                break
            }
        }

        private func scrollHorizontally(by delta: CGFloat) {
            let maxOffset = terminalWidth - bounds.width
            guard maxOffset > 0 else { return }

            horizontalOffset = max(0, min(maxOffset, horizontalOffset + delta))
            updateTerminalPosition()
            updateHorizontalScroller()
        }

        private func updateTerminalPosition() {
            var frame = terminalView.frame
            frame.origin.x = -horizontalOffset
            terminalView.frame = frame
            scheduleURLUnderlineUpdate()
        }

        private func updateHorizontalScroller() {
            guard let scroller = horizontalScroller else { return }
            let maxOffset = terminalWidth - bounds.width
            let needsScroll = maxOffset > 0

            scroller.isEnabled = needsScroll
            scroller.alphaValue = needsScroll ? 1 : 0
            scroller.knobProportion = needsScroll ? bounds.width / terminalWidth : 1
            if needsScroll {
                scroller.doubleValue = horizontalOffset / maxOffset
            }
        }

        func setTerminalSize(_ size: NSSize) {
            terminalWidth = size.width
            // When dimensions are locked (tmux pane), use the optimal height
            // to avoid triggering SwiftTerm's processSizeChange which would
            // recalculate rows and corrupt the terminal buffer. Keep a fitting
            // terminal top-aligned, but bottom-align an overflowing terminal so
            // the prompt/cursor on its final row cannot be clipped.
            let height: CGFloat
            let originY: CGFloat
            if lockedDimensions != nil {
                height = size.height
                originY = lockedTerminalOriginY(for: height)
            } else {
                height = bounds.height
                originY = 0
            }
            terminalView.frame = NSRect(x: -horizontalOffset, y: originY, width: size.width, height: height)

            let maxOffset = max(0, terminalWidth - bounds.width)
            if horizontalOffset > maxOffset {
                horizontalOffset = maxOffset
                updateTerminalPosition()
            }
            updateHorizontalScroller()
            scheduleURLUnderlineUpdate()
        }

        // MARK: - Layout

        override func layout() {
            super.layout()
            if let scroller = horizontalScroller {
                let h = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay)
                scroller.frame = NSRect(x: 0, y: 0, width: bounds.width, height: h)
            }
            // When dimensions are locked, don't change the terminal frame
            // height — this triggers SwiftTerm's processSizeChange which
            // corrupts the buffer. Re-anchor the fixed-height canvas whenever
            // the viewer layout changes.
            if lockedDimensions == nil {
                terminalView.frame.size.height = bounds.height
            } else {
                terminalView.frame.origin.y = lockedTerminalOriginY(
                    for: terminalView.frame.size.height
                )
            }
            updateHorizontalScroller()
            scheduleURLUnderlineUpdate()
            onResize?(frame.size)
        }

        /// AppKit clips subviews to this wrapper's bounds. Preserve the host's
        /// fixed terminal grid while ensuring its last row remains visible when
        /// the viewer has less vertical space than the host.
        private func lockedTerminalOriginY(for terminalHeight: CGFloat) -> CGFloat {
            max(0, bounds.height - terminalHeight)
        }

        // MARK: - TerminalView Forwarding

        var font: NSFont {
            get { terminalView.font }
            set {
                terminalView.font = newValue
                cachedCellSize = nil
                scheduleURLUnderlineUpdate()
            }
        }

        var customBlockGlyphs: Bool {
            get { terminalView.customBlockGlyphs }
            set { terminalView.customBlockGlyphs = newValue }
        }

        func applyTheme(_ theme: TerminalTheme) {
            guard appliedTheme != theme else { return }

            let palette = theme.palette
            terminalView.installColors(palette.swiftTermANSIColors)
            nativeForegroundColor = palette.foreground.nativeColor
            nativeBackgroundColor = palette.background.nativeColor
            richCopyANSIColors = palette.nativeANSIColors
            appliedTheme = theme
            updateExplicitColorTransform()
        }

        private func updateExplicitColorTransform() {
            guard let palette = appliedTheme?.palette, scrollingPluginID == "codex" else {
                terminalView.explicitColorTransform = nil
                return
            }
            terminalView.explicitColorTransform = { color, foreground, inverse in
                guard let color = color.usingColorSpace(.sRGB) else { return color }
                let rgb = TerminalRGB(hex: UInt32((color.redComponent * 255).rounded()) << 16
                    | UInt32((color.greenComponent * 255).rounded()) << 8 | UInt32((color.blueComponent * 255).rounded()))
                return CodexTerminalColorAdaptation.color(rgb, foreground: foreground, inverse: inverse, palette: palette).nativeColor
            }
        }

        var nativeForegroundColor: NSColor {
            get { terminalView.nativeForegroundColor }
            set { terminalView.nativeForegroundColor = newValue }
        }

        var nativeBackgroundColor: NSColor {
            get { terminalView.nativeBackgroundColor }
            set {
                terminalView.nativeBackgroundColor = newValue
                layer?.backgroundColor = newValue.cgColor
            }
        }

        func getTerminal() -> Terminal {
            terminalView.getTerminal()
        }

        func changeScrollback(_ lineLimit: Int?) {
            terminalView.changeScrollback(lineLimit)
        }

        // MARK: - Accessibility

        override func accessibilityValue() -> Any? {
            let terminal = terminalView.getTerminal()
            var lines: [String] = []
            for row in 0..<terminal.rows {
                guard let line = terminal.getLine(row: row) else { continue }
                lines.append(line.translateToString(trimRight: true))
            }
            return lines.joined(separator: "\n")
        }

        override func accessibilityRole() -> NSAccessibility.Role? {
            .textArea
        }

        override func isAccessibilityElement() -> Bool {
            true
        }

        override func accessibilityIdentifier() -> String {
            terminalAccessibilityIdentifier ?? "terminal"
        }

        func feed(byteArray: ArraySlice<UInt8>) {
            isFeedingTerminalData = true
            defer {
                isFeedingTerminalData = false
                scheduleQuestionCheck()
            }
            terminalView.feed(byteArray: byteArray)
            extractAndClearPayloads(afterFeeding: byteArray)
            scheduleURLUnderlineUpdate(contentChanged: true)
        }

        func feedPreservingScroll(_ bytes: ArraySlice<UInt8>) {
            isFeedingTerminalData = true
            defer {
                isFeedingTerminalData = false
                scheduleQuestionCheck()
            }
            let savedPosition = scrollPosition
            // Consider "at bottom" if:
            // - Position >= 0.999 (actually at bottom)
            // - Position <= 0.001 (no scrollback yet, or at very top)
            let wasAtExtreme = savedPosition >= 0.999 || savedPosition <= 0.001
            terminalView.feed(byteArray: bytes)
            extractAndClearPayloads(afterFeeding: bytes)
            if preserveUserScroll, !wasAtExtreme {
                terminalView.scroll(toPosition: savedPosition)
            }
            scheduleURLUnderlineUpdate(contentChanged: true)
        }

        // MARK: - Codex question auto-expansion

        var canExpandCodexQuestions: Bool {
            questionExpansionBlockReason == nil
        }

        var questionExpansionBlockReason: String? {
            guard onExpandCodexQuestions != nil else { return "no-handler" }
            guard NSApp.isActive else { return "app-inactive" }
            guard let window, window.isKeyWindow else { return "window-not-key" }
            guard window.firstResponder === terminalView else { return "terminal-not-focused" }
            guard !isEffectivelyHidden, !isEditorActive else { return "terminal-hidden-or-editor" }
            guard !terminalView.hasMarkedText() else { return "composing-text" }
            guard NSEvent.pressedMouseButtons == 0 else { return "mouse-down" }
            guard terminalView.getSelection()?.isEmpty != false else { return "text-selected" }
            guard !terminalView.canScroll || terminalView.scrollPosition == 1 else { return "scrollback" }
            return nil
        }

        var currentQuestionPrompt: CodexQuestionPrompt? {
            try? CodexQuestionPrompt(terminal: getTerminal())
        }

        private var isQuestionFrameComplete: Bool {
            !isFeedingTerminalData && !getTerminal().synchronizedOutputActive
        }

        fileprivate func scheduleQuestionCheck(delay: Duration = .milliseconds(350)) {
            guard isQuestionFrameComplete, questionCheckTask == nil, onExpandCodexQuestions != nil else { return }
            if let check = deferredQuestionCheck {
                deferredQuestionCheck = nil
                questionCheckTask = Task { @MainActor [weak self] in
                    await self?.performQuestionCheck(check)
                }
                return
            }
            let candidate: CodexQuestionPrompt
            do {
                candidate = try CodexQuestionPrompt(terminal: getTerminal())
            } catch {
                reportQuestionCheck(error.rawValue, count: nil)
                return
            }
            if let reason = questionExpansionBlockReason {
                reportQuestionCheck(reason, count: candidate.count)
                return
            }
            guard candidate.count != lastQuestionCount else {
                reportQuestionCheck("already-handled", count: candidate.count)
                return
            }
            reportQuestionCheck("scheduled", count: candidate.count)
            let check = QuestionCheck(
                id: UUID(), prompt: candidate, questionID: codexQuestionID,
                inputRevision: questionInputRevision
            )
            questionCheckID = check.id
            questionCheckTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                await self?.performQuestionCheck(check)
            }
        }

        private func performQuestionCheck(_ check: QuestionCheck) async {
            guard !Task.isCancelled, questionCheckID == check.id else { return }
            // The deadline may fall inside a synchronized redraw. Wait for its
            // completion event without restarting the 350 ms stability window.
            guard isQuestionFrameComplete else {
                questionCheckTask = nil
                deferredQuestionCheck = check
                reportQuestionCheck("waiting-for-frame", count: check.prompt.count)
                return
            }
            var shouldRecheck = true
            defer {
                if questionCheckID == check.id {
                    questionCheckTask = nil
                    questionCheckID = nil
                    if shouldRecheck {
                        scheduleQuestionCheck()
                    }
                }
            }
            guard
                questionInputRevision == check.inputRevision,
                canExpandCodexQuestions, currentQuestionPrompt == check.prompt
            else { return }
            let handled = await onExpandCodexQuestions?(check.prompt.count, check.questionID) ?? false
            guard !Task.isCancelled, questionCheckID == check.id else { return }
            reportQuestionCheck(handled ? "acknowledged" : "not-acknowledged", count: check.prompt.count)
            if handled {
                lastQuestionCount = check.prompt.count
            }
            // No timer loop after a rejected attempt. Later native output
            // or eligibility changes can retry the same queue.
            shouldRecheck = handled || (isQuestionFrameComplete && currentQuestionPrompt != check.prompt)
        }

        private func reportQuestionCheck(_ reason: String, count: Int?) {
            let diagnostic = "\(reason):\(count ?? -1)"
            guard diagnostic != lastQuestionDiagnostic else { return }
            lastQuestionDiagnostic = diagnostic
            let paneID = terminalAccessibilityIdentifier ?? "unknown"
            Self.questionLogger.notice("Mac question check: pane=\(paneID, privacy: .public) count=\(count ?? -1) reason=\(reason, privacy: .public)")
        }

        func stopQuestionChecks() {
            cancelQuestionCheck()
            onExpandCodexQuestions = nil
        }

        private func cancelQuestionCheck() {
            questionCheckTask?.cancel()
            questionCheckTask = nil
            questionCheckID = nil
            deferredQuestionCheck = nil
        }

        func scroll(toPosition position: Double) {
            terminalView.scroll(toPosition: position)
        }

        var scrollPosition: Double {
            terminalView.scrollPosition
        }

        /// Returns the optimal frame size for the current terminal dimensions.
        func getOptimalFrameSize() -> NSRect {
            terminalView.getOptimalFrameSize()
        }
    }

    // MARK: - TerminalActions

    extension InteractiveTerminalView: @preconcurrency TerminalActions { }

    // MARK: - TerminalViewDelegate

    extension InteractiveTerminalView: @preconcurrency TerminalViewDelegate {
        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            guard !isEffectivelyHidden else { return }
            // Defense-in-depth: DA queries are stripped from the feed in PipePaneReader,
            // but catch any remaining auto-responses (cursor position reports, terminal
            // parameter reports) that SwiftTerm may still generate.
            if TerminalResponseFilter.isTerminalResponse(data) {
                return
            }

            // Mouse escape sequences (SGR, X10) can't be parsed by TmuxKey.from(bytes:)
            // because the CSI parser doesn't handle private-use parameter prefixes like '<'.
            // Send them as raw bytes to tmux via send-keys -H.
            // Drop unsolicited motion events (bit 5 set) — SwiftTerm's tracking areas generate
            // these even though the overlay doesn't forward mouseMoved, and some apps
            // misinterpret them as click events.
            if TerminalResponseFilter.isMouseEscapeSequence(data) {
                if forwardedMouseButton == nil, TerminalResponseFilter.isMouseMotionEvent(data) {
                    return
                }
                // SwiftTerm's legacy release encoder discards the button number.
                // Restore it only for an explicitly forwarded SGR release; retain
                // its coordinates (including SGR pixels) and other wire formats.
                if
                    let button = forwardedMouseButton, data.starts(with: [0x1B, 0x5B, 0x3C]), data.last == 0x6D,
                    let separator = data.firstIndex(of: 0x3B) {
                    var packet = Data("\u{1b}[<\(button)".utf8)
                    packet.append(contentsOf: data[separator...])
                    onRawInput?(packet)
                } else {
                    onRawInput?(Data(data))
                }
                return
            }

            // Convert raw bytes to TmuxKey representations
            let keys = TmuxKey.from(bytes: Data(data))
            guard !keys.isEmpty else { return }
            sendUserInput(keys)
        }

        func scrolled(source: TerminalView, position: Double) {
            scheduleURLUnderlineUpdate()
            scheduleQuestionCheck()
        }

        func setTerminalTitle(source: TerminalView, title: String) {
            let stableTitle = TerminalTitleStabilizer.stabilize(title)
            guard stableTitle != lastReportedTitle else { return }
            lastReportedTitle = stableTitle
            onTitleChange?(stableTitle)
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            // When dimensions are locked (connected to a tmux pane), SwiftTerm's
            // processSizeChange may recalculate rows from the frame height after
            // a layout pass, overriding our locked dimensions. Re-apply them here.
            if
                let locked = lockedDimensions,
                newCols != locked.cols || newRows != locked.rows {
                source.getTerminal().resize(cols: locked.cols, rows: locked.rows)
            }
        }

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
            // No-op
        }

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if link.hasPrefix("repo:") {
                if let path = RepositoryFileLink.path(linkTarget: link) {
                    onOpenPath?(path, [])
                }
                return
            }
            guard let url = URL(string: link) else { return }
            // In mouse mode the matching mouseDown/mouseUp carve-out already
            // suppresses + intercepts the click before SwiftTerm gets a chance
            // to fire this delegate, so reaching here in mouse mode means a
            // non-mouse hyperlink activation (e.g. keyboard) — open through
            // the same path as normal mode.
            openURL(url)
        }

        func bell(source: TerminalView) {
            NSSound.beep()
        }

        func clipboardCopy(source: TerminalView, content: Data) {
            if let string = String(data: content, encoding: .utf8) {
                let trimmed = InteractiveTerminalView.trimTrailingWhitespacePerLine(string)
                @Dependency(ClipboardClient.self) var clipboard
                clipboard.setString(trimmed)
            }
        }

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
            scheduleURLUnderlineUpdate(contentChanged: true)
        }

        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {
            // No-op - iTerm2 specific sequences not needed
        }
    }

    // MARK: - Rich Text Copy Helpers

    /// Maps SwiftTerm `Attribute.Color` values to `NSColor` for rich text copy.
    ///
    /// Builds an in-memory ANSI 256-color palette matching SwiftTerm's default
    /// `terminalAppColors` base with the standard 6×6×6 cube and greyscale ramp.
    struct TerminalColorMapper {
        let defaultFg: NSColor
        let defaultBg: NSColor
        private let palette: [NSColor]

        init(defaultFg: NSColor, defaultBg: NSColor, base16: [NSColor]) {
            self.defaultFg = defaultFg
            self.defaultBg = defaultBg
            self.palette = Self.buildPalette(base16: base16)
        }

        func mapColor(_ color: Attribute.Color, isFg: Bool, isBold: Bool) -> NSColor {
            switch color {
            case .defaultColor:
                return isFg ? defaultFg : defaultBg
            case .defaultInvertedColor:
                return isFg ? defaultBg : defaultFg
            case let .ansi256(code):
                // Bold text with standard colors (0-7) uses bright variants (8-15)
                let idx = (code < 8 && isBold) ? Int(code) + 8 : Int(code)
                return palette[min(idx, 255)]
            case let .trueColor(r, g, b):
                return NSColor(
                    srgbRed: CGFloat(r) / 255,
                    green: CGFloat(g) / 255,
                    blue: CGFloat(b) / 255,
                    alpha: 1
                )
            }
        }

        /// Builds the 256-color ANSI palette from the selected theme's base colors.
        private static func buildPalette(base16: [NSColor]) -> [NSColor] {
            var colors = base16

            // 216 color cube (indices 16-231)
            let v: [CGFloat] = [0x00, 0x5F, 0x87, 0xAF, 0xD7, 0xFF].map { CGFloat($0) / 255 }
            for i in 0..<216 {
                colors.append(NSColor(
                    srgbRed: v[(i / 36) % 6],
                    green: v[(i / 6) % 6],
                    blue: v[i % 6],
                    alpha: 1
                ))
            }

            // 24 greyscale (indices 232-255)
            for i in 0..<24 {
                let c = CGFloat(8 + i * 10) / 255
                colors.append(NSColor(srgbRed: c, green: c, blue: c, alpha: 1))
            }

            return colors
        }
    }

    /// Resolves terminal `CharacterStyle` flags to the appropriate `NSFont` variant.
    struct TerminalFontMapper {
        let normal: NSFont
        let bold: NSFont
        let italic: NSFont
        let boldItalic: NSFont

        init(base: NSFont) {
            let fm = NSFontManager.shared
            self.normal = base
            self.bold = fm.convert(base, toHaveTrait: .boldFontMask)
            self.italic = fm.convert(base, toHaveTrait: .italicFontMask)
            self.boldItalic = fm.convert(base, toHaveTrait: [.boldFontMask, .italicFontMask])
        }

        func font(for style: CharacterStyle) -> NSFont {
            let isBold = style.contains(.bold)
            let isItalic = style.contains(.italic)
            if isBold && isItalic {
                return boldItalic
            }
            if isBold {
                return bold
            }
            if isItalic {
                return italic
            }
            return normal
        }
    }
#endif
