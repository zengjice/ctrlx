enum TerminalCursorTapNavigation {
    /// Keep multi-tap selection routing and the legacy same-row shortcut
    /// independent of the stronger region test used by cross-row navigation.
    static func isInputRow(
        inputEnabled: Bool,
        inputFocused: Bool,
        mouseModeActive: Bool,
        displayRow: Int,
        liveDisplayRow: Int,
        cursorRow: Int,
        tappedRow: Int
    ) -> Bool {
        inputEnabled && inputFocused && !mouseModeActive
            && displayRow == liveDisplayRow && tappedRow == cursorRow
    }

    /// Returns the number of logical cursor steps needed to reach a tapped
    /// terminal column. Positive values move right; negative values move left.
    /// Width-zero cells are the trailing half of wide glyphs and must not
    /// produce an extra arrow key.
    static func signedStepCount(
        cursorColumn: Int,
        tappedColumn: Int,
        cellWidths: [Int]
    ) -> Int {
        let cursor = min(max(0, cursorColumn), cellWidths.count)
        let target = min(max(0, tappedColumn), cellWidths.count)
        guard cursor != target else { return 0 }

        let lower = min(cursor, target)
        let upper = max(cursor, target)
        let steps = cellWidths[lower..<upper].reduce(into: 0) { count, width in
            if width > 0 {
                count += 1
            }
        }
        return target > cursor ? steps : -steps
    }
}

#if os(iOS)
    import CtrlxCommon
    import CtrlxCore
    import CtrlxNetworking
    import Dependencies
    import OSLog
    import SwiftTerm
    import UIKit

    // MARK: - Interactive Terminal View

    /// A terminal view that accepts keyboard input and forwards it via a callback.
    ///
    /// Features:
    /// - `canBecomeFirstResponder` controlled by `inputEnabled` property
    /// - Implements `TerminalViewDelegate` to capture typed characters
    /// - Converts raw bytes to `TmuxKey` representations for relay transmission
    /// - Lets SwiftTerm preserve its authoritative scrollback position
    /// - URL taps and long presses ask the containing view to choose a destination
    ///
    /// Usage:
    /// ```swift
    /// let terminal = InteractiveTerminalView(frame: .zero, font: font)
    /// terminal.onInput = { keys in
    ///     await relayClient.sendCommand(SendKeystroke(keys), paneId: paneId)
    /// }
    /// ```
    final class InteractiveTerminalView: TerminalView {
        private var appliedTheme: TerminalTheme?
        private var inputCursorStyle = TerminalInputCursorStyle()
        private var terminalCaretColor: UIColor?
        private var selectionOutput = TerminalSelectionOutput()

        func applyTheme(_ theme: TerminalTheme) {
            guard appliedTheme != theme else { return }
            restoreTerminalCursor()
            let palette = theme.palette
            installColors(palette.swiftTermANSIColors)
            nativeForegroundColor = palette.foreground.nativeColor
            nativeBackgroundColor = palette.background.nativeColor
            layer.backgroundColor = palette.background.nativeColor.cgColor
            caretColor = palette.foreground.nativeColor
            caretTextColor = palette.background.nativeColor
            appliedTheme = theme
            updateExplicitColorTransform()
            updateInputCursor()
        }

        private func restoreTerminalCursor() {
            let previousStyle = getTerminal().options.cursorStyle
            inputCursorStyle.restore(in: getTerminal())
            if let terminalCaretColor {
                caretColor = terminalCaretColor
                self.terminalCaretColor = nil
            }
            refreshCursorStyle(ifChangedFrom: previousStyle)
        }

        private func updateInputCursor() {
            let previousStyle = getTerminal().options.cursorStyle
            let isEditing = inputEnabled && keyboardRequested && inputProxy.isFirstResponder
                && window != nil && !inputFocusUpdates.isInvalidated
            inputCursorStyle.update(in: getTerminal(), isEditing: isEditing)
            if isEditing {
                if terminalCaretColor == nil {
                    terminalCaretColor = caretColor
                }
                if caretColor != tintColor {
                    caretColor = tintColor
                }
            } else if let terminalCaretColor {
                caretColor = terminalCaretColor
                self.terminalCaretColor = nil
            }
            refreshCursorStyle(ifChangedFrom: previousStyle)
        }

        private func refreshCursorStyle(ifChangedFrom previousStyle: CursorStyle) {
            guard !isFeedingTerminalData, previousStyle != getTerminal().options.cursorStyle else { return }
            // An empty feed schedules SwiftTerm's cursor geometry refresh.
            feedPreservingSelection([])
        }

        private func feedPreservingSelection(_ bytes: ArraySlice<UInt8>) {
            // SwiftTerm clears local selection on every iOS feed when mouse
            // reporting is allowed, even for output outside the selected text.
            let reportsMouse = allowMouseReporting
            if selectionActive {
                allowMouseReporting = false
            }
            defer { allowMouseReporting = reportsMouse }
            feed(byteArray: bytes)
        }

        override func tintColorDidChange() {
            super.tintColorDidChange()
            guard didFinishInit else { return }
            updateInputCursor()
        }

        private func updateExplicitColorTransform() {
            guard let palette = appliedTheme?.palette, scrollingPluginID == "codex" else {
                explicitColorTransform = nil
                return
            }
            explicitColorTransform = { color, foreground, inverse in
                var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
                guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return color }
                let rgb = TerminalRGB(hex: UInt32((red * 255).rounded()) << 16
                    | UInt32((green * 255).rounded()) << 8 | UInt32((blue * 255).rounded()))
                return CodexTerminalColorAdaptation.color(rgb, foreground: foreground, inverse: inverse, palette: palette).nativeColor
            }
        }

        /// Callback invoked when the user types. The keys are ready for relay transmission.
        /// Marked @MainActor for Swift 6 strict concurrency safety.
        var onInput: (@MainActor ([TmuxKey]) -> Void)?

        /// Callback invoked for raw escape sequences (e.g., SGR mouse events) that must be
        /// sent to tmux as-is, bypassing TmuxKey conversion.
        var onRawInput: (@MainActor (Data) -> Void)?
        /// Optional bounded channel for inertial mouse-scroll events so stopping
        /// coasting drops queued momentum packets without disturbing keys/paste.
        var onMomentumScrollInput: (@MainActor (Data) -> Void)?
        /// Invoked whenever mouse-scroll coasting is cancelled so the debouncer
        /// drops any unsent momentum ticks immediately.
        var onCancelMomentumScroll: (@MainActor () -> Void)?
        /// Invalidate pending voice input before an IME candidate commits bytes.
        var onCompositionStart: (@MainActor () -> Void)?
        var onPasteText: (@MainActor (String) -> Void)?
        var onPasteImage: (@MainActor (ClipboardImage?) -> Void)?
        var onPasteNote: (@MainActor (RoomNoteContent) -> Void)?
        var onPasteFailure: (@MainActor (String) -> Void)?
        var onOpenPath: (@MainActor (String) -> Void)?
        var onFileLinkActions: (@MainActor (String) -> Void)?
        var onOpenURL: (@MainActor (URL) -> Void)?

        @Dependency(ClipboardClient.self) private var clipboard

        /// Sends a guarded intent through the pane's ordered input queue, never
        /// raw Shift+Left. False means the stream is not currently ready.
        var onExpandCodexQuestions: (@MainActor (Int, @escaping @MainActor (Bool) -> Void) -> Bool)?
        var codexQuestionID: String? {
            didSet {
                guard oldValue != codexQuestionID else { return }
                questionExpansion.updateQuestionID(codexQuestionID)
                lastQuestionDiagnostic = nil
                scheduleQuestionCheck()
            }
        }

        private static let questionLogger = Logger(subsystem: "com.jicezeng.ctrlx", category: "CodexQuestions")
        private var lastQuestionDiagnostic: String?
        private var isFeedingTerminalData = false
        var questionExpansionEnabled = false {
            didSet {
                guard oldValue != questionExpansionEnabled else { return }
                scheduleQuestionCheck()
            }
        }

        private lazy var questionExpansion = TerminalCodexQuestionExpansion(
            isFrameComplete: { [weak self] in
                guard let self else { return false }
                return !isFeedingTerminalData && !getTerminal().synchronizedOutputActive
            },
            readPrompt: { [weak self] in
                guard let self else { return nil }
                let prompt: CodexQuestionPrompt?
                let recognitionReason: String
                do throws(CodexQuestionPrompt.RecognitionError) {
                    prompt = try CodexQuestionPrompt(terminal: getTerminal())
                    recognitionReason = "eligible"
                } catch {
                    prompt = nil
                    recognitionReason = error.rawValue
                }
                let blockReason = questionExpansionBlockReason
                let reason = blockReason ?? recognitionReason
                if lastQuestionDiagnostic != reason {
                    lastQuestionDiagnostic = reason
                    let terminal = getTerminal()
                    Self.questionLogger.notice("iOS question check: reason=\(reason, privacy: .public) cursor=\(terminal.buffer.x),\(terminal.buffer.y) grid=\(terminal.cols)x\(terminal.rows)")
                }
                return blockReason == nil ? prompt : nil
            },
            enqueue: { [weak self] count, completion in self?.onExpandCodexQuestions?(count, completion) ?? false }
        )

        var scrollingPluginID: String? {
            didSet {
                if oldValue != scrollingPluginID {
                    cancelMouseScroll()
                    updateExplicitColorTransform()
                }
            }
        }

        /// Callback invoked when the terminal title changes (via OSC 0 or OSC 2 escape sequences).
        var onTitleChange: (@MainActor (String) -> Void)?

        /// Optional live stream-session token provider wired by `TerminalStreamContainerView`.
        /// When set, accessory key sends and auto-repeat require an active matching token so
        /// atomic resets or stream reconnects abort stale holds immediately (P1-3).
        var inputSessionTokenProvider: (@MainActor () -> UUID?)?

        /// Controls whether the terminal can accept keyboard input.
        /// When false, tapping the terminal won't show the keyboard.
        /// Use `updateInput(isEnabled:keyboardRequested:)` to control this.
        private(set) var inputEnabled = false
        var onKeyboardRequest: ((Bool) -> Void)?
        var onInputPresentationChange: (() -> Void)?

        var isInputPresentationReady: Bool {
            !inputFocusUpdates.isInvalidated
                && (!inputEnabled || (inputProxy.isFirstResponder && inputAccessoryView?.window != nil))
        }

        /// Content coordinates; converting through UIScrollView accounts for
        /// inner scrollback and the passive canvas's bottom alignment.
        var liveCursorRect: CGRect? {
            let terminal = getTerminal()
            guard
                !terminal.isCurrentBufferAlternate, terminal.isCursorVisible,
                !canScroll || scrollPosition == 1 else { return nil }
            // At the live tail, the top visible row is the active screen's
            // first row. History scrolling deliberately does not follow it.
            let row = terminal.getTopVisibleRow() + terminal.getCursorLocation().y
            let cellHeight = getOptimalFrameSize().height / CGFloat(terminal.rows)
            return CGRect(x: 0, y: CGFloat(row) * cellHeight, width: 1, height: cellHeight)
        }

        private(set) lazy var inputFocusUpdates = TerminalInputFocusUpdates { [weak self] state in
            self?.applyInputPresentation(state) ?? false
        }

        /// A transparent input view hides the software keyboard while keeping
        /// UIKit's input accessory (Esc/Ctrl/Tab/arrows) attached to the responder.
        /// Matching the accessory's height leaves one shortcut-row of breathing
        /// room below the controls instead of pinning them to the screen edge.
        private lazy var hiddenKeyboardView: UIView = {
            let accessoryHeight = inputAccessoryView?.bounds.height
                ?? (TerminalInputControlMetrics.buttonHeight + 8)
            let view = UIView(
                frame: CGRect(x: 0, y: 0, width: 0, height: accessoryHeight)
            )
            view.backgroundColor = .clear
            return view
        }()

        private(set) var keyboardRequested = false
        private var inputViewBeforeExtendedKeyboard: UIView?
        private var hasSavedInputViewBeforeExtendedKeyboard = false
        private var cursorNavigation = TerminalCursorNavigation()
        private var isSendingCursorNavigation = false
        private var isForwardingProxyInput = false
        /// Only non-nil during synchronous SwiftTerm mouse encoding. Keep both
        /// halves of a click in one raw batch, never in the text-key converter.
        private var mouseTapBytes: Data?

        struct ToolbarKeyResolution: Equatable {
            let keys: [TmuxKey]
            let didConsumeModifier: Bool
            let shouldSuppressRepeat: Bool
        }

        var ctrlxAccessory: CtrlxTerminalAccessory? {
            inputAccessoryView as? CtrlxTerminalAccessory
        }

        var activeModifierState: TerminalModifierState {
            TerminalModifierState(
                control: (ctrlxAccessory?.controlModifier ?? false) || controlModifier,
                alt: (ctrlxAccessory?.altModifier ?? false) || metaModifier
            )
        }

        /// UIKit keyboard/IME state belongs to a native shadow editor. The
        /// terminal remains the renderer and byte encoder; the editor retains
        /// the context third-party keyboards expect and forwards only its delta.
        private lazy var inputProxy: TerminalInputProxyView = {
            let proxy = TerminalInputProxyView(frame: .zero)
            proxy.onInterceptModifiedText = { [weak self] text in
                self?.handleModifiedText(text) ?? false
            }
            proxy.onInterceptModifiedDeleteBackward = { [weak self] in
                self?.handleModifiedDeleteBackward() ?? false
            }
            proxy.onClearModifiersForCommittedEdit = { [weak self] in
                self?.clearModifiersState()
            }
            proxy.onInsertText = { [weak self] text in
                self?.insertCommittedProxyText(text)
            }
            proxy.onDeleteBackward = { [weak self] in
                self?.deleteCommittedProxyBackward()
            }
            proxy.onMoveCursor = { [weak self] steps in
                guard let self, steps != 0 else { return }
                forwardProxyInput {
                    clearModifiersState()
                    onInput?(Array(repeating: steps < 0 ? .left : .right, count: abs(steps)))
                }
            }
            proxy.onFocusChange = { [weak self] focused in
                if !focused {
                    self?.resetAccessoryInteractiveState()
                    self?.cancelCursorNavigation()
                    self?.cancelMouseScroll()
                    self?.cancelQuestionCheck()
                }
                self?.getTerminal().setTerminalFocus(focused)
                if focused {
                    self?.scheduleQuestionCheck()
                }
                self?.updateInputCursor()
            }
            proxy.onCompositionStart = { [weak self] in
                self?.clearModifiersState()
                self?.onCompositionStart?()
                self?.cancelCursorNavigation()
                self?.cancelMouseScroll()
                self?.cancelQuestionCheck()
            }
            proxy.inputAccessoryViewProvider = { [weak self] in
                self?.inputAccessoryView
            }
            proxy.inputViewProvider = { [weak self] in
                self?.inputView
            }
            return proxy
        }()

        /// Pan gesture used to synthesize SGR mouse scroll events when the host has
        /// tmux mouse mode enabled. Only begins when `isMouseModeActive` is true.
        private var mouseModePanGesture: UIPanGestureRecognizer?

        /// Outer scroll view's pan gesture (from `TerminalStreamContainerView`).
        /// Stored so we can require it to fail to ours when mouse mode is active —
        /// otherwise tall-terminal vertical scrolling would steal the drag.
        private weak var outerScrollPanGesture: UIPanGestureRecognizer?

        private var mouseScrollAccumulator = TerminalMouseScrollAccumulator()
        private var mouseScrollLocation: CGPoint = .zero
        private let bellFeedbackGenerator = UINotificationFeedbackGenerator()
        private var lastBellFeedbackAt: TimeInterval = 0
        var isSceneActive = true {
            didSet {
                if !isSceneActive {
                    resetAccessoryInteractiveState()
                    cancelMouseScroll()
                }
            }
        }

        private var isOwningSceneActive: Bool {
            guard isSceneActive else { return false }
            if let scene = window?.windowScene {
                return scene.activationState == .foregroundActive
            }
            return true
        }

        private lazy var mouseScrollAnimator = TerminalMouseScrollAnimator(
            emit: { [weak self] delta in
                guard let self, self.canCoastRemoteMouseScroll else { return false }
                self.emitMouseModeScrollEvents(deltaY: delta, at: self.mouseScrollLocation, isMomentum: true)
                return true
            },
            isSceneActive: { [weak self] in
                self?.isOwningSceneActive ?? false
            },
            onAbnormalStop: { [weak self] in
                self?.mouseScrollAccumulator.reset()
                self?.onCancelMomentumScroll?()
            }
        )

        /// Codex fullscreen TUI anchors wheel coordinates to the initial touch
        /// and scales 3 rows per wheel event.
        private var isCodexFullscreenScroll: Bool {
            TerminalMouseScroll.rowsPerEvent(
                pluginID: scrollingPluginID, alternateScreen: getTerminal().isCurrentBufferAlternate
            ) == 3
        }

        /// Any mouse-reporting TUI (Codex, Claude Code, vim, tmux copy-mode,
        /// htop, etc.) is eligible for interruptible inertial wheel coasting
        /// while live input is enabled and no local selection/history is active.
        private var canCoastRemoteMouseScroll: Bool {
            isOwningSceneActive && inputEnabled && window != nil && !isHidden && !selectionActive
                && !inputFocusUpdates.isInvalidated && usesRemoteMouseScrolling && isMouseModeActive
        }

        var isMouseScrollDecelerating: Bool {
            mouseScrollAnimator.isActive
        }

        /// Highlight layer shown over detected URL during long-press
        private var urlHighlightLayer: CALayer?
        private var urlUnderlineLayers: [CALayer] = []
        private var fileLinkSnapshot = TerminalFileLinkSnapshot()
        private var urlLongPressGesture: UILongPressGestureRecognizer?
        private var contentTapGesture: UITapGestureRecognizer?

        /// Cell size cached on first access to avoid recomputing CoreText
        /// measurements on every pan-gesture callback (60–120 Hz). The font
        /// is fixed at `init` so no invalidation is currently wired up; if a
        /// runtime font change is ever added, clear this from the setter.
        private var cachedCellSize: CGSize?

        /// OSC 8 hyperlink payload cache, mirrored from SwiftTerm cells before
        /// we clear them to suppress SwiftTerm's own dashed underline rendering.
        /// See `TerminalPayloadCache` for the full rationale.
        private let payloadCache = TerminalPayloadCache()

        /// Set to `true` once `init` has fully run. SwiftTerm's `Terminal.init`
        /// fires `mouseMode.didSet` from inside its setup, which calls our
        /// `mouseModeChanged` override before `TerminalView.terminal` has been
        /// assigned — calling `getTerminal()` then trips a precondition.
        /// We use this flag to skip the synchronous underline refresh until
        /// init has finished. There can't be stale underlines during init.
        private var didFinishInit = false

        override init(frame: CGRect, font: UIFont?) {
            super.init(frame: frame, font: font)
            terminalDelegate = self
            // CtrlX owns single-tap mouse reporting and scrolling below. Default
            // multi-taps to local selection; the pane's More menu can opt in to mouse events.
            allowMouseReporting = false
            inputAccessoryView = CtrlxTerminalAccessory(
                frame: CGRect(
                    x: 0,
                    y: 0,
                    width: max(frame.width, 320),
                    height: TerminalInputControlMetrics.buttonHeight + CtrlxTerminalAccessory.verticalPadding * 2
                ),
                buttonHeight: TerminalInputControlMetrics.buttonHeight,
                terminalView: self
            )
            // Always render cursor as filled on iOS since the user is typically viewing
            // the remote terminal, not typing. The hollow/filled distinction is less useful
            // here — cursor visibility (DECTCEM ?25l/?25h) handles show/hide instead.
            caretViewTracksFocus = false
            setupURLLongPress()
            setupMouseModePan()
            self.didFinishInit = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var canBecomeFirstResponder: Bool {
            false
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                resetAccessoryInteractiveState()
                cancelCursorNavigation()
                cancelMouseScroll()
                cancelQuestionCheck()
            }
            inputFocusUpdates.setAttached(window != nil)
            updateInputCursor()
        }

        override func insertText(_ text: String) {
            if handleModifiedText(text) {
                return
            }
            super.insertText(text)
        }

        override func deleteBackward() {
            if handleModifiedDeleteBackward() {
                return
            }
            super.deleteBackward()
        }

        /// Forwards committed shadow-editor deltas (`replace(_:withText:)`, IME commit,
        /// post-interception anchor backspace) as plain terminal edits without re-running
        /// sticky modifier encoding (P1-1).
        private func insertCommittedProxyText(_ text: String) {
            forwardProxyInput {
                clearModifiersState()
                super.insertText(text)
            }
        }

        private func deleteCommittedProxyBackward() {
            forwardProxyInput {
                super.deleteBackward()
            }
        }

        func clearModifiersState() {
            ctrlxAccessory?.clearModifiers()
            if controlModifier {
                controlModifier = false
            }
            if metaModifier {
                metaModifier = false
            }
        }

        func resetAccessoryInteractiveState() {
            ctrlxAccessory?.resetInteractiveState()
            if controlModifier {
                controlModifier = false
            }
            if metaModifier {
                metaModifier = false
            }
        }

        private func clearExtendedKeyboardState() {
            inputViewBeforeExtendedKeyboard = nil
            hasSavedInputViewBeforeExtendedKeyboard = false
            ctrlxAccessory?.isExtendedKeyboardActive = false
        }

        func toggleExtendedKeyboard() {
            if inputView is CtrlxTerminalKeyboardView {
                inputView = hasSavedInputViewBeforeExtendedKeyboard
                    ? inputViewBeforeExtendedKeyboard
                    : (keyboardRequested ? nil : hiddenKeyboardView)
                clearExtendedKeyboardState()
            } else {
                inputViewBeforeExtendedKeyboard = inputView
                hasSavedInputViewBeforeExtendedKeyboard = true
                let containerBounds = window?.bounds ?? bounds
                let width = max(containerBounds.width, 320)
                let height = max(containerBounds.height / 5, CtrlxTerminalKeyboardView.minimumHeight)
                inputView = CtrlxTerminalKeyboardView(
                    frame: CGRect(x: 0, y: 0, width: width, height: height),
                    terminalView: self
                )
                ctrlxAccessory?.isExtendedKeyboardActive = true
            }
            UIView.performWithoutAnimation {
                reloadInputViews()
            }
        }

        /// Resolves an explicit single-key press from `TerminalKeyboardBar` or
        /// `CtrlxTerminalAccessory` against active sticky `Alt` / `Ctrl+Alt` modifiers.
        /// When `Alt` is inactive (`Ctrl`-only or unmodified), toolbar and accessory
        /// keys preserve their original unmodified behavior (P2-3).
        func resolveExplicitToolbarKey(_ key: TmuxKey) -> ToolbarKeyResolution {
            let modifiers = activeModifierState
            guard modifiers.alt else {
                return ToolbarKeyResolution(keys: [key], didConsumeModifier: false, shouldSuppressRepeat: false)
            }
            let outcome = TerminalModifierKeyEncoder.encodeSpecialKey(
                key,
                modifiers: modifiers,
                backspaceSendsControlH: backspaceSendsControlH
            )
            switch outcome {
            case let .passthrough(clearModifiers):
                if clearModifiers {
                    clearModifiersState()
                }
                return ToolbarKeyResolution(keys: [key], didConsumeModifier: clearModifiers, shouldSuppressRepeat: true)
            case let .send(keys, clearModifiers):
                if clearModifiers {
                    clearModifiersState()
                }
                return ToolbarKeyResolution(keys: keys, didConsumeModifier: clearModifiers, shouldSuppressRepeat: true)
            case .dropAndClear:
                clearModifiersState()
                return ToolbarKeyResolution(keys: [], didConsumeModifier: true, shouldSuppressRepeat: true)
            }
        }

        func currentInputSessionToken() -> UUID? {
            inputSessionTokenProvider?()
        }

        func canSendAccessoryInput(expectedSessionToken: UUID?) -> Bool {
            guard inputEnabled else { return false }
            guard let provider = inputSessionTokenProvider else { return true }
            guard let liveToken = provider() else { return false }
            if let expectedSessionToken {
                return liveToken == expectedSessionToken
            }
            return true
        }

        /// Sends an explicit key from `CtrlxTerminalAccessory` (or a symbol key
        /// on `CtrlxTerminalKeyboardView`). Returns `true` when hold-to-repeat
        /// should stop until release (A2, P1-3).
        @discardableResult
        func sendAccessoryKey(_ key: TmuxKey, expectedSessionToken: UUID? = nil) -> Bool {
            guard inputEnabled else {
                resetAccessoryInteractiveState()
                return true
            }
            guard canSendAccessoryInput(expectedSessionToken: expectedSessionToken) else {
                ctrlxAccessory?.cancelRepeat()
                return true
            }
            let resolution = resolveExplicitToolbarKey(key)
            if !resolution.keys.isEmpty {
                prepareForExternalInput()
                cancelCursorNavigation()
                onInput?(resolution.keys)
            }
            return resolution.shouldSuppressRepeat
        }

        /// Sends complete extended sequences (Shift chords, F1–F10, Insert,
        /// Home/End/PgUp/PgDn/Delete) directly without byte re-parsing and
        /// without consuming or clearing pending sticky modifiers.
        func sendExtendedKeyboardKeys(_ keys: [TmuxKey]) {
            guard canSendAccessoryInput(expectedSessionToken: nil), !keys.isEmpty else { return }
            prepareForExternalInput()
            cancelCursorNavigation()
            onInput?(keys)
        }

        @discardableResult
        private func handleModifiedText(_ text: String) -> Bool {
            let modifiers = activeModifierState
            guard modifiers.isActive else { return false }
            guard inputEnabled else {
                clearModifiersState()
                return true
            }
            let outcome = TerminalModifierKeyEncoder.encodeText(
                text,
                modifiers: modifiers,
                backspaceSendsControlH: backspaceSendsControlH
            )
            switch outcome {
            case let .passthrough(clearModifiers):
                if clearModifiers {
                    clearModifiersState()
                }
                return false
            case let .send(keys, clearModifiers):
                if clearModifiers {
                    clearModifiersState()
                }
                guard !keys.isEmpty else { return true }
                prepareForExternalInput()
                cancelCursorNavigation()
                onInput?(keys)
                return true
            case .dropAndClear:
                clearModifiersState()
                return true
            }
        }

        @discardableResult
        private func handleModifiedDeleteBackward() -> Bool {
            let modifiers = activeModifierState
            guard modifiers.isActive else { return false }
            guard inputEnabled else {
                clearModifiersState()
                return true
            }
            let outcome = TerminalModifierKeyEncoder.encodeSpecialKey(
                .backspace,
                modifiers: modifiers,
                backspaceSendsControlH: backspaceSendsControlH
            )
            switch outcome {
            case let .passthrough(clearModifiers):
                if clearModifiers {
                    clearModifiersState()
                }
                return false
            case let .send(keys, clearModifiers):
                if clearModifiers {
                    clearModifiersState()
                }
                guard !keys.isEmpty else { return true }
                prepareForExternalInput()
                cancelCursorNavigation()
                onInput?(keys)
                return true
            case .dropAndClear:
                clearModifiersState()
                return true
            }
        }

        /// SwiftTerm's accessory toggles its custom input view through the
        /// terminal renderer. The proxy is the actual first responder, so relay
        /// that reload request to it as well.
        override func reloadInputViews() {
            super.reloadInputViews()
            if inputProxy.isFirstResponder {
                inputProxy.reloadInputViews()
            }
        }

        /// Feeds terminal bytes without shadowing SwiftTerm's scroll state.
        /// SwiftTerm keeps `yDisp`, `userScrolling`, and `contentOffset` in sync,
        /// including preserving history while the user is scrolled up.
        func feedTerminalData(_ bytes: ArraySlice<UInt8>) {
            if selectionActive {
                if selectionOutput.append(bytes) {
                    return
                }
                // Bound retained output. Resume in order rather than dropping
                // bytes or letting a long-running selection grow without limit.
                clearSelection()
            }
            isFeedingTerminalData = true
            defer {
                isFeedingTerminalData = false
                scheduleQuestionCheck()
            }
            restoreTerminalCursor()
            feedPreservingSelection(bytes)
            updateInputCursor()
            if mouseScrollAnimator.isActive, !canCoastRemoteMouseScroll {
                cancelMouseScroll()
            }
            extractAndClearPayloads(afterFeeding: bytes)

            finishCursorNavigationIfReady()

            setNeedsLayout()
        }

        func resetTerminal() {
            ctrlxAccessory?.cancelRepeat()
            _ = selectionOutput.take()
            clearSelection()
            restoreTerminalCursor()
            getTerminal().resetToInitialState()
            updateInputCursor()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            updateLocalScrolling()
            updateURLUnderlines()
            scheduleQuestionCheck()
        }

        override var contentOffset: CGPoint {
            didSet { updateLocalScrolling() }
        }

        override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
            switch direction {
            case .down,
                 .right,
                 .next:
                let pageHeight = max(bounds.height, cellSize.height)
                let lastPage = max(0, contentSize.height - bounds.height)
                if canScroll, contentOffset.y + pageHeight >= lastPage {
                    // Native paging ignores insets; finish at the terminal's actual live tail.
                    let previous = contentOffset
                    scroll(toPosition: 1)
                    guard contentOffset != previous else { return false }
                    UIAccessibility.post(notification: .pageScrolled, argument: nil)
                    return true
                }
            default:
                break
            }
            return super.accessibilityScroll(direction)
        }

        /// Returns the cached cell size, recalculating only on first access or after invalidation.
        /// Used by hot paths (pan/scroll callbacks) where `FontMetrics.calculateCellSize`'s
        /// CoreText measurements would otherwise run at refresh rate.
        private var cellSize: CGSize {
            if let cached = cachedCellSize {
                return cached
            }
            let size = FontMetrics.calculateCellSize(font: font as CTFont)
            cachedCellSize = size
            return size
        }

        /// Scrolls the inner terminal (SwiftTerm's scrollback) to the bottom.
        func scrollToBottom() {
            scroll(toPosition: 1)
            scheduleQuestionCheck()
        }

        /// Presents the current terminal tail only after the native hierarchy
        /// has its real on-screen bounds. SwiftTerm parses bootstrap bytes
        /// synchronously, but its display work is frame-coalesced; forcing one
        /// full native pass here prevents a quiet session from waiting for the
        /// next output byte before its prompt becomes visible.
        func presentCurrentTail() {
            setNeedsLayout()
            layoutIfNeeded()
            scrollToBottom()
            setNeedsDisplay(bounds)
        }

        /// Captures the active terminal buffer for stable, system-native text selection.
        func makeTextSnapshot() -> TerminalTextSnapshot? {
            TerminalTextSnapshot(terminal: getTerminal())
        }

        // MARK: - Focus Management

        /// Keeps the shortcut accessory available for the active terminal while
        /// independently showing or hiding the software keyboard.
        func updateInput(isEnabled: Bool, keyboardRequested: Bool) {
            guard !inputFocusUpdates.isInvalidated else { return }
            // Stop accepting input immediately, but never synchronously mutate
            // UIKit's responder chain from make/updateUIView or mounting.
            if !isEnabled {
                resetAccessoryInteractiveState()
                cancelCursorNavigation()
                cancelMouseScroll()
                cancelQuestionCheck()
            }
            inputEnabled = isEnabled
            inputProxy.inputEnabled = isEnabled
            inputFocusUpdates.request(.init(
                inputEnabled: isEnabled,
                keyboardRequested: isEnabled && keyboardRequested
            ))
            updateInputCursor()
        }

        func invalidateInput() {
            _ = selectionOutput.take()
            clearSelection()
            resetAccessoryInteractiveState()
            clearExtendedKeyboardState()
            cancelCursorNavigation()
            cancelMouseScroll()
            questionExpansion.invalidate()
            onExpandCodexQuestions = nil
            onPasteText = nil
            onPasteImage = nil
            onPasteNote = nil
            onPasteFailure = nil
            inputEnabled = false
            inputProxy.inputEnabled = false
            inputFocusUpdates.invalidate()
            updateInputCursor()
        }

        private func applyInputPresentation(_ state: TerminalInputPresentation.State) -> Bool {
            defer {
                updateInputCursor()
                onInputPresentationChange?()
            }
            guard let window, inputProxy.window === window else { return false }
            guard state.inputEnabled else {
                resetAccessoryInteractiveState()
                clearExtendedKeyboardState()
                return !inputProxy.isFirstResponder || inputProxy.resignFirstResponder()
            }

            let keyboardRequestChanged = keyboardRequested != state.keyboardRequested
            keyboardRequested = state.keyboardRequested
            let targetBaseInputView: UIView? = state.keyboardRequested ? nil : hiddenKeyboardView
            let isShowingExtendedKeyboard = inputView is CtrlxTerminalKeyboardView
            var inputViewChanged = false

            if !inputProxy.isFirstResponder || keyboardRequestChanged {
                if inputView !== targetBaseInputView {
                    inputView = targetBaseInputView
                    inputViewChanged = true
                }
                clearExtendedKeyboardState()
            } else if !isShowingExtendedKeyboard, inputView !== targetBaseInputView {
                inputView = targetBaseInputView
                inputViewChanged = true
            }

            if inputProxy.isFirstResponder {
                if keyboardRequestChanged || inputViewChanged {
                    inputProxy.reloadInputViews()
                }
                scheduleQuestionCheck()
                return true
            } else {
                return inputProxy.becomeFirstResponder()
            }
        }

        // MARK: - Codex Questions

        var questionExpansionBlockReason: String? {
            // SwiftTerm still presents its copy menu with UIMenuController;
            // observe that menu, not a separate UIEditMenuInteraction.
            guard
                didFinishInit, questionExpansionEnabled, onExpandCodexQuestions != nil,
                inputEnabled, !inputFocusUpdates.isInvalidated,
                window?.isKeyWindow == true, window?.windowScene?.activationState == .foregroundActive,
                !isHidden, inputProxy.isFirstResponder
            else { return "input-focus-or-scene-unavailable" }
            guard inputProxy.markedTextRange == nil else { return "composing-text" }
            guard !selectionActive, !UIMenuController.shared.isMenuVisible else { return "selection-or-copy-menu" }
            guard
                !cursorNavigation.isPending, !isMouseScrollDecelerating,
                !isTracking, !isDragging, !isDecelerating,
                !(gestureRecognizers ?? []).contains(where: { $0.state == .began || $0.state == .changed }),
                let viewport = outerScrollPanGesture?.view as? UIScrollView,
                !viewport.isTracking, !viewport.isDragging, !viewport.isDecelerating
            else { return "viewport-or-gesture-unavailable" }
            let bottom = max(
                -viewport.adjustedContentInset.top,
                viewport.contentSize.height - viewport.bounds.height + viewport.adjustedContentInset.bottom
            )
            let terminal = getTerminal()
            guard
                abs(viewport.contentOffset.y - bottom) <= 1,
                !canScroll || scrollPosition == 1 else { return "scrollback" }
            guard !terminal.synchronizedOutputActive else { return "synchronized-output" }
            return nil
        }

        func scheduleQuestionCheck() {
            guard didFinishInit else { return }
            questionExpansion.schedule()
        }

        func cancelQuestionCheck() {
            guard didFinishInit else { return }
            questionExpansion.cancelPending()
        }

        // MARK: - Tap Routing

        /// Keep a recognized multi-tap consumed when it hits the current input
        /// row: SwiftTerm shows the menu without creating a selection. Failing
        /// its recognizer would let single-tap cursor/link actions run instead.
        /// Explicit selection and all other rows remain SwiftTerm-owned.
        override func shouldBeginSelection(at position: Position) -> Bool {
            cancelQuestionCheck()
            cancelCursorNavigation()
            cancelMouseScroll()
            return activeInputLine(atRow: position.row) == nil
        }

        // MARK: - URL Detection

        /// Bridges SwiftTerm's `Terminal` to the closures expected by `TerminalURLDetector`.
        /// Uses cached payloads (extracted before clearing) instead of live cell payloads.
        /// Accepts absolute buffer rows (from `gridPosition`) and uses `getScrollInvariantLine`
        /// so both viewport and scrollback rows work.
        private func urlClosures(for terminal: Terminal) -> (
            lineText: (Int) -> String?,
            cellPayload: (Int, Int) -> String?
        ) {
            let cache = payloadCache
            return (
                lineText: { terminal.getScrollInvariantLine(row: $0)?.translateToString(trimRight: true) },
                cellPayload: { col, row in cache.cellPayload(col: col, absoluteRow: row) }
            )
        }

        private func extractAndClearPayloads(afterFeeding bytes: ArraySlice<UInt8>) {
            payloadCache.update(from: getTerminal(), afterFeeding: bytes)
            fileLinkSnapshot.invalidate()
        }

        private func setupURLLongPress() {
            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleURLLongPress))
            longPress.minimumPressDuration = 0.5
            longPress.cancelsTouchesInView = false
            longPress.delegate = self
            addGestureRecognizer(longPress)
            urlLongPressGesture = longPress

            let tap = UITapGestureRecognizer(target: self, action: #selector(handleURLTap))
            tap.cancelsTouchesInView = false
            tap.require(toFail: longPress)
            // SwiftTerm owns double/triple tap selection. Delay this shared
            // URL/cursor tap until those recognizers fail so a copy gesture can
            // never move the remote cursor first.
            for case let multiTap as UITapGestureRecognizer in gestureRecognizers ?? []
                where multiTap.numberOfTapsRequired > 1 {
                tap.require(toFail: multiTap)
            }
            tap.delegate = self
            addGestureRecognizer(tap)
            contentTapGesture = tap
        }

        // MARK: - Mouse Mode Scrolling

        /// True when the host terminal currently has tmux mouse mode enabled.
        /// Mirrors the macOS check so SGR escape sequences only synthesize
        /// when the remote app is actually listening for them.
        var isMouseModeActive: Bool {
            getTerminal().mouseMode != .off
        }

        var usesRemoteMouseScrolling: Bool {
            // A remote wheel redraws the cells underneath a local selection.
            // While selecting, only the retained local content may scroll.
            guard isMouseModeActive, !selectionActive else { return false }
            guard canScroll else { return true }
            // Accessibility paging can move the pixels without updating yDisp.
            // SwiftTerm aligns the live screen's first row, capped by UIKit's maximum.
            let liveOffset = max(0, contentSize.height - getOptimalFrameSize().height)
            let maximumOffset = max(0, contentSize.height - bounds.height + adjustedContentInset.bottom)
            let bottom = min(liveOffset, maximumOffset)
            return contentOffset.y >= bottom - max(1, cellSize.height / 2)
        }

        private func updateLocalScrolling() {
            guard didFinishInit else { return }
            let enabled = !usesRemoteMouseScrolling
            if isScrollEnabled != enabled {
                isScrollEnabled = enabled
                if !enabled {
                    // Disabling the pan does not clear SwiftTerm's history-freeze state.
                    scroll(toPosition: 1)
                }
            }
        }

        /// Adds a single-finger pan gesture that synthesizes SGR scroll wheel
        /// events when mouse mode is active. The gesture's delegate gates
        /// `shouldBegin` on `isMouseModeActive` so normal scrolling is preserved
        /// when the host isn't in mouse mode.
        private func setupMouseModePan() {
            let pan = TerminalMousePanGestureRecognizer(target: self, action: #selector(handleMouseModePan))
            pan.onTouchDown = { [weak self] in
                self?.cancelMouseScroll()
                self?.cancelQuestionCheck()
            }
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = false
            pan.delegate = self
            // Block SwiftTerm's own scrollback pan when ours engages — they share
            // the same view so without this both fire and the buffer scrolls
            // visually while we're sending mouse events.
            panGestureRecognizer.require(toFail: pan)
            addGestureRecognizer(pan)
            mouseModePanGesture = pan
        }

        override func addGestureRecognizer(_ gestureRecognizer: UIGestureRecognizer) {
            super.addGestureRecognizer(gestureRecognizer)
            // SwiftTerm adds its selection handle pan lazily without a delegate.
            // Match it by identity so mouse-mode pans aren't caught, route it
            // through our delegate for exclusive handle ownership, and prevent
            // mouse-mode scrolling or content taps from firing alongside a drag.
            if gestureRecognizer === panSelectionGesture, gestureRecognizer.delegate == nil {
                gestureRecognizer.delegate = self
                mouseModePanGesture?.require(toFail: gestureRecognizer)
                contentTapGesture?.require(toFail: gestureRecognizer)
            }
        }

        /// Called by the container view to register the outer scroll view's pan
        /// gesture. We make it require ours to fail so a vertical drag in mouse
        /// mode doesn't get hijacked by tall-terminal scrolling.
        func attachOuterScrollPanGesture(_ pan: UIPanGestureRecognizer) {
            outerScrollPanGesture = pan
            pan.addTarget(self, action: #selector(cancelNavigationForPan(_:)))
            if let mouseModePanGesture {
                pan.require(toFail: mouseModePanGesture)
            }
        }

        func prioritizeWindowSwipe(_ gesture: UIGestureRecognizer) {
            panGestureRecognizer.require(toFail: gesture)
            mouseModePanGesture?.require(toFail: gesture)
        }

        /// Installs the native shadow editor as a fixed overlay of the outer
        /// viewport. Keeping it outside both terminal scroll views prevents
        /// UIKit's first-responder caret scrolling from moving terminal history.
        func attachInputProxy(to viewport: UIScrollView) {
            inputProxy.removeFromSuperview()
            inputProxy.forwardedNextResponder = self
            inputProxy.translatesAutoresizingMaskIntoConstraints = false
            viewport.addSubview(inputProxy)
            NSLayoutConstraint.activate([
                inputProxy.leadingAnchor.constraint(equalTo: viewport.frameLayoutGuide.leadingAnchor),
                inputProxy.trailingAnchor.constraint(equalTo: viewport.frameLayoutGuide.trailingAnchor),
                inputProxy.topAnchor.constraint(equalTo: viewport.frameLayoutGuide.topAnchor),
                inputProxy.bottomAnchor.constraint(equalTo: viewport.frameLayoutGuide.bottomAnchor),
            ])
        }

        /// Intercepts Shift+Return before SwiftTerm collapses the modifier.
        /// SwiftTerm's legacy presses path emits plain `\r` for both Enter and
        /// Shift+Enter unless the inner app has pushed kitty mode — which it
        /// can't here, since it talks to tmux's PTY rather than directly to
        /// SwiftTerm. A `UIKeyCommand` matches before `pressesBegan` runs, so
        /// SwiftTerm never sees the event — cleaner than a `pressesBegan`
        /// override that would need to call `super` and coordinate with
        /// SwiftTerm's handling. Routing as `.shiftEnter` lets the macOS host
        /// translate it to `tmux send-keys S-Enter`, delivering the proper
        /// extended-key sequence to the pane.
        override var keyCommands: [UIKeyCommand]? {
            var commands = super.keyCommands ?? []
            let shiftReturn = UIKeyCommand(
                input: "\r",
                modifierFlags: .shift,
                action: #selector(handleShiftReturn(_:))
            )
            shiftReturn.wantsPriorityOverSystemBehavior = true
            commands.append(shiftReturn)
            return commands
        }

        @objc
        private func handleShiftReturn(_: UIKeyCommand) {
            cancelQuestionCheck()
            cancelCursorNavigation()
            cancelMouseScroll()
            onInput?([.shiftEnter])
        }

        /// Gates the mouse-mode pan on `isMouseModeActive` so normal scrolling
        /// still works when the host doesn't have tmux mouse mode enabled.
        ///
        /// Implemented as an `override` rather than via `UIGestureRecognizerDelegate`
        /// because `UIScrollView` already implements this method and Swift forbids
        /// extension overrides.
        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            cancelQuestionCheck()
            if
                gestureRecognizer is UIPanGestureRecognizer || gestureRecognizer is UILongPressGestureRecognizer
                || ((gestureRecognizer as? UITapGestureRecognizer)?.numberOfTapsRequired ?? 0) > 1 {
                cancelCursorNavigation()
                cancelMouseScroll()
            }
            // SwiftTerm's own single tap is responsible for leaving selection
            // mode. Reject this parallel content tap before either recognizer's
            // action runs so that exit tap cannot also open a URL or move the
            // terminal cursor.
            if gestureRecognizer === contentTapGesture, selectionActive {
                cancelCursorNavigation()
                return false
            }
            // Keep link action sheets from intercepting a hold on a selection handle.
            if gestureRecognizer === urlLongPressGesture, selectionActive {
                return false
            }
            if gestureRecognizer === mouseModePanGesture {
                guard usesRemoteMouseScrolling, let mouseModePanGesture else { return false }
                // Only consume vertical pans as wheel events — horizontal pans
                // need to reach the outer scroll view for native horizontal
                // scrolling of wide terminal content. Tie / no-movement defaults
                // to vertical so straight-down drags trigger wheel events.
                //
                // Translation captures how far the finger has moved (slow
                // steady drag); velocity captures a fast flick that's barely
                // moved yet. Mixing the two terms isn't dimensionally clean,
                // but the comparison is symmetric across axes so it correctly
                // classifies both gesture styles.
                let translation = mouseModePanGesture.translation(in: self)
                let velocity = mouseModePanGesture.velocity(in: self)
                let dx = abs(translation.x) + abs(velocity.x)
                let dy = abs(translation.y) + abs(velocity.y)
                return dy >= dx
            }
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }

        /// CtrlX owns remote wheel input. Disable only the mouse pan installed
        /// by SwiftTerm, preserving selection and other existing gestures.
        @MainActor
        override func mouseModeChanged(source: Terminal) {
            let existing = Set(gestureRecognizers ?? [])
            super.mouseModeChanged(source: source)
            for case let pan as UIPanGestureRecognizer in gestureRecognizers ?? [] where !existing.contains(pan) {
                pan.isEnabled = false
            }
            // Re-run underline rendering immediately: enabling mouse mode
            // hides them, disabling it brings them back. Calling directly
            // rather than relying on `setNeedsLayout()` ensures stale
            // underlines disappear in the same frame as the mode change,
            // not on the next layout pass.
            //
            // Skip during init: SwiftTerm's `Terminal.init` fires this via
            // `mouseMode.didSet` before `TerminalView.terminal` is assigned,
            // so `getTerminal()` inside `updateURLUnderlines()` would crash.
            // No underlines exist yet at that point — nothing to clear.
            guard didFinishInit else { return }
            cancelMouseScroll()
            updateLocalScrolling()
            updateURLUnderlines()
        }

        override func selectionChanged(source: Terminal) {
            super.selectionChanged(source: source)
            guard didFinishInit else { return }
            cancelMouseScroll()
            updateLocalScrolling()
            if !selectionActive {
                let pending = selectionOutput.take()
                if !pending.isEmpty {
                    feedTerminalData(Array(pending)[...])
                }
            }
        }

        @objc
        func handleMouseModePan(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .began:
                cancelMouseScroll()
                // Keep the wheel targeted at the area touched initially.
                // Following the finger into Codex's fixed composer causes the
                // TUI to ignore the rest of the drag (including momentum).
                let location = gesture.location(in: self)
                let translation = gesture.translation(in: self)
                mouseScrollLocation = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
                gesture.setTranslation(.zero, in: self)
                emitMouseModeScrollEvents(deltaY: Double(translation.y), at: mouseScrollLocation)
            case .changed,
                 .ended:
                let translation = gesture.translation(in: self)
                gesture.setTranslation(.zero, in: self)
                let location = isCodexFullscreenScroll ? mouseScrollLocation : gesture.location(in: self)
                emitMouseModeScrollEvents(deltaY: Double(translation.y), at: location)
                if gesture.state == .ended {
                    if canCoastRemoteMouseScroll {
                        mouseScrollLocation = location
                        mouseScrollAnimator.start(velocity: Double(gesture.velocity(in: self).y))
                    } else {
                        cancelMouseScroll()
                    }
                }
            case .cancelled,
                 .failed:
                cancelMouseScroll()
            default:
                break
            }
        }

        /// Translates accumulated pan movement into batched SGR scroll wheel
        /// sequences and forwards them via `onRawInput`.
        ///
        /// Touch deltas are points, not wheel notches. Match the application's
        /// row step (as on Mac) instead of tripling Codex's scroll distance.
        ///
        /// "Drag finger down" (translation.y > 0) reveals older content above —
        /// that's a scroll-up event (button 64). "Drag finger up" sends scroll
        /// down (button 65). This matches natural-scrolling expectations.
        private func emitMouseModeScrollEvents(deltaY: Double, at location: CGPoint, isMomentum: Bool = false) {
            guard
                deltaY != 0, window != nil, !inputFocusUpdates.isInvalidated,
                usesRemoteMouseScrolling else { return }
            let terminal = getTerminal()
            let cols = terminal.cols
            let rows = terminal.rows
            guard cellSize.width > 0, cellSize.height > 0, cols > 0, rows > 0 else { return }

            let threshold = Double(cellSize.height) * TerminalMouseScroll.rowsPerEvent(
                pluginID: scrollingPluginID, alternateScreen: terminal.isCurrentBufferAlternate
            )
            let lines = abs(mouseScrollAccumulator.consume(delta: deltaY, pointsPerEvent: threshold))
            guard lines > 0 else { return }

            let col = min(max(0, Int(location.x / cellSize.width)), cols - 1)
            let visibleY = location.y - contentOffset.y
            let row = min(max(0, Int(visibleY / cellSize.height)), rows - 1)

            // Button 64 = scroll up (older content), 65 = scroll down (newer).
            // Drag finger down (deltaY > 0) → reveal older content → scroll up.
            let button = deltaY > 0 ? 64 : 65
            // SGR format: ESC [ < Cb ; Cx ; Cy M  (1-indexed coordinates)
            let singleEvent = "\u{1b}[<\(button);\(col + 1);\(row + 1)M"
            let batch = String(repeating: singleEvent, count: lines)
            let data = Data(batch.utf8)
            if isMomentum, let onMomentumScrollInput {
                onMomentumScrollInput(data)
            } else {
                onRawInput?(data)
            }
        }

        func cancelMouseScroll() {
            mouseScrollAnimator.cancel()
            mouseScrollAccumulator.reset()
            onCancelMomentumScroll?()
        }

        /// Converts a content-space point to a grid position (col, absoluteRow).
        ///
        /// Returns absolute buffer row indices suitable for `getScrollInvariantLine(row:)`,
        /// so both viewport and scrollback rows work for URL detection.
        private func gridPosition(for point: CGPoint) -> (col: Int, row: Int)? {
            guard cellSize.width > 0, cellSize.height > 0 else { return nil }

            let terminal = getTerminal()

            let col = Int(point.x / cellSize.width)
            let absoluteRow = Int(point.y / cellSize.height)

            // Verify the row is within the buffer
            guard terminal.getScrollInvariantLine(row: absoluteRow + terminal.buffer.totalLinesTrimmed) != nil else { return nil }
            let clampedCol = min(max(0, col), terminal.cols - 1)

            return (clampedCol, absoluteRow)
        }

        @objc
        private func handleURLTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended else { return }
            handleContentTap(at: gesture.location(in: self))
        }

        /// Shared by the completed single-tap recognizer and native regression
        /// tests. The recognizer still waits for long/double/triple taps to fail.
        func handleContentTap(at point: CGPoint) {
            cancelMouseScroll()
            guard !selectionActive else { return }
            guard let pos = gridPosition(for: point) else { return }
            let terminal = getTerminal()
            if let onOpenPath, let link = currentFileLinks().first(where: { $0.contains(column: pos.col, row: pos.row) }) {
                cancelCursorNavigation()
                onOpenPath(link.path)
                return
            }
            let closures = urlClosures(for: terminal)
            let url = TerminalURLDetector.urlAt(
                col: pos.col, row: pos.row, cols: terminal.cols,
                lineText: closures.lineText, cellPayload: closures.cellPayload
            ).flatMap { URL(string: $0) }
            let liveRow = liveDisplayRow
            let isQuestionInputArea = scrollingPluginID == "codex"
                && terminal.isCursorVisible && !terminal.synchronizedOutputActive
                && point.x >= 0 && point.x < CGFloat(terminal.cols) * cellSize.width
                && CodexQuestionInputArea.contains(
                    lines: TerminalMultilineCursorNavigation.lines(in: terminal),
                    cursor: .init(column: terminal.buffer.x, row: terminal.buffer.y),
                    tap: .init(column: pos.col, row: pos.row - terminal.buffer.yDisp)
                )
            let action = TerminalContentTapRouting.action(
                selectionActive: selectionActive,
                hasLink: url != nil,
                canSendInput: inputEnabled && inputProxy.isFirstResponder
                    && inputProxy.markedTextRange == nil && window != nil,
                mouseModeActive: isMouseModeActive,
                isLiveScreen: terminal.buffer.yDisp == liveRow,
                isEmptyInputArea: !isQuestionInputArea && onKeyboardRequest != nil
                    && terminal.isCursorVisible && !terminal.synchronizedOutputActive
                    && point.x >= 0 && point.x < CGFloat(terminal.cols) * cellSize.width
                    && TerminalContentTapRouting.isEmptyInputArea(
                        lines: TerminalMultilineCursorNavigation.lines(in: terminal),
                        cursor: .init(column: terminal.buffer.x, row: terminal.buffer.y),
                        tap: .init(column: pos.col, row: pos.row - terminal.buffer.yDisp),
                        mouseModeActive: isMouseModeActive
                    ),
                isPlainTerminal: scrollingPluginID == nil && !terminal.isCurrentBufferAlternate
                    && onKeyboardRequest != nil && !terminal.synchronizedOutputActive
                    && point.x >= 0 && point.x < CGFloat(terminal.cols) * cellSize.width
                    && pos.row >= liveRow && pos.row < liveRow + terminal.rows
            )
            switch action {
            case .ignore:
                break
            case .openLink:
                guard let url else { return }
                cancelCursorNavigation()
                requestURLActions(url: url.absoluteString)
            case .mouseClick:
                guard
                    onRawInput != nil,
                    point.x >= 0, point.x < CGFloat(terminal.cols) * cellSize.width,
                    pos.row >= liveRow, pos.row - liveRow < terminal.rows else { return }
                prepareForExternalInput()
                mouseTapBytes = Data()
                TerminalContentTapRouting.reportMouseClick(
                    terminal: terminal, column: pos.col, absoluteRow: pos.row,
                    liveDisplayRow: liveRow, pixelX: Int(point.x),
                    pixelY: Int(point.y - CGFloat(liveRow) * cellSize.height)
                )
                let bytes = mouseTapBytes
                mouseTapBytes = nil
                if let bytes, !bytes.isEmpty {
                    onRawInput?(bytes)
                }
                showKeyboardForInputTap(at: point, position: pos, isQuestionInputArea: isQuestionInputArea)
            case .cursorNavigation:
                moveInputCursor(to: pos)
                showKeyboardForInputTap(at: point, position: pos, isQuestionInputArea: isQuestionInputArea)
            case .toggleKeyboard:
                cancelCursorNavigation()
                onKeyboardRequest?(!keyboardRequested)
            }
        }

        private func showKeyboardForInputTap(at point: CGPoint, position: (col: Int, row: Int), isQuestionInputArea: Bool) {
            guard let onKeyboardRequest, !keyboardRequested else { return }
            let terminal = getTerminal()
            guard
                terminal.isCursorVisible, !terminal.synchronizedOutputActive,
                point.x >= 0, point.x < CGFloat(terminal.cols) * cellSize.width,
                isQuestionInputArea || TerminalContentTapRouting.isInputArea(
                    lines: TerminalMultilineCursorNavigation.lines(in: terminal),
                    cursor: .init(column: terminal.buffer.x, row: terminal.buffer.y),
                    tap: .init(column: position.col, row: position.row - terminal.buffer.yDisp),
                    mouseModeActive: isMouseModeActive
                ) else { return }
            onKeyboardRequest(true)
        }

        /// The remote editor owns its draft. Tap navigation sends only arrows,
        /// then starts a fresh keyboard context at that remote insertion point.
        func moveInputCursor(to position: (col: Int, row: Int)) {
            guard canNavigateInput else {
                cancelCursorNavigation()
                return
            }
            let terminal = getTerminal()
            let buffer = terminal.buffer
            let cursor = TerminalMultilineCursorNavigation.Point(column: buffer.x, row: buffer.y)
            let tap = TerminalMultilineCursorNavigation.Point(
                column: position.col, row: position.row - buffer.yDisp
            )
            let stable = terminal.isCursorVisible && !terminal.synchronizedOutputActive
            let lines = TerminalMultilineCursorNavigation.lines(in: terminal, backgroundAt: stable ? nil : tap)
            sendCursorNavigation(cursorNavigation.request(
                lines: lines, cursor: cursor, tap: tap, displayRow: buffer.yDisp, isStable: stable
            ))
        }

        /// Cancellation is synchronous, including input from parent-owned voice
        /// and shortcut controls. Navigation's own send must not cancel itself.
        func cancelCursorNavigation() {
            guard !isSendingCursorNavigation else { return }
            cursorNavigation.cancel()
        }

        /// Toolbar, paste and accessory input bypass the native document. End
        /// its context before those keys, but never during its own edit callbacks.
        func prepareForExternalInput() {
            cancelQuestionCheck()
            guard !isForwardingProxyInput, !isSendingCursorNavigation else { return }
            clearSelection()
            cancelMouseScroll()
            cancelCursorNavigation()
            inputProxy.prepareForExternalInput()
        }

        override func paste(_ sender: Any?) {
            guard inputEnabled else { return }
            clearModifiersState()
            do {
                if let note = try clipboard.imageNoteContent(), let onPasteNote {
                    prepareForExternalInput()
                    clearSelection()
                    onPasteNote(note)
                    return
                }
            } catch {
                onPasteFailure?(error.localizedDescription)
                return
            }
            if let onPasteImage, clipboard.hasImage() {
                let image = clipboard.getImage()
                prepareForExternalInput()
                clearSelection()
                onPasteImage(image)
                return
            }
            guard let text = clipboard.getString(), !text.isEmpty else { return }
            prepareForExternalInput()
            clearSelection()
            onPasteText?(text)
        }

        private func forwardProxyInput(_ input: () -> Void) {
            guard inputEnabled else { return }
            clearSelection()
            cancelQuestionCheck()
            cancelMouseScroll()
            let wasForwarding = isForwardingProxyInput
            isForwardingProxyInput = true
            defer { isForwardingProxyInput = wasForwarding }
            cancelCursorNavigation()
            input()
        }

        @objc
        private func cancelNavigationForPan(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began {
                cancelQuestionCheck()
                cancelCursorNavigation()
                cancelMouseScroll()
            }
            if gesture.state == .ended || gesture.state == .cancelled {
                scheduleQuestionCheck()
            }
        }

        private var canNavigateInput: Bool {
            inputEnabled && inputProxy.isFirstResponder && inputProxy.markedTextRange == nil
                && !selectionActive && !isMouseModeActive && window != nil
                && activeInputLine(atRow: getTerminal().buffer.yDisp + getTerminal().buffer.y) != nil
        }

        private func navigationLines() -> [TerminalMultilineCursorNavigation.Line] {
            TerminalMultilineCursorNavigation.lines(in: getTerminal())
        }

        private var liveDisplayRow: Int {
            guard cellSize.height > 0 else { return 0 }
            let contentRows = Int((contentSize.height / cellSize.height).rounded())
            return max(0, contentRows - getTerminal().rows)
        }

        private func finishCursorNavigationIfReady() {
            guard cursorNavigation.isPending else { return }
            guard canNavigateInput else {
                cancelCursorNavigation()
                return
            }
            let terminal = getTerminal()
            let stable = terminal.isCursorVisible && !terminal.synchronizedOutputActive
            sendCursorNavigation(cursorNavigation.advance(
                lines: stable ? navigationLines() : [],
                cursor: .init(column: terminal.buffer.x, row: terminal.buffer.y),
                displayRow: terminal.buffer.yDisp, isStable: stable
            ))
        }

        private func sendCursorNavigation(_ steps: TerminalCursorNavigation.Steps?) {
            switch steps {
            case let .vertical(steps):
                sendCursorNavigationSteps(steps, negative: .up, positive: .down)
            case let .horizontal(steps):
                sendCursorNavigationSteps(steps, negative: .left, positive: .right)
            case nil:
                break
            }
        }

        private func sendCursorNavigationSteps(_ steps: Int, negative: TmuxKey, positive: TmuxKey) {
            guard steps != 0 else { return }
            inputProxy.prepareForExternalInput()
            isSendingCursorNavigation = true
            defer { isSendingCursorNavigation = false }
            onInput?(Array(repeating: steps < 0 ? negative : positive, count: abs(steps)))
        }

        /// Multi-tap selection deliberately keeps the existing live-row test.
        private func activeInputLine(atRow row: Int) -> BufferLine? {
            guard cellSize.height > 0 else { return nil }
            let terminal = getTerminal()
            let buffer = terminal.buffer
            guard
                TerminalCursorTapNavigation.isInputRow(
                    inputEnabled: inputEnabled,
                    inputFocused: inputProxy.isFirstResponder,
                    mouseModeActive: isMouseModeActive,
                    displayRow: buffer.yDisp,
                    liveDisplayRow: liveDisplayRow,
                    cursorRow: buffer.y + buffer.yDisp,
                    tappedRow: row
                ) else { return nil }
            return terminal.getScrollInvariantLine(row: row)
        }

        @objc
        private func handleURLLongPress(_ gesture: UILongPressGestureRecognizer) {
            cancelCursorNavigation()
            switch gesture.state {
            case .began:
                let point = gesture.location(in: self)
                guard let pos = gridPosition(for: point) else { return }
                if let onFileLinkActions, let link = currentFileLinks().first(where: { $0.contains(column: pos.col, row: pos.row) }) {
                    onFileLinkActions(link.path)
                    return
                }
                // Web links retain terminal-owned presses in mouse mode.
                guard !isMouseModeActive else { return }
                let terminal = getTerminal()
                let closures = urlClosures(for: terminal)
                let urls = TerminalURLDetector.detectURLs(
                    row: pos.row,
                    cols: terminal.cols,
                    lineText: closures.lineText,
                    cellPayload: closures.cellPayload
                )
                guard let detected = urls.first(where: { pos.col >= $0.startCol && pos.col < $0.endCol }) else {
                    return
                }

                // Highlight the pressed link and let SwiftUI own presentation.
                showURLHighlight(row: pos.row, startCol: detected.startCol, endCol: detected.endCol)
                requestURLActions(url: detected.url)

            case .ended,
                 .cancelled,
                 .failed:
                removeURLHighlight()

            default:
                break
            }
        }

        private func showURLHighlight(row: Int, startCol: Int, endCol: Int) {
            // row is an absolute buffer row — use directly for content-space positioning.
            let x = CGFloat(startCol) * cellSize.width
            let y = CGFloat(row) * cellSize.height
            let width = CGFloat(endCol - startCol) * cellSize.width

            let highlightRect = CGRect(x: x, y: y, width: width, height: cellSize.height)

            if urlHighlightLayer == nil {
                let highlightLayer = CALayer()
                highlightLayer.backgroundColor = UIColor.tintColor.withAlphaComponent(0.15).cgColor
                highlightLayer.borderColor = UIColor.tintColor.withAlphaComponent(0.3).cgColor
                highlightLayer.borderWidth = 1
                highlightLayer.cornerRadius = 2
                layer.addSublayer(highlightLayer)
                urlHighlightLayer = highlightLayer
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            urlHighlightLayer?.frame = highlightRect
            CATransaction.commit()
        }

        private func removeURLHighlight() {
            urlHighlightLayer?.removeFromSuperlayer()
            urlHighlightLayer = nil
        }

        private func requestURLActions(url: String) {
            guard let nsURL = URL(string: url), !nsURL.isFileURL else { return }
            onOpenURL?(nsURL)
        }

        // MARK: - URL Underlines

        private var visibleFileLinkRows: Range<Int> {
            guard cellSize.height > 0, bounds.height > 0 else { return 0..<0 }
            // Native momentum moves these content coordinates without necessarily updating yDisp.
            let first = max(0, Int(floor(bounds.minY / cellSize.height)))
            let end = max(first, Int(ceil(bounds.maxY / cellSize.height)))
            return first..<end
        }

        private func currentFileLinks() -> [TerminalFileLink] {
            guard onOpenPath != nil else { return [] }
            return fileLinkSnapshot.links(
                terminal: getTerminal(),
                visibleRows: visibleFileLinkRows,
                cellPayload: { [payloadCache] in payloadCache.cellPayload(col: $0, absoluteRow: $1) }
            )
        }

        /// Scans visible rows for URLs and draws persistent underline decorations.
        /// Positions use absolute content-space coordinates so underlines scroll with text.
        ///
        /// File paths remain interactive in mouse mode; ordinary web URLs keep
        /// the existing terminal-owned mouse behavior.
        private func updateURLUnderlines() {
            for underline in urlUnderlineLayers {
                underline.removeFromSuperlayer()
            }
            urlUnderlineLayers.removeAll()

            let terminal = getTerminal()
            guard cellSize.width > 0, cellSize.height > 0 else { return }
            let yDisp = terminal.buffer.yDisp

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }

            if onOpenPath != nil {
                let links = currentFileLinks()
                let visibleRows = visibleFileLinkRows
                for span in links.flatMap(\.spans) where visibleRows.contains(span.row) {
                    let underline = CALayer()
                    underline.backgroundColor = UIColor.tintColor.withAlphaComponent(0.6).cgColor
                    underline.frame = CGRect(
                        x: CGFloat(span.columns.lowerBound) * cellSize.width,
                        y: CGFloat(span.row + 1) * cellSize.height - 2,
                        width: CGFloat(span.columns.count) * cellSize.width,
                        height: 1
                    )
                    layer.addSublayer(underline)
                    urlUnderlineLayers.append(underline)
                }
            }
            if isMouseModeActive {
                return
            }

            let closures = urlClosures(for: terminal)
            for viewportRow in 0..<terminal.rows {
                let absoluteRow = viewportRow + yDisp
                let urls = TerminalURLDetector.detectURLs(
                    row: absoluteRow,
                    cols: terminal.cols,
                    lineText: closures.lineText,
                    cellPayload: closures.cellPayload
                )
                for url in urls {
                    let x = CGFloat(url.startCol) * cellSize.width
                    let y = CGFloat(absoluteRow) * cellSize.height + cellSize.height - 2
                    let width = CGFloat(url.endCol - url.startCol) * cellSize.width

                    let underline = CALayer()
                    underline.backgroundColor = UIColor.tintColor.withAlphaComponent(0.6).cgColor
                    underline.frame = CGRect(x: x, y: y, width: width, height: 2)
                    layer.addSublayer(underline)
                    urlUnderlineLayers.append(underline)
                }
            }
        }
    }

    // MARK: - UIGestureRecognizerDelegate

    extension InteractiveTerminalView: UIGestureRecognizerDelegate {
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // A selection handle drag must own its touch exclusively so taps,
            // long-presses, and system edit-menu dismissal recognizers cannot
            // race with the post-drag context menu.
            if gestureRecognizer === panSelectionGesture || otherGestureRecognizer === panSelectionGesture {
                return false
            }
            // Block simultaneous long-press recognition to prevent SwiftTerm's
            // long-press (0.7s) from triggering the system link preview popover
            // when our long-press (0.5s) already handled the URL.
            if
                gestureRecognizer is UILongPressGestureRecognizer,
                otherGestureRecognizer is UILongPressGestureRecognizer {
                return false
            }
            return true
        }
    }

    // MARK: - TerminalViewDelegate

    /// SwiftTerm's TerminalViewDelegate is not marked Sendable, but all delegate methods
    /// are called on the main thread from UIKit. We use @preconcurrency to bridge to
    /// Swift 6 strict concurrency while acknowledging this UIKit threading guarantee.
    extension InteractiveTerminalView: @preconcurrency TerminalViewDelegate {
        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            // Focus release is deferred; keys from the previous responder or
            // its still-visible accessory must not reach an inactive pane.
            guard inputEnabled else { return }
            if mouseTapBytes != nil {
                mouseTapBytes?.append(contentsOf: data)
                return
            }
            // Defense-in-depth: DA queries are stripped from the feed on the macOS host,
            // but catch any remaining auto-responses (cursor position reports, terminal
            // parameter reports) that SwiftTerm may still generate.
            if TerminalResponseFilter.isTerminalResponse(data) {
                return
            }

            // Convert raw bytes to TmuxKey representations
            let keys = TmuxKey.from(bytes: Data(data))
            guard !keys.isEmpty else { return }
            prepareForExternalInput()
            cancelCursorNavigation()
            onInput?(keys)
        }

        func scrolled(source: TerminalView, position: Double) {
            updateLocalScrolling()
            // SwiftTerm also calls this after synchronized output, even when
            // nothing scrolled. Only an actual viewport change invalidates it.
            if let displayRow = cursorNavigation.displayRow, getTerminal().buffer.yDisp != displayRow {
                cancelCursorNavigation()
            }
            scheduleQuestionCheck()
            // No-op - URL underlines scroll naturally with content via absolute positioning
        }

        func setTerminalTitle(source: TerminalView, title: String) {
            onTitleChange?(title)
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            // No-op - size is managed externally
        }

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
            // No-op
        }

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            // Defense-in-depth: ignore SwiftTerm's own link-open requests while
            // mouse mode is active. Our gesture handlers already short-circuit
            // on `isMouseModeActive`; this guard catches the implicit
            // regex-link path SwiftTerm exposes through this delegate.
            guard !isMouseModeActive else { return }
            if link.hasPrefix("repo:") {
                if let path = RepositoryFileLink.path(linkTarget: link) {
                    onOpenPath?(path)
                }
                return
            }
            if let url = URL(string: link) {
                guard !url.isFileURL else { return }
                requestURLActions(url: url.absoluteString)
            }
        }

        func bell(source: TerminalView) {
            let now = CACurrentMediaTime()
            guard now - lastBellFeedbackAt >= 0.15 else { return }
            lastBellFeedbackAt = now
            bellFeedbackGenerator.notificationOccurred(.warning)
            bellFeedbackGenerator.prepare()
        }

        func clipboardCopy(source: TerminalView, content: Data) {
            if let string = String(data: content, encoding: .utf8) {
                @Dependency(ClipboardClient.self) var clipboard
                clipboard.setString(string)
            }
        }

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
            setNeedsLayout()
        }

        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {
            // No-op - iTerm2 specific sequences not needed
        }
    }
#endif
