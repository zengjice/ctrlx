#if os(iOS)
    import CtrlxCommon
    import CtrlxCore
    import CtrlxNetworking
    import SwiftTerm
    import UIKit

    /// CtrlX-owned iOS terminal keyboard accessory bar providing sticky `ctrl` and
    /// `alt` modifiers, common terminal symbols, repeatable vertical arrows, and
    /// the extended keyboard toggle without modifying external SwiftTerm.
    final class CtrlxTerminalAccessory: UIInputView, UIInputViewAudioFeedback {
        static let compactWidthThreshold: CGFloat = 380
        static let buttonPadding: CGFloat = 4
        static let verticalPadding: CGFloat = 4
        static let horizontalPadding: CGFloat = 2

        let buttonHeight: CGFloat
        weak var terminalView: InteractiveTerminalView?

        var repeatInitialDelay: Duration = .milliseconds(600)
        var repeatInterval: Duration = .milliseconds(100)

        private var isSyncingControlModifier = false
        var controlModifier = false {
            didSet {
                controlButton?.isSelected = controlModifier
                guard !isSyncingControlModifier else { return }
                isSyncingControlModifier = true
                terminalView?.controlModifier = controlModifier
                isSyncingControlModifier = false
            }
        }

        private var isSyncingAltModifier = false
        var altModifier = false {
            didSet {
                altButton?.isSelected = altModifier
                guard !isSyncingAltModifier else { return }
                isSyncingAltModifier = true
                terminalView?.metaModifier = altModifier
                isSyncingAltModifier = false
            }
        }

        var isExtendedKeyboardActive = false {
            didSet {
                keyboardButton?.isSelected = isExtendedKeyboardActive
            }
        }

        var modifierState: TerminalModifierState {
            TerminalModifierState(control: controlModifier, alt: altModifier)
        }

        private(set) var views: [UIView] = []
        private(set) var controlButton: UIButton?
        private(set) var altButton: UIButton?
        private(set) var keyboardButton: UIButton?
        private(set) var repeatTask: Task<Void, Never>?

        private var builtCompactLayout: Bool?

        init(
            frame: CGRect,
            buttonHeight: CGFloat = TerminalInputControlMetrics.buttonHeight,
            terminalView: InteractiveTerminalView
        ) {
            self.buttonHeight = buttonHeight
            self.terminalView = terminalView
            let sizedFrame = CGRect(
                x: frame.origin.x,
                y: frame.origin.y,
                width: max(frame.width, 320),
                height: buttonHeight + Self.verticalPadding * 2
            )
            super.init(frame: sizedFrame, inputViewStyle: .keyboard)
            allowsSelfSizing = true
            setupUI()
            observeNotifications(for: terminalView)
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
                self.refreshButtonAppearance()
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        var enableInputClicksWhenVisible: Bool {
            true
        }

        override var intrinsicContentSize: CGSize {
            CGSize(width: UIView.noIntrinsicMetric, height: buttonHeight + Self.verticalPadding * 2)
        }

        override var bounds: CGRect {
            didSet {
                guard bounds.size != oldValue.size else { return }
                let compact = usesCompactLayout
                if builtCompactLayout != compact || views.isEmpty {
                    setupUI()
                } else {
                    setNeedsLayout()
                }
            }
        }

        var usesCompactLayout: Bool {
            bounds.width < Self.compactWidthThreshold
        }

        func clearModifiers() {
            if controlModifier {
                controlModifier = false
            }
            if altModifier {
                altModifier = false
            }
        }

        func cancelRepeat() {
            repeatTask?.cancel()
            repeatTask = nil
        }

        func resetInteractiveState() {
            clearModifiers()
            cancelRepeat()
        }

        func setupUI() {
            for view in views {
                view.removeFromSuperview()
            }
            views.removeAll(keepingCapacity: true)

            let compact = usesCompactLayout
            builtCompactLayout = compact

            let control = makeButton(
                title: compact ? "" : "ctrl",
                symbol: compact ? .control : nil,
                action: #selector(toggleControl(_:)),
                isNormal: false,
                accessibilityLabel: "Control",
                accessibilityIdentifier: "terminal-accessory-ctrl"
            )
            control.isSelected = controlModifier
            controlButton = control

            let alt = makeButton(
                title: compact ? "" : "alt",
                symbol: compact ? .option : nil,
                action: #selector(toggleAlt(_:)),
                isNormal: false,
                accessibilityLabel: "Alt",
                accessibilityIdentifier: "terminal-accessory-alt"
            )
            alt.isSelected = altModifier
            altButton = alt

            let tab = makeButton(
                title: "",
                symbol: .arrowRightToLineCompact,
                action: #selector(sendTab(_:)),
                isNormal: false,
                accessibilityLabel: "Tab",
                accessibilityIdentifier: "terminal-accessory-tab"
            )

            let tilde = makeButton(
                title: "~",
                symbol: nil,
                action: #selector(sendTilde(_:)),
                isNormal: true,
                accessibilityLabel: "Tilde",
                accessibilityIdentifier: "terminal-accessory-tilde"
            )

            let pipe = makeButton(
                title: "|",
                symbol: nil,
                action: #selector(sendPipe(_:)),
                isNormal: true,
                accessibilityLabel: "Pipe",
                accessibilityIdentifier: "terminal-accessory-pipe"
            )

            let slash = makeButton(
                title: "/",
                symbol: nil,
                action: #selector(sendSlash(_:)),
                isNormal: true,
                accessibilityLabel: "Slash",
                accessibilityIdentifier: "terminal-accessory-slash"
            )

            let dash = makeButton(
                title: "-",
                symbol: nil,
                action: #selector(sendDash(_:)),
                isNormal: true,
                accessibilityLabel: "Dash",
                accessibilityIdentifier: "terminal-accessory-dash"
            )

            let down = makeAutoRepeatButton(
                symbol: .arrowDown,
                action: #selector(pressDown(_:)),
                accessibilityLabel: "Down Arrow",
                accessibilityIdentifier: "terminal-accessory-down"
            )

            let up = makeAutoRepeatButton(
                symbol: .arrowUp,
                action: #selector(pressUp(_:)),
                accessibilityLabel: "Up Arrow",
                accessibilityIdentifier: "terminal-accessory-up"
            )

            let keyboard = makeButton(
                title: "",
                symbol: .keyboardChevronCompactDown,
                action: #selector(toggleExtendedKeyboard(_:)),
                isNormal: false,
                accessibilityLabel: "Extended Keyboard",
                accessibilityIdentifier: "terminal-accessory-keyboard"
            )
            keyboard.isSelected = isExtendedKeyboardActive
            keyboardButton = keyboard

            views = [control, alt, tab, tilde, pipe, slash, dash, down, up, keyboard]
            for view in views {
                addSubview(view)
            }
            layoutSubviews()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard !views.isEmpty else { return }
            let horizontalInset = Self.horizontalPadding
            let gaps = Self.buttonPadding * CGFloat(views.count - 1)
            let availableWidth = max(0, bounds.width - horizontalInset * 2 - gaps)
            let keyWidth = availableWidth / CGFloat(views.count)
            var x = horizontalInset
            for view in views {
                view.frame = CGRect(x: x, y: Self.verticalPadding, width: keyWidth, height: buttonHeight)
                x += keyWidth + Self.buttonPadding
            }
        }

        // MARK: - Actions

        @objc
        func toggleControl(_: UIButton) {
            UIDevice.current.playInputClick()
            controlModifier.toggle()
        }

        @objc
        func toggleAlt(_: UIButton) {
            UIDevice.current.playInputClick()
            altModifier.toggle()
        }

        @objc
        func sendTab(_: UIButton) {
            UIDevice.current.playInputClick()
            _ = terminalView?.sendAccessoryKey(.tab)
        }

        @objc
        func sendTilde(_: UIButton) {
            UIDevice.current.playInputClick()
            _ = terminalView?.sendAccessoryKey(.text("~"))
        }

        @objc
        func sendPipe(_: UIButton) {
            UIDevice.current.playInputClick()
            _ = terminalView?.sendAccessoryKey(.text("|"))
        }

        @objc
        func sendSlash(_: UIButton) {
            UIDevice.current.playInputClick()
            _ = terminalView?.sendAccessoryKey(.text("/"))
        }

        @objc
        func sendDash(_: UIButton) {
            UIDevice.current.playInputClick()
            _ = terminalView?.sendAccessoryKey(.text("-"))
        }

        @objc
        func pressDown(_: UIButton) {
            startAutoRepeat(for: .down)
        }

        @objc
        func pressUp(_: UIButton) {
            startAutoRepeat(for: .up)
        }

        @objc
        func stopAutoRepeat(_: UIButton) {
            cancelRepeat()
        }

        @objc
        func toggleExtendedKeyboard(_: UIButton) {
            UIDevice.current.playInputClick()
            cancelRepeat()
            terminalView?.toggleExtendedKeyboard()
        }

        // MARK: - Repeat Handling

        private func startAutoRepeat(for key: TmuxKey) {
            cancelRepeat()
            UIDevice.current.playInputClick()
            guard let terminalView else { return }
            let capturedToken = terminalView.currentInputSessionToken()
            guard terminalView.canSendAccessoryInput(expectedSessionToken: capturedToken) else { return }
            let suppressRepeat = terminalView.sendAccessoryKey(key, expectedSessionToken: capturedToken)
            // Holding a repeatable arrow while Alt (or Ctrl+Alt) is active emits
            // once and stops auto-repeat until touch release.
            guard !suppressRepeat else { return }

            let initialDelay = repeatInitialDelay
            let interval = repeatInterval
            repeatTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: initialDelay)
                } catch {
                    return
                }
                while !Task.isCancelled {
                    guard
                        let self,
                        let terminal = self.terminalView,
                        terminal.canSendAccessoryInput(expectedSessionToken: capturedToken) else {
                        self?.cancelRepeat()
                        return
                    }
                    let shouldStop = terminal.sendAccessoryKey(key, expectedSessionToken: capturedToken)
                    if shouldStop {
                        self.cancelRepeat()
                        return
                    }
                    do {
                        try await Task.sleep(for: interval)
                    } catch {
                        return
                    }
                }
            }
        }

        // MARK: - Notifications

        private func observeNotifications(for terminalView: InteractiveTerminalView) {
            let center = NotificationCenter.default
            center.addObserver(
                self,
                selector: #selector(handleControlModifierReset(_:)),
                name: .terminalViewControlModifierReset,
                object: terminalView
            )
            center.addObserver(
                self,
                selector: #selector(handleMetaModifierReset(_:)),
                name: .terminalViewMetaModifierReset,
                object: terminalView
            )
            center.addObserver(
                self,
                selector: #selector(handleAppLifecycleReset(_:)),
                name: UIApplication.willResignActiveNotification,
                object: nil
            )
            center.addObserver(
                self,
                selector: #selector(handleAppLifecycleReset(_:)),
                name: UIApplication.didEnterBackgroundNotification,
                object: nil
            )
        }

        @objc
        private func handleControlModifierReset(_: Notification) {
            guard !isSyncingControlModifier else { return }
            isSyncingControlModifier = true
            controlModifier = false
            isSyncingControlModifier = false
        }

        @objc
        private func handleMetaModifierReset(_: Notification) {
            guard !isSyncingAltModifier else { return }
            isSyncingAltModifier = true
            altModifier = false
            isSyncingAltModifier = false
        }

        @objc
        private func handleAppLifecycleReset(_: Notification) {
            resetInteractiveState()
        }

        // MARK: - Button Construction

        private func makeAutoRepeatButton(
            symbol: Symbols,
            action: Selector,
            accessibilityLabel: String,
            accessibilityIdentifier: String
        ) -> UIButton {
            let button = makeButton(
                title: "",
                symbol: symbol,
                action: action,
                isNormal: true,
                accessibilityLabel: accessibilityLabel,
                accessibilityIdentifier: accessibilityIdentifier
            )
            button.addTarget(self, action: #selector(stopAutoRepeat(_:)), for: .touchUpInside)
            button.addTarget(self, action: #selector(stopAutoRepeat(_:)), for: .touchUpOutside)
            button.addTarget(self, action: #selector(stopAutoRepeat(_:)), for: .touchCancel)
            return button
        }

        private func makeButton(
            title: String,
            symbol: Symbols?,
            action: Selector,
            isNormal: Bool,
            accessibilityLabel: String,
            accessibilityIdentifier: String
        ) -> UIButton {
            let button = TerminalKeycapButton(
                isNormal: isNormal,
                symbol: symbol,
                symbolPointSize: 14
            )
            button.addTarget(self, action: action, for: .touchDown)
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = UIFont.systemFont(
                ofSize: usesCompactLayout ? 12 : 14,
                weight: isNormal ? .regular : .medium
            )
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.titleLabel?.minimumScaleFactor = 0.75
            button.titleLabel?.numberOfLines = 1
            button.accessibilityLabel = accessibilityLabel
            button.accessibilityIdentifier = accessibilityIdentifier
            return button
        }

        private func refreshButtonAppearance() {
            for case let button as TerminalKeycapButton in views {
                button.applyPalette()
            }
        }
    }

    /// Extended terminal keyboard (`⌨` panel) sending complete `TmuxKey`
    /// sequences directly so Shift chords, `F1`–`F10`, `ins`, `home`, `end`,
    /// `pgup`, `pgdn`, and `del` never get split or dropped by byte re-parsing.
    final class CtrlxTerminalKeyboardView: UIView {
        static let minimumHeight: CGFloat = 4 * 44 + 20

        private enum KeyAction {
            /// Direct extended sequence (never combines with or clears sticky Ctrl/Alt).
            case direct([TmuxKey])
            /// Symbol key (honors sticky modifiers when active, sends literal when inactive).
            case symbol(String)
        }

        private struct KeySpec {
            let title: String
            let symbol: Symbols?
            let isNormal: Bool
            let accessibilityLabel: String
            let accessibilityIdentifier: String
            let action: KeyAction
        }

        weak var terminalView: InteractiveTerminalView?
        private(set) var views: [UIView] = []

        private var rowButtons: [[TerminalKeycapButton]] = []
        private var actionsByButton: [ObjectIdentifier: KeyAction] = [:]

        private static let keyRows: [[KeySpec]] = [
            [
                .init(title: "⇧←", symbol: nil, isNormal: false, accessibilityLabel: "Shift Left Arrow", accessibilityIdentifier: "terminal-ext-shift-left", action: .direct([.text("\u{1b}[1;2D")])),
                .init(title: "⇧→", symbol: nil, isNormal: false, accessibilityLabel: "Shift Right Arrow", accessibilityIdentifier: "terminal-ext-shift-right", action: .direct([.text("\u{1b}[1;2C")])),
                .init(title: "⇧↑", symbol: nil, isNormal: false, accessibilityLabel: "Shift Up Arrow", accessibilityIdentifier: "terminal-ext-shift-up", action: .direct([.text("\u{1b}[1;2A")])),
                .init(title: "⇧↓", symbol: nil, isNormal: false, accessibilityLabel: "Shift Down Arrow", accessibilityIdentifier: "terminal-ext-shift-down", action: .direct([.text("\u{1b}[1;2B")])),
                .init(title: "⇧Tab", symbol: nil, isNormal: false, accessibilityLabel: "Shift Tab", accessibilityIdentifier: "terminal-ext-shift-tab", action: .direct([.backtab])),
                .init(title: "⇧Enter", symbol: nil, isNormal: false, accessibilityLabel: "Shift Enter", accessibilityIdentifier: "terminal-ext-shift-enter", action: .direct([.shiftEnter])),
            ],
            [
                .init(title: "F1", symbol: nil, isNormal: true, accessibilityLabel: "F1", accessibilityIdentifier: "terminal-ext-f1", action: .direct([.text("\u{1b}OP")])),
                .init(title: "F2", symbol: nil, isNormal: true, accessibilityLabel: "F2", accessibilityIdentifier: "terminal-ext-f2", action: .direct([.text("\u{1b}OQ")])),
                .init(title: "F3", symbol: nil, isNormal: true, accessibilityLabel: "F3", accessibilityIdentifier: "terminal-ext-f3", action: .direct([.text("\u{1b}OR")])),
                .init(title: "F4", symbol: nil, isNormal: true, accessibilityLabel: "F4", accessibilityIdentifier: "terminal-ext-f4", action: .direct([.text("\u{1b}OS")])),
                .init(title: "F5", symbol: nil, isNormal: true, accessibilityLabel: "F5", accessibilityIdentifier: "terminal-ext-f5", action: .direct([.text("\u{1b}[15~")])),
                .init(title: "F6", symbol: nil, isNormal: true, accessibilityLabel: "F6", accessibilityIdentifier: "terminal-ext-f6", action: .direct([.text("\u{1b}[17~")])),
                .init(title: "F7", symbol: nil, isNormal: true, accessibilityLabel: "F7", accessibilityIdentifier: "terminal-ext-f7", action: .direct([.text("\u{1b}[18~")])),
                .init(title: "F8", symbol: nil, isNormal: true, accessibilityLabel: "F8", accessibilityIdentifier: "terminal-ext-f8", action: .direct([.text("\u{1b}[19~")])),
                .init(title: "F9", symbol: nil, isNormal: true, accessibilityLabel: "F9", accessibilityIdentifier: "terminal-ext-f9", action: .direct([.text("\u{1b}[20~")])),
                .init(title: "F10", symbol: nil, isNormal: true, accessibilityLabel: "F10", accessibilityIdentifier: "terminal-ext-f10", action: .direct([.text("\u{1b}[21~")])),
            ],
            [
                .init(title: "[", symbol: nil, isNormal: true, accessibilityLabel: "Left Bracket", accessibilityIdentifier: "terminal-ext-lbracket", action: .symbol("[")),
                .init(title: "]", symbol: nil, isNormal: true, accessibilityLabel: "Right Bracket", accessibilityIdentifier: "terminal-ext-rbracket", action: .symbol("]")),
                .init(title: "{", symbol: nil, isNormal: true, accessibilityLabel: "Left Brace", accessibilityIdentifier: "terminal-ext-lbrace", action: .symbol("{")),
                .init(title: "}", symbol: nil, isNormal: true, accessibilityLabel: "Right Brace", accessibilityIdentifier: "terminal-ext-rbrace", action: .symbol("}")),
                .init(title: "<", symbol: nil, isNormal: true, accessibilityLabel: "Less Than", accessibilityIdentifier: "terminal-ext-lt", action: .symbol("<")),
                .init(title: ">", symbol: nil, isNormal: true, accessibilityLabel: "Greater Than", accessibilityIdentifier: "terminal-ext-gt", action: .symbol(">")),
                .init(title: "&", symbol: nil, isNormal: true, accessibilityLabel: "Ampersand", accessibilityIdentifier: "terminal-ext-amp", action: .symbol("&")),
                .init(title: "ins", symbol: nil, isNormal: false, accessibilityLabel: "Insert", accessibilityIdentifier: "terminal-ext-ins", action: .direct([.text("\u{1b}[2~")])),
                .init(title: "home", symbol: nil, isNormal: false, accessibilityLabel: "Home", accessibilityIdentifier: "terminal-ext-home", action: .direct([.home])),
                .init(title: "pgup", symbol: nil, isNormal: false, accessibilityLabel: "Page Up", accessibilityIdentifier: "terminal-ext-pgup", action: .direct([.pageUp])),
            ],
            [
                .init(title: "+", symbol: nil, isNormal: true, accessibilityLabel: "Plus", accessibilityIdentifier: "terminal-ext-plus", action: .symbol("+")),
                .init(title: "-", symbol: nil, isNormal: true, accessibilityLabel: "Minus", accessibilityIdentifier: "terminal-ext-minus", action: .symbol("-")),
                .init(title: "*", symbol: nil, isNormal: true, accessibilityLabel: "Asterisk", accessibilityIdentifier: "terminal-ext-star", action: .symbol("*")),
                .init(title: "=", symbol: nil, isNormal: true, accessibilityLabel: "Equals", accessibilityIdentifier: "terminal-ext-equal", action: .symbol("=")),
                .init(title: "%", symbol: nil, isNormal: true, accessibilityLabel: "Percent", accessibilityIdentifier: "terminal-ext-percent", action: .symbol("%")),
                .init(title: "`", symbol: nil, isNormal: true, accessibilityLabel: "Backtick", accessibilityIdentifier: "terminal-ext-backtick", action: .symbol("`")),
                .init(title: "\\", symbol: nil, isNormal: true, accessibilityLabel: "Backslash", accessibilityIdentifier: "terminal-ext-backslash", action: .symbol("\\")),
                .init(title: "", symbol: .deleteForward, isNormal: false, accessibilityLabel: "Forward Delete", accessibilityIdentifier: "terminal-ext-del", action: .direct([.delete])),
                .init(title: "end", symbol: nil, isNormal: false, accessibilityLabel: "End", accessibilityIdentifier: "terminal-ext-end", action: .direct([.end])),
                .init(title: "pgdn", symbol: nil, isNormal: false, accessibilityLabel: "Page Down", accessibilityIdentifier: "terminal-ext-pgdn", action: .direct([.pageDown])),
            ],
        ]

        init(frame: CGRect, terminalView: InteractiveTerminalView?) {
            self.terminalView = terminalView
            let sizedFrame = CGRect(
                origin: frame.origin,
                size: CGSize(
                    width: max(frame.width, 320),
                    height: max(frame.height, Self.minimumHeight)
                )
            )
            super.init(frame: sizedFrame)
            backgroundColor = .clear
            buildUI()
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
                self.refreshButtonAppearance()
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard !rowButtons.isEmpty, bounds.width > 0 else { return }

            let bottomPad: CGFloat = 20
            let slotHeight = max(32, (bounds.height - bottomPad) / CGFloat(rowButtons.count))
            let yPadding = min(slotHeight * 0.1, 4)
            var y = yPadding

            for row in rowButtons {
                let slotWidth = bounds.width / CGFloat(max(1, row.count))
                let xPadding = min(slotWidth * 0.1, 4)
                var x = xPadding
                for button in row {
                    button.frame = CGRect(
                        x: x,
                        y: y,
                        width: max(0, slotWidth - xPadding * 2),
                        height: max(0, slotHeight - yPadding * 2)
                    )
                    x += slotWidth
                }
                y += slotHeight
            }
        }

        private func buildUI() {
            for view in views {
                view.removeFromSuperview()
            }
            views.removeAll(keepingCapacity: true)
            rowButtons.removeAll(keepingCapacity: true)
            actionsByButton.removeAll(keepingCapacity: true)

            for row in Self.keyRows {
                var buttons: [TerminalKeycapButton] = []
                for spec in row {
                    let button = TerminalKeycapButton(
                        isNormal: spec.isNormal,
                        symbol: spec.symbol,
                        symbolPointSize: 14
                    )
                    if spec.symbol == nil {
                        button.setTitle(spec.title, for: .normal)
                    }
                    button.titleLabel?.font = UIFont.systemFont(
                        ofSize: 14,
                        weight: spec.isNormal ? .regular : .medium
                    )
                    button.titleLabel?.adjustsFontSizeToFitWidth = true
                    button.titleLabel?.minimumScaleFactor = 0.7
                    button.titleLabel?.numberOfLines = 1
                    button.accessibilityLabel = spec.accessibilityLabel
                    button.accessibilityIdentifier = spec.accessibilityIdentifier
                    button.addTarget(self, action: #selector(handleKeyPress(_:)), for: .touchDown)
                    actionsByButton[ObjectIdentifier(button)] = spec.action
                    buttons.append(button)
                    views.append(button)
                    addSubview(button)
                }
                rowButtons.append(buttons)
            }
            setNeedsLayout()
        }

        @objc
        private func handleKeyPress(_ sender: UIButton) {
            guard let action = actionsByButton[ObjectIdentifier(sender)] else { return }
            UIDevice.current.playInputClick()
            switch action {
            case let .direct(keys):
                terminalView?.sendExtendedKeyboardKeys(keys)
            case let .symbol(character):
                _ = terminalView?.sendAccessoryKey(.text(character))
            }
        }

        private func refreshButtonAppearance() {
            for case let button as TerminalKeycapButton in views {
                button.applyPalette()
            }
        }
    }

    // MARK: - Keycap Button

    private final class TerminalKeycapButton: UIButton {
        private static let foregroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark ? .white : .black
        }

        private static let normalBackgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 1, alpha: 0.30)
                : .white
        }

        private static let secondaryBackgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 1, alpha: 0.14)
                : UIColor(red: 171 / 255, green: 177 / 255, blue: 186 / 255, alpha: 1)
        }

        let isNormal: Bool
        let symbol: Symbols?
        let symbolPointSize: CGFloat

        init(isNormal: Bool, symbol: Symbols?, symbolPointSize: CGFloat) {
            self.isNormal = isNormal
            self.symbol = symbol
            self.symbolPointSize = symbolPointSize
            super.init(frame: .zero)
            layer.cornerRadius = 5
            layer.masksToBounds = false
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOffset = CGSize(width: 0, height: 1)
            layer.shadowRadius = 0
            layer.shadowOpacity = 0.28
            applyPalette()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var isSelected: Bool {
            didSet {
                applyPalette()
            }
        }

        override var isHighlighted: Bool {
            didSet {
                alpha = isHighlighted ? 0.72 : 1
            }
        }

        func applyPalette() {
            let fg: UIColor = isSelected ? .white : Self.foregroundColor
            let bg: UIColor = if isSelected {
                tintColor ?? .systemBlue
            } else {
                isNormal ? Self.normalBackgroundColor : Self.secondaryBackgroundColor
            }
            backgroundColor = bg
            setTitleColor(fg, for: .normal)
            setTitleColor(.white, for: .selected)
            if let symbol {
                let config = UIImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .medium)
                let resolvedFG = fg.resolvedColor(with: traitCollection)
                if let image = symbol.uiImage(configuration: config) {
                    setImage(image.withTintColor(resolvedFG, renderingMode: .alwaysOriginal), for: .normal)
                    setImage(image.withTintColor(.white, renderingMode: .alwaysOriginal), for: .selected)
                }
            }
        }
    }
#endif
