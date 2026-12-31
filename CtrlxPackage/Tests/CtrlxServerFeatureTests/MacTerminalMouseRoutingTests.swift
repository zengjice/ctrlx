#if os(macOS)
    @testable import CtrlxCore
    import AppKit
    import ConcurrencyExtras
    import CtrlxCommon
    import CtrlxNetworking
    import Dependencies
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerFeature

    /// The CLI test process has no foreground app; only window activation is supplied.
    @MainActor
    final private class TerminalMouseTestWindow: NSWindow {
        var keyForTesting = false
        override var isKeyWindow: Bool {
            keyForTesting
        }
    }

    @MainActor
    @Suite("Mac terminal mouse routing", .serialized)
    struct MacTerminalMouseRoutingTests {
        @Test("Content right clicks preserve selection, keyboard focus and terminal input", arguments: [0, 1], [false, true])
        func contentMenuMouseOwnership(paneIndex: Int, mouseMode: Bool) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[paneIndex]
            try drag(in: view)
            let selection = view.getSelectedTextTrimmed()
            panes[1 - paneIndex].focusTerminal()
            if mouseMode {
                enableMouseMode(1_002, in: view)
            }
            var raw: [Data] = []
            var keys: [TmuxKey] = []
            var menus = 0
            view.onRawInput = { raw.append($0) }
            view.onInput = { keys += $0 }
            view.onContextMenu = {
                menus += 1
                return []
            }
            let recipient = try mouseRecipient(in: view)
            try recipient.rightMouseDown(with: rightMouse(.rightMouseDown, in: view))
            view.feed(byteArray: Array("\u{1b}[4;1Houtput while menu is open".utf8)[...])
            try recipient.rightMouseDragged(with: rightMouse(.rightMouseDragged, in: view, modifiers: .option))
            try recipient.rightMouseUp(with: rightMouse(.rightMouseUp, in: view, modifiers: .option))
            #expect(menus == 1)
            #expect(raw.isEmpty && keys.isEmpty)
            #expect(view.getSelectedTextTrimmed() == selection)
            #expect(window.firstResponder === panes[1 - paneIndex].terminalView)
        }

        @Test("Option right click preserves complete SGR, pixel and legacy mouse sequences", arguments: [false, true], [1_006, 1_016, 0])
        func contentMenuOptionBypass(releaseOption: Bool, encoding: Int) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            enableMouseMode(1_002, in: view)
            if encoding == 1_016 {
                view.feed(byteArray: Array("\u{1b}[?1016h".utf8)[...])
            } else if encoding == 0 {
                view.feed(byteArray: Array("\u{1b}[?1006l".utf8)[...])
            }
            var raw: [Data] = []
            view.onRawInput = { raw.append($0) }
            view.onContextMenu = { Issue.record("Option right click must bypass CtrlX")
                return []
            }
            let recipient = try mouseRecipient(in: view)
            try recipient.rightMouseDown(with: rightMouse(.rightMouseDown, in: view, modifiers: .option))
            let flags: NSEvent.ModifierFlags = releaseOption ? [] : .option
            try recipient.rightMouseDragged(with: rightMouse(.rightMouseDragged, in: view, modifiers: flags))
            try recipient.rightMouseUp(with: rightMouse(.rightMouseUp, in: view, modifiers: flags))
            if encoding == 0 {
                #expect(raw == [
                    Data([0x1B, 0x5B, 0x4D, 42, 37, 38]),
                    Data([0x1B, 0x5B, 0x4D, releaseOption ? 66 : 74, 37, 38]),
                    Data([0x1B, 0x5B, 0x4D, releaseOption ? 35 : 43, 37, 38]),
                ])
            } else {
                let x = encoding == 1_006 ? 5 : Int(view.cellSize.width * 4.5)
                let y = encoding == 1_006 ? 6 : Int(view.cellSize.height * 5.5)
                let expected = [
                    "\u{1b}[<10;\(x);\(y)M",
                    "\u{1b}[<\(releaseOption ? 34 : 42);\(x);\(y)M",
                    "\u{1b}[<\(releaseOption ? 2 : 10);\(x);\(y)m",
                ].map { Data($0.utf8) }
                #expect(raw == expected)
            }
            let ordinaryRelease = Array("\u{1b}[<0;5;6m".utf8)
            view.send(source: view.terminalView, data: ordinaryRelease[...])
            #expect(raw.last == Data(ordinaryRelease))
        }

        @Test("The composer and non-right-click events do not open the content menu")
        func contentMenuEligibility() throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[0]
            var menus = 0
            view.onContextMenu = { menus += 1
                return []
            }
            view.isEditorActive = true
            let editorItems = try view.contentMenuItems(for: rightMouse(.rightMouseDown, in: view))
            #expect(editorItems == nil)
            view.isEditorActive = false
            let releaseItems = try view.contentMenuItems(for: rightMouse(.rightMouseUp, in: view))
            #expect(releaseItems == nil)
            #expect(menus == 0)
        }

        @Test("Copy Terminal Text reads the clicked terminal without changing its selection or sending input")
        func copyTerminalContent() throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            try drag(in: view)
            let selection = view.getSelectedTextTrimmed()
            let copied = LockIsolated("")
            var input: [TmuxKey] = []
            view.onInput = { input += $0 }
            view.onContextMenu = { [.button(title: "Close Tab", action: { })] }
            try withDependencies {
                $0[ClipboardClient.self].setString = { copied.setValue($0) }
            } operation: {
                let items = try #require(view.contentMenuItems(for: rightMouse(.rightMouseDown, in: view)))
                for item in items {
                    if case let .button(title, _, _, _, action) = item, title == "Copy Terminal Text" {
                        action()
                    }
                }
            }
            #expect(copied.value.contains("alpha bravo charlie"))
            #expect(view.getSelectedTextTrimmed() == selection)
            #expect(input.isEmpty)
        }

        private func rightMouse(_ type: NSEvent.EventType, in view: InteractiveTerminalView, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            let window = try #require(view.window)
            return try #require(NSEvent.mouseEvent(
                with: type, location: view.terminalView.convert(NSPoint(x: view.cellSize.width * 4.5, y: view.terminalView.frame.height - view.cellSize.height * 5.5), to: nil),
                modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }

        @Test("Focus Fit requires a real first-responder transition")
        func focusRestoration() {
            let (window, panes) = makeTerminalWindow(key: true)
            defer { withExtendedLifetime(window) { } }
            let view = panes[0]
            window.makeFirstResponder(nil)
            var restorations = 0
            var notifications = 0
            view.onFocusRestored = { restorations += 1 }
            view.onBecomeFirstResponder = { notifications += 1 }

            #expect(view.focusTerminal())
            #expect(restorations == 1)
            #expect(view.focusTerminal())
            #expect(restorations == 1)
            #expect(notifications == 2)
            #expect(panes[1].focusTerminal())
            #expect(view.focusTerminal())
            #expect(restorations == 2)
        }

        @Test("Hidden bootstrap defers focus Fit and checks focus again at reveal", arguments: [false, true])
        func hiddenFocusRestoration(focusLeaves: Bool) {
            let (window, panes) = makeTerminalWindow(key: true)
            defer { withExtendedLifetime(window) { } }
            let view = panes[0]
            window.makeFirstResponder(nil)
            var restorations = 0
            view.onFocusRestored = { restorations += 1 }
            view.isHidden = true
            #expect(view.focusTerminal())
            #expect(view.focusTerminal())
            #expect(restorations == 0)
            if focusLeaves {
                #expect(panes[1].focusTerminal())
            }

            view.isHidden = false
            view.completePendingFocusRestoration()
            view.completePendingFocusRestoration()
            #expect(restorations == (focusLeaves ? 0 : 1))
            #expect(view.focusTerminal())
            #expect(restorations == 1)
        }

        @Test("View updates defer focus routing and Fit until SwiftUI has finished", arguments: [false, true])
        func focusAfterViewUpdate(requiresAutoFocus: Bool) async {
            let (window, panes) = makeTerminalWindow(key: true)
            let view = panes[0]
            defer { view.stopQuestionChecks()
                withExtendedLifetime(window) { }
            }
            window.makeFirstResponder(nil)
            view.autoFocusEnabled = requiresAutoFocus
            var restorations = 0
            var notifications = 0
            view.onFocusRestored = { restorations += 1 }
            view.onBecomeFirstResponder = { notifications += 1 }

            view.restoreFocusAfterViewUpdate(requiresAutoFocus: requiresAutoFocus)
            #expect(restorations == 0 && notifications == 0)
            #expect(window.firstResponder !== view.terminalView)
            await Task.megaYield()
            #expect(window.firstResponder === view.terminalView)
            #expect(restorations == 1 && notifications == 1)
        }

        @Test("A deferred focus cannot steal input after Chat, editor, pane or window changes", arguments: ["chat", "editor", "pane", "window", "detached"])
        func staleFocusAfterViewUpdate(change: String) async {
            let (window, panes) = makeTerminalWindow(key: true)
            let view = panes[0]
            defer { withExtendedLifetime(window) { } }
            window.makeFirstResponder(nil)
            view.autoFocusEnabled = true
            var callbacks = 0
            view.onFocusRestored = { callbacks += 1 }
            view.onBecomeFirstResponder = { callbacks += 1 }
            view.restoreFocusAfterViewUpdate(requiresAutoFocus: true)
            switch change {
            case "chat": view.isHidden = true
            case "editor": view.isEditorActive = true
            case "pane": view.autoFocusEnabled = false
            case "window": (window as? TerminalMouseTestWindow)?.keyForTesting = false
            default: view.removeFromSuperview()
            }
            await Task.megaYield()
            #expect(callbacks == 0)
            #expect(window.firstResponder !== view.terminalView)
        }

        @Test("Initial terminal focus rechecks Chat visibility after attachment")
        func initialFocusDoesNotStealChatInput() async {
            let (window, panes) = makeTerminalWindow(key: true)
            let view = panes[0]
            defer { withExtendedLifetime(window) { } }
            view.removeFromSuperview()
            view.autoFocusEnabled = true
            window.contentView?.addSubview(view)
            view.autoFocusEnabled = false
            view.isHidden = true
            window.makeFirstResponder(nil)
            var callbacks = 0
            view.onBecomeFirstResponder = { callbacks += 1 }
            await Task.megaYield()
            #expect(callbacks == 0)
            #expect(window.firstResponder !== view.terminalView)
        }

        @Test("Mouse focus never becomes a deferred bootstrap Fit", arguments: [false, true])
        func hiddenMouseFocus(previousProgrammaticFocus: Bool) {
            let (window, panes) = makeTerminalWindow(key: true)
            defer { withExtendedLifetime(window) { } }
            let view = panes[0]
            window.makeFirstResponder(nil)
            var restorations = 0
            view.onFocusRestored = { restorations += 1 }
            view.isHidden = true
            if previousProgrammaticFocus {
                #expect(view.focusTerminal())
            }
            #expect(view.focusTerminal(source: .mouse))
            #expect(restorations == 0)

            view.isHidden = false
            view.completePendingFocusRestoration()
            #expect(view.focusTerminal())
            #expect(restorations == 0)
            #expect(panes[1].focusTerminal())
            #expect(view.focusTerminal())
            #expect(restorations == 1)
        }

        @Test("Content clicks recheck live size after a Mac or iOS resize, including Agent mouse tracking", arguments: [(false, 0), (true, 0), (false, 1_000), (false, 1_002), (false, 1_003)], [false, true])
        func resizedContentClick(configuration: (resizedViewport: Bool, mouseMode: Int), fromOtherPane: Bool) async throws {
            let (window, panes) = makeTerminalWindow(key: true)
            defer { withExtendedLifetime(window) { } }
            let view = panes[0]
            let target = TerminalTabFit.Target(hostID: nil, sessionName: "dev", windowID: "@1")
            var fit = TerminalTabFit()
            var requests: [ResizeTmuxPane] = []
            @MainActor
            func grid() -> ResizeTmuxPane {
                .init(width: Int(view.bounds.width / view.cellSize.width), height: Int(view.bounds.height / view.cellSize.height), userInitiated: true)
            }
            var liveGrid = grid()
            var resizes = 0
            fit.recordFit(for: target, request: grid())
            @MainActor
            func interact(_ interaction: TerminalViewportInteraction) {
                let request = grid()
                interaction.requestFit(&fit, target: target, measuredRequest: request)
                if let request = fit.takeRequest(for: target, isAvailable: true, isPresentationReady: true, measuredRequest: request) {
                    requests.append(request)
                    if liveGrid.width != request.width || liveGrid.height != request.height {
                        resizes += 1
                        liveGrid = request
                    }
                    fit.recordFit(for: target, request: request)
                }
            }
            view.onContentClick = { interact(.contentClick) }
            view.onFocusRestored = { interact(.focus) }
            var rawInput: [Data] = []
            view.onRawInput = { rawInput.append($0) }
            if configuration.mouseMode != 0 {
                enableMouseMode(configuration.mouseMode, in: view)
            }
            view.focusTerminal()
            #expect(window.isKeyWindow)
            if configuration.resizedViewport {
                window.setContentSize(NSSize(width: 1_800, height: 800))
                view.frame.size = NSSize(width: 1_000, height: 800)
                view.layoutSubtreeIfNeeded()
            } else {
                // Another Viewer changes tmux while this Mac retains its viewport and selected tab.
                liveGrid = .init(width: 40, height: 16, userInitiated: true)
                view.lockedDimensions = (cols: 40, rows: 16)
                view.getTerminal().resize(cols: 40, rows: 16)
                view.setTerminalSize(view.getOptimalFrameSize().size)
            }
            #expect(requests.isEmpty)
            for index in 0..<2 {
                if fromOtherPane {
                    panes[1].focusTerminal()
                }
                try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: [], afterStep: { _ in
                    #expect(requests.count == index)
                    #expect(window.firstResponder === view.terminalView)
                })
                if configuration.mouseMode != 0 {
                    #expect(rawInput.count == (index + 1) * 2)
                    #expect(rawInput.suffix(2).map { String(decoding: $0, as: UTF8.self).last } == ["M", "m"])
                } else {
                    #expect(rawInput.isEmpty)
                }
                try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
                #expect(requests == Array(repeating: grid(), count: index + 1))
                #expect(resizes == 1)
                #expect(window.firstResponder === view.terminalView)
            }
        }

        @Test("A Codex prompt tap fits after release; a voice hold never fits", arguments: [false, true])
        func voiceCandidateContentClick(hold: Bool) async throws {
            let (window, panes) = makeTerminalWindow(key: true)
            defer { withExtendedLifetime(window) { } }
            let view = panes[0]
            view.feed(byteArray: Array("\u{1b}[2J\u{1b}[H› ".utf8)[...])
            enableMouseMode(1_003, in: view)
            let router = TerminalQuickActionRouter()
            let endpoint = TerminalQuickActionEndpoint(hostID: nil, paneID: "%1", isVisible: { true }, enqueue: { _ in })
            endpoint.isReady = true
            router.focus(endpoint)
            view.voiceInputRouter = router
            view.voiceInputEndpoint = endpoint
            var clicks = 0
            var rawInput: [Data] = []
            view.onContentClick = { clicks += 1 }
            view.onRawInput = { rawInput.append($0) }
            try gesture(in: view, steps: [(.leftMouseDown, 20)], modifiers: [])
            #expect(rawInput.isEmpty && clicks == 0)
            if hold {
                try await Task.sleep(for: .milliseconds(450))
                #expect(router.voiceInputHold?.state == .pressed)
            }
            try gesture(in: view, steps: [(.leftMouseUp, 20)], modifiers: [])
            #expect(rawInput.count == (hold ? 0 : 2))
            #expect(clicks == 0)
            try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
            #expect(clicks == (hold ? 0 : 1))
            if hold {
                #expect(router.voiceInputHold?.state == .released)
            } else {
                #expect(router.voiceInputHold == nil)
            }
        }

        @Test("Main and detached windows accept only bound plain content activation clicks", arguments: ["detached", "main", "link", "mouse", "shift", "unbound"])
        func activationContentClick(action: String) async throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[0]
            var clicks = 0
            if action != "unbound" {
                view.onContentClick = { clicks += 1 }
            }
            if action == "link" {
                view.feed(byteArray: Array("\u{1b}[Hhttps://example.com".utf8)[...])
            }
            if action == "mouse" {
                enableMouseMode(1_002, in: view)
            }
            let event = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: view.terminalView.convert(
                    NSPoint(x: 2 * view.cellSize.width, y: view.terminalView.frame.height - view.cellSize.height / 2),
                    to: nil
                ),
                modifierFlags: action == "shift" ? .shift : [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            let recipient = try mouseRecipient(in: view)
            #expect(!window.isKeyWindow)
            let acceptsActivationClick = recipient.acceptsFirstMouse(for: event)
            #expect(acceptsActivationClick == (action == "detached" || action == "main" || action == "mouse"))
            if acceptsActivationClick {
                let testWindow = try #require(window as? TerminalMouseTestWindow)
                testWindow.keyForTesting = true
                try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: [])
                #expect(clicks == 0)
                try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
                #expect(clicks == 1)
            }
        }

        @Test("Selection and links never request Fit, including with Agent mouse tracking", arguments: ["drag", "doubleClick", "tripleClick", "link", "mouseDrag", "mouseDoubleClick", "mouseLink", "shift", "editor", "ime"], [false, true])
        func contentClickExclusions(action: String, fromOtherPane: Bool) async throws {
            let (window, panes) = makeTerminalWindow(key: true)
            defer { withExtendedLifetime(window) { } }
            let view = panes[0]
            panes[fromOtherPane ? 1 : 0].focusTerminal()
            var clicks = 0
            var links = 0
            view.onContentClick = { clicks += 1 }
            view.onFocusRestored = view.onContentClick
            view.frame.size = NSSize(width: 1_000, height: 600)
            view.layoutSubtreeIfNeeded()
            view.onOpenURL = { _, _ in links += 1
                return true
            }
            if action == "link" || action == "mouseLink" {
                view.feed(byteArray: Array("\u{1b}[Hhttps://example.com".utf8)[...])
            }
            if action.hasPrefix("mouse") {
                enableMouseMode(1_003, in: view)
            }
            if action == "editor" {
                view.isEditorActive = true
            }
            if action == "ime" {
                view.terminalView.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            if action == "drag" || action == "mouseDrag" {
                try drag(in: view)
            } else {
                try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: action == "shift" ? .shift : [])
                if action == "doubleClick" || action == "tripleClick" || action == "mouseDoubleClick" {
                    try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: [], clickCount: 2)
                    if action == "tripleClick" {
                        try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: [], clickCount: 3)
                    }
                }
            }
            try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
            #expect(clicks == 0)
            #expect(links == (action == "link" || action == "mouseLink" ? 1 : 0))
        }

        @Test("Delayed content clicks are cancelled by input or a stale presentation", arguments: ["key", "scroll", "focus", "hidden", "removed", "inactive", "stop"], [false, true])
        func pendingContentClickCancellation(action: String, mouseTracking: Bool) async throws {
            let (window, panes) = makeTerminalWindow(key: true)
            defer { withExtendedLifetime(window) { } }
            let view = panes[0]
            if mouseTracking {
                enableMouseMode(1_003, in: view)
            }
            var clicks = 0
            view.onContentClick = { clicks += 1 }
            let recipient = try mouseRecipient(in: view)
            try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: [])
            switch action {
            case "key":
                let event = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "a",
                    charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0
                ))
                _ = view.interceptTerminalKeyDown(event)
            case "scroll":
                recipient.scrollWheel(with: TerminalTestScrollEvent(
                    window: window, location: view.terminalView.convert(NSPoint(x: 20, y: 500), to: nil), modifiers: []
                ))
            case "focus": window.makeFirstResponder(panes[1].terminalView)
            case "hidden": view.isHidden = true
            case "inactive": (window as? TerminalMouseTestWindow)?.keyForTesting = false
            case "removed": view.removeFromSuperview()
            default: view.cancelVoiceInputPress()
            }
            try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
            #expect(clicks == 0)
        }

        @Test("Plain drag selects in both original and split panes", arguments: [0, 1])
        func plainSelection(paneIndex: Int) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[paneIndex]
            var rawInput: [Data] = []
            view.onRawInput = { rawInput.append($0) }

            try drag(in: view)

            #expect(view.getSelectedTextTrimmed() == "pha br")
            #expect(rawInput.isEmpty)
            #expect(window.firstResponder === view.terminalView)
        }

        @Test("Shift drag selects locally in every tracking mode", arguments: [1_000, 1_002, 1_003])
        func shiftSelection(mode: Int) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            enableMouseMode(mode, in: view)
            var rawInput: [Data] = []
            view.onRawInput = { rawInput.append($0) }

            try drag(in: view, modifiers: .shift)

            #expect(view.getSelectedTextTrimmed() == "pha br")
            #expect(rawInput.isEmpty)
        }

        @Test("Streaming output preserves ordinary and Shift selection in both panes", arguments: [0, 1], [false, true])
        func selectionDuringOutput(paneIndex: Int, holdShift: Bool) throws {
            try assertSelectionDuringOutput(paneIndex: paneIndex, modifiers: holdShift ? .shift : [])
        }

        @Test("Shift selection survives output while the app tracks the mouse", arguments: [1_000, 1_002, 1_003])
        func shiftSelectionDuringMouseTracking(mode: Int) throws {
            try assertSelectionDuringOutput(paneIndex: 1, modifiers: .shift, mouseMode: mode)
        }

        private func assertSelectionDuringOutput(
            paneIndex: Int,
            modifiers: NSEvent.ModifierFlags,
            mouseMode: Int? = nil
        ) throws {
            let clipboard = ClipboardClient.previewValue
            try withDependencies {
                $0[ClipboardClient.self] = clipboard
            } operation: {
                let (window, panes) = makeTerminalWindow()
                defer { withExtendedLifetime(window) { } }
                let view = panes[paneIndex]
                if let mouseMode {
                    enableMouseMode(mouseMode, in: view)
                }
                var rawInput: [Data] = []
                view.onRawInput = { rawInput.append($0) }
                view.autoCopyOnSelect = true
                view.preserveUserScroll = true

                try gesture(
                    in: view,
                    steps: [(.leftMouseDown, 1), (.leftMouseDragged, 2), (.leftMouseDragged, 8), (.leftMouseUp, 8)],
                    modifiers: modifiers,
                    afterStep: { step in
                        guard step == 1 || step == 2 else { return }
                        // Both shared Mac Host/Viewer feed entry points must
                        // keep the drag alive, including split control sequences.
                        view.feed(byteArray: Array("\u{1b}[?25h".utf8)[...])
                        let output = "\u{1b}[4;1Hstatus update\r\n"
                        for byte in output.utf8 {
                            view.feedPreservingScroll([byte][...])
                        }
                        #expect(view.getTerminal().getLine(row: 3)?.translateToString(trimRight: true) == "status update")
                    }
                )

                #expect(view.getSelectedTextTrimmed() == "pha br")
                #expect(clipboard.getString() == "pha br")
                #expect(rawInput.isEmpty)
                #expect(view.terminalView.allowMouseReporting)
            }
        }

        @Test("Ordinary app drag still reports press, motion and release", arguments: [1_002, 1_003])
        func applicationDrag(mode: Int) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            enableMouseMode(mode, in: view)
            var rawInput: [Data] = []
            view.onRawInput = { rawInput.append($0) }

            try drag(in: view)

            #expect(view.getSelectedTextTrimmed() == nil)
            #expect(mouseButtons(rawInput) == [0, 32, 32, 0])
            #expect(rawInput.last.map { String(decoding: $0, as: UTF8.self).hasSuffix("m") } == true)
        }

        @Test("Copy preserves selection; paste and direct shortcuts end it", arguments: ["copy", "paste", "control", "shiftEnter"])
        func explicitInputSelectionLifecycle(action: String) throws {
            let clipboard = ClipboardClient.previewValue
            try withDependencies {
                $0[ClipboardClient.self] = clipboard
            } operation: {
                let (window, panes) = makeTerminalWindow()
                defer { withExtendedLifetime(window) { } }
                let view = panes[1]
                try drag(in: view)
                var input: [TmuxKey] = []
                view.onInput = { input.append(contentsOf: $0) }
                clipboard.setString("pasted")
                let character = action == "copy" ? "c" : action == "paste" ? "v" : action == "control" ? "t" : "\r"
                let modifiers: NSEvent.ModifierFlags = action == "control" ? .control : action == "shiftEnter" ? .shift : .command
                let event = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: character,
                    charactersIgnoringModifiers: character, isARepeat: false,
                    keyCode: action == "shiftEnter" ? 36 : 17
                ))

                if action == "copy" || action == "paste" {
                    #expect(view.performKeyEquivalent(with: event))
                } else {
                    #expect(view.interceptTerminalKeyDown(event))
                }

                if action == "copy" {
                    #expect(view.getSelectedTextTrimmed() == "pha br")
                    #expect(clipboard.getString() == "pha br")
                    #expect(input.isEmpty)
                } else {
                    #expect(view.getSelectedTextTrimmed() == nil)
                    #expect(input == (action == "paste" ? [.text("pasted")] : action == "control" ? [.ctrl("t")] : [.shiftEnter]))
                }
            }
        }

        @MainActor
        final private class ShortcutTarget: NSObject {
            var calls = 0
            @objc
            func invoke(_ sender: Any?) {
                calls += 1
            }
        }

        @Test("Modified copy/paste keys reach the configured menu action with a focused terminal", arguments: ["copy", "text", "image"], [false, true])
        func configuredShortcutsWithTerminalFocus(payload: String, remote: Bool) throws {
            let image = ClipboardImage(data: Data([1, 2, 3]), format: .png)
            var clipboard = ClipboardClient.previewValue
            if payload == "image" {
                clipboard.getString = { nil }
            }
            clipboard.getImage = { image }
            try withDependencies { $0[ClipboardClient.self] = clipboard } operation: {
                for extra in [NSEvent.ModifierFlags.option, .control, .shift] {
                    let (window, panes) = makeTerminalWindow(key: true)
                    defer { withExtendedLifetime(window) { } }
                    let view = panes[1]
                    try drag(in: view)
                    view.focusTerminal()
                    view.scrollingPluginID = "codex"
                    clipboard.setString("clipboard marker")
                    var input: [TmuxKey] = []
                    var raw: [Data] = []
                    var images: [ClipboardImage] = []
                    view.onInput = { input += $0 }
                    view.onRawInput = { raw.append($0) }
                    if remote {
                        view.onImagePaste = { images.append($0)
                            return true
                        }
                    }

                    let key = payload == "copy" ? "c" : "v"
                    let binding = MacKeyBinding(key, modifiers: [.command, extra])
                    let shortcuts = MacKeyboardShortcuts(preferences: .inMemory())
                    try shortcuts.set(binding, for: .newTerminal)
                    let configured = try #require(shortcuts.binding(for: .newTerminal))
                    let target = ShortcutTarget()
                    let menu = NSMenu()
                    menu.autoenablesItems = false
                    let menuKey = configured.flags.contains(.shift) ? configured.key.uppercased() : configured.key
                    let item = NSMenuItem(title: "New Terminal", action: #selector(ShortcutTarget.invoke(_:)), keyEquivalent: menuKey)
                    item.keyEquivalentModifierMask = configured.flags
                    item.target = target
                    menu.addItem(item)
                    let characters = extra == .shift ? key.uppercased() : key
                    let event = try #require(NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: binding.flags, timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, characters: characters,
                        charactersIgnoringModifiers: characters, isARepeat: false, keyCode: key == "c" ? 8 : 9
                    ))
                    // AppKit offers key equivalents to the focused window before its menu.
                    let handled = window.performKeyEquivalent(with: event) || menu.performKeyEquivalent(with: event)
                    #expect(handled, "Menu must handle \(binding.label)")
                    #expect(target.calls == 1, "Expected one action for \(binding.label)")
                    #expect(input.isEmpty && raw.isEmpty && images.isEmpty)
                    #expect(view.getSelectedTextTrimmed() == "pha br")
                    if payload != "image" {
                        #expect(clipboard.getString() == "clipboard marker")
                    }
                }
            }
        }

        @Test("Plain Command-V retains text paste, local image paste and Viewer image forwarding", arguments: [false, true], [false, true])
        func ordinaryPaste(imagePayload: Bool, remote: Bool) throws {
            let image = ClipboardImage(data: Data([1, 2, 3]), format: .png)
            var clipboard = ClipboardClient.previewValue
            clipboard.getString = { imagePayload ? nil : "pasted text" }
            clipboard.getImage = { imagePayload ? image : nil }
            try withDependencies { $0[ClipboardClient.self] = clipboard } operation: {
                let (window, panes) = makeTerminalWindow(key: true)
                defer { withExtendedLifetime(window) { } }
                let view = panes[1]
                view.focusTerminal()
                var input: [TmuxKey] = []
                var images: [ClipboardImage] = []
                view.onInput = { input += $0 }
                if remote {
                    view.onImagePaste = { images.append($0)
                        return true
                    }
                }
                for flags in [NSEvent.ModifierFlags.command, [.command, .capsLock]] {
                    input.removeAll()
                    images.removeAll()
                    let event = try #require(NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, characters: "v",
                        charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9
                    ))
                    #expect(window.performKeyEquivalent(with: event))
                    if imagePayload && remote {
                        #expect(images == [image] && input.isEmpty)
                    } else {
                        #expect(images.isEmpty)
                        #expect(input == (imagePayload ? [.ctrl("v")] : [.text("pasted text")]))
                    }
                }
            }
        }

        @Test("Antigravity native drags also provide a local copy selection", arguments: [0, 1], [false, true])
        func antigravityPromptCopy(paneIndex: Int, automatic: Bool) throws {
            let clipboard = ClipboardClient.previewValue
            try withDependencies {
                $0[ClipboardClient.self] = clipboard
            } operation: {
                let (window, panes) = makeTerminalWindow(key: true)
                defer { withExtendedLifetime(window) { } }
                let view = panes[paneIndex]
                view.scrollingPluginID = "antigravity"
                view.autoCopyOnSelect = automatic
                enableMouseMode(1_003, in: view)
                var raw: [Data] = []
                var keys: [TmuxKey] = []
                view.onRawInput = { raw.append($0) }
                view.onInput = { keys += $0 }
                clipboard.setString("previous clipboard")

                try gesture(
                    in: view,
                    steps: [(.leftMouseDown, 1), (.leftMouseDragged, 2), (.leftMouseDragged, 8), (.leftMouseUp, 8)],
                    modifiers: [], afterStep: { step in
                        if step == 2 {
                            view.feed(byteArray: Array("\u{1b}[1;1Halpha \u{1b}[97;44mbravo\u{1b}[0m charlie".utf8)[...])
                        }
                    }
                )

                #expect(view.getSelectedTextTrimmed() == "lpha br")
                #expect(clipboard.getString() == (automatic ? "lpha br" : "previous clipboard"))
                #expect(try window.performKeyEquivalent(with: copyEvent(in: window)))
                #expect(clipboard.getString() == "lpha br")
                #expect(mouseButtons(raw) == [0, 32, 32, 0])
                #expect(keys.isEmpty)
            }
        }

        @Test("Antigravity native multi-clicks copy words and rows", arguments: [2, 3])
        func antigravityMultiClickCopy(clickCount: Int) throws {
            let clipboard = ClipboardClient.previewValue
            try withDependencies {
                $0[ClipboardClient.self] = clipboard
            } operation: {
                let (window, panes) = makeTerminalWindow()
                defer { withExtendedLifetime(window) { } }
                let view = panes[0]
                view.scrollingPluginID = "antigravity"
                view.autoCopyOnSelect = true
                enableMouseMode(1_003, in: view)
                var raw: [Data] = []
                view.onRawInput = { raw.append($0) }

                try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: [], clickCount: clickCount)

                #expect(clipboard.getString() == (clickCount == 2 ? "alpha" : "alpha bravo charlie"))
                #expect(mouseButtons(raw) == [0, 0])
            }
        }

        @Test("Antigravity selection copies wide characters in either direction", arguments: [false, true])
        func antigravityWideSelection(backward: Bool) throws {
            let clipboard = ClipboardClient.previewValue
            try withDependencies {
                $0[ClipboardClient.self] = clipboard
            } operation: {
                let (window, panes) = makeTerminalWindow()
                defer { withExtendedLifetime(window) { } }
                let view = panes[0]
                view.scrollingPluginID = "antigravity"
                view.autoCopyOnSelect = true
                enableMouseMode(1_003, in: view)
                view.feed(byteArray: Array("\u{1b}[1;1H\u{1b}[2K甲乙丙 abc".utf8)[...])
                let start: CGFloat = backward ? 6 : 0
                let end: CGFloat = backward ? 0 : 6
                try gesture(in: view, steps: [(.leftMouseDown, start), (.leftMouseDragged, 2), (.leftMouseDragged, end), (.leftMouseUp, end)], modifiers: [])

                #expect(clipboard.getString() == "甲乙丙")
            }
        }

        @Test("Antigravity simple clicks keep native input and do not copy")
        func antigravityClickDoesNotCopy() throws {
            let clipboard = ClipboardClient.previewValue
            try withDependencies {
                $0[ClipboardClient.self] = clipboard
            } operation: {
                let (window, panes) = makeTerminalWindow()
                defer { withExtendedLifetime(window) { } }
                let view = panes[0]
                view.scrollingPluginID = "antigravity"
                view.autoCopyOnSelect = true
                enableMouseMode(1_003, in: view)
                var raw: [Data] = []
                view.onRawInput = { raw.append($0) }
                clipboard.setString("previous clipboard")

                try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: [])

                #expect(view.getSelectedTextTrimmed() == nil)
                #expect(clipboard.getString() == "previous clipboard")
                #expect(mouseButtons(raw) == [0, 0])
            }
        }

        @Test("Window copy dispatch targets only the focused Codex pane", arguments: [0, 1], [false, true])
        func codexCopy(paneIndex: Int, localSelection: Bool) throws {
            let clipboard = ClipboardClient.previewValue
            try withDependencies {
                $0[ClipboardClient.self] = clipboard
            } operation: {
                let (window, panes) = makeTerminalWindow(key: true)
                defer { withExtendedLifetime(window) { } }
                var rawInput = [[Data](), [Data]()]
                var keys: [TmuxKey] = []
                for (index, pane) in panes.enumerated() {
                    pane.scrollingPluginID = "codex"
                    pane.onRawInput = { rawInput[index].append($0) }
                    pane.onInput = { keys.append(contentsOf: $0) }
                }
                let view = panes[paneIndex]
                if localSelection {
                    try drag(in: view)
                } else {
                    // A TUI draws its own selection without a SwiftTerm selection.
                    view.feed(byteArray: Array("\u{1b}[H\u{1b}[7malpha\u{1b}[0m bravo".utf8)[...])
                    view.focusTerminal()
                    #expect(view.getSelectedTextTrimmed() == nil)
                }
                clipboard.setString("previous clipboard")

                #expect(try window.performKeyEquivalent(with: copyEvent(in: window)))

                #expect(rawInput[1 - paneIndex].isEmpty)
                #expect(keys.isEmpty)
                if localSelection {
                    #expect(rawInput[paneIndex].isEmpty)
                    #expect(clipboard.getString() == "pha br")
                    #expect(view.getSelectedTextTrimmed() == "pha br")
                } else {
                    #expect(rawInput[paneIndex] == [Data("\u{1b}[99;9u".utf8)])
                    #expect(clipboard.getString() == "previous clipboard")
                }
            }
        }

        @Test("Application copy leaves other agents, editors and modified shortcuts alone", arguments: ["shell", "otherAgent", "editor", "textField", "control", "option", "shift", "disconnected"])
        func codexCopyExclusions(action: String) throws {
            let (window, panes) = makeTerminalWindow(key: true)
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            view.scrollingPluginID = "codex"
            view.focusTerminal()
            var rawInput: [Data] = []
            var keys: [TmuxKey] = []
            var modifiers: NSEvent.ModifierFlags = .command
            view.onRawInput = { rawInput.append($0) }
            view.onInput = { keys.append(contentsOf: $0) }
            switch action {
            case "shell": view.scrollingPluginID = nil
            case "otherAgent": view.scrollingPluginID = "claude-code"
            case "editor": view.isEditorActive = true
            case "textField":
                let editor = NSTextView(frame: .zero)
                window.contentView?.addSubview(editor)
                window.makeFirstResponder(editor)
            case "control": modifiers.insert(.control)
            case "option": modifiers.insert(.option)
            case "shift": modifiers.insert(.shift)
            default: view.onRawInput = nil
            }

            #expect(try !view.performKeyEquivalent(with: copyEvent(in: window, modifiers: modifiers)))
            #expect(rawInput.isEmpty)
            #expect(keys.isEmpty)
        }

        private func copyEvent(in window: NSWindow, modifiers: NSEvent.ModifierFlags = .command) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "c",
                charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8
            ))
        }

        @Test("An app can explicitly capture Shift mouse input")
        func applicationShiftCapture() throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            enableMouseMode(1_002, in: view)
            view.feed(byteArray: Array("\u{1b}[>1s".utf8)[...])
            var rawInput: [Data] = []
            view.onRawInput = { rawInput.append($0) }

            try drag(in: view, modifiers: .shift)

            #expect(view.getSelectedTextTrimmed() == nil)
            #expect(mouseButtons(rawInput) == [4, 36, 36, 4])
        }

        @Test("Disabling reporting keeps the whole drag local", arguments: [false, true])
        func disabledReporting(holdShift: Bool) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            enableMouseMode(1_002, in: view)
            view.terminalView.allowMouseReporting = false
            var rawInput: [Data] = []
            view.onRawInput = { rawInput.append($0) }

            try drag(in: view, modifiers: holdShift ? .shift : [])

            #expect(view.getSelectedTextTrimmed() == "pha br")
            #expect(rawInput.isEmpty)
        }

        @Test("Local selection still auto-copies on mouse-up", arguments: [false, true])
        func localSelectionAutoCopy(reportingEnabled: Bool) throws {
            let clipboard = ClipboardClient.previewValue
            try withDependencies {
                $0[ClipboardClient.self] = clipboard
            } operation: {
                let (window, panes) = makeTerminalWindow()
                defer { withExtendedLifetime(window) { } }
                let view = panes[1]
                enableMouseMode(1_002, in: view)
                view.terminalView.allowMouseReporting = reportingEnabled
                view.autoCopyOnSelect = true

                try drag(in: view, modifiers: reportingEnabled ? .shift : [])

                #expect(clipboard.getString() == "pha br")
            }
        }

        @Test("Shift multi-click retains word and row selection", arguments: [2, 3])
        func shiftMultiClick(clickCount: Int) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            enableMouseMode(1_002, in: view)
            var rawInput: [Data] = []
            view.onRawInput = { rawInput.append($0) }

            try gesture(
                in: view,
                steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)],
                modifiers: .shift,
                clickCount: clickCount
            )

            #expect(view.getSelectedTextTrimmed() == (clickCount == 2 ? "alpha" : "alpha bravo charlie"))
            #expect(rawInput.isEmpty)
        }

        @Test("A Shift drag over a URL remains a selection")
        func shiftDragOverURL() throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            view.feed(byteArray: Array("\u{1b}[Hhttps://example.com".utf8)[...])
            enableMouseMode(1_002, in: view)
            var rawInput: [Data] = []
            view.onRawInput = { rawInput.append($0) }

            try drag(in: view, modifiers: .shift)

            #expect(view.getSelectedTextTrimmed() == "tps://")
            #expect(rawInput.isEmpty)
        }

        @Test(
            "File-reference clicks stay in the Files route with their captured modifiers",
            arguments: [NSEvent.ModifierFlags(), .command, .option, [.command, .option]], [false, true]
        )
        func fileLinkClickDestination(modifiers: NSEvent.ModifierFlags, mouseReporting: Bool) async throws {
            let path = "docs/readme.md"
            for text in ["<repo:\(path)>", "(repo:\(path))", "\u{1b}]8;;repo:\(path)\u{7}Read guide\u{1b}]8;;\u{7}"] {
                let (window, panes) = makeTerminalWindow()
                defer { withExtendedLifetime(window) { } }
                let view = panes[1]
                view.feed(byteArray: Array("\u{1b}[H\u{1b}[2K\(text)\r\n".utf8)[...])
                if mouseReporting {
                    enableMouseMode(1_002, in: view)
                }
                var paths: [String] = [], urls: [URL] = []
                var capturedModifiers: [NSEvent.ModifierFlags] = []
                var rawInput: [Data] = []
                view.onOpenPath = { path, flags in
                    paths.append(path)
                    capturedModifiers.append(flags)
                }
                view.onOpenURL = { url, _ in urls.append(url)
                    return true
                }
                view.onRawInput = { rawInput.append($0) }

                try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: modifiers)
                #expect(paths.isEmpty)
                try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))

                #expect(paths == [path])
                #expect(capturedModifiers == [modifiers])
                #expect(urls.isEmpty)
                #expect(rawInput.isEmpty)
            }
        }

        @Test(
            "File-reference drag and multi-click selection never open a path or system URL",
            arguments: [NSEvent.ModifierFlags(), .command, .option, .shift, .control], ["drag", "doubleClick", "tripleClick"]
        )
        func fileLinkSelection(modifiers: NSEvent.ModifierFlags, action: String) async throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            view.feed(byteArray: Array("\u{1b}[H\u{1b}[2K<repo:docs/readme.md>\r\n".utf8)[...])
            var opened = 0
            view.onOpenPath = { _, _ in opened += 1 }
            view.onOpenURL = { _, _ in opened += 1
                return true
            }
            if action == "drag" {
                try drag(in: view, modifiers: modifiers)
            } else {
                try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: modifiers)
                try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: modifiers, clickCount: 2)
                if action == "tripleClick" {
                    try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: modifiers, clickCount: 3)
                }
            }
            try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
            #expect(opened == 0)
            #expect(view.getSelectedTextTrimmed() != nil)
        }

        @Test(
            "Mouse-mode links remain locally selectable and copyable without sending orphaned mouse events",
            arguments: ["<repo:docs/readme.md>", "(repo:docs/readme.md)", "\u{1b}]8;;repo:docs/readme.md\u{7}Read guide\u{1b}]8;;\u{7}", "https://example.com"],
            ["drag", "doubleClick", "tripleClick"]
        )
        func mouseModeLinkSelection(text: String, action: String) async throws {
            let clipboard = ClipboardClient.previewValue
            try await withDependencies {
                $0[ClipboardClient.self] = clipboard
            } operation: {
                let (window, panes) = makeTerminalWindow()
                defer { withExtendedLifetime(window) { } }
                let view = panes[1]
                view.feed(byteArray: Array("\u{1b}[H\u{1b}[2K\(text)\r\n".utf8)[...])
                enableMouseMode(1_002, in: view)
                view.autoCopyOnSelect = true
                var opened = 0
                var raw: [Data] = []
                view.onOpenPath = { _, _ in opened += 1 }
                view.onOpenURL = { _, _ in opened += 1
                    return true
                }
                view.onRawInput = { raw.append($0) }

                if action == "drag" {
                    // Continue outside the link: ownership must follow the press.
                    try gesture(in: view, steps: [(.leftMouseDown, 1), (.leftMouseDragged, 2), (.leftMouseDragged, 35), (.leftMouseUp, 35)], modifiers: [])
                } else {
                    for count in 1...(action == "doubleClick" ? 2 : 3) {
                        try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: [], clickCount: count)
                    }
                }
                try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
                #expect(opened == 0)
                let selection = view.getSelectedTextTrimmed()
                let selected = try #require(selection)
                #expect(!selected.isEmpty)
                #expect(clipboard.getString() == selected)
                #expect(raw.isEmpty)
                #expect(view.terminalView.allowMouseReporting)

                // The next ordinary drag still belongs to the terminal app.
                try gesture(in: view, steps: [(.leftMouseDown, 40), (.leftMouseDragged, 42), (.leftMouseUp, 42)], modifiers: [])
                #expect(mouseButtons(raw) == [0, 32, 0])
            }
        }

        @Test("Non-mouse repository link activation uses the default preview intent")
        func repositoryLinkDelegate() {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[0]
            var paths: [String] = []
            var modifiers: [NSEvent.ModifierFlags] = []
            view.onOpenPath = { path, flags in
                paths.append(path)
                modifiers.append(flags)
            }
            view.requestOpenLink(source: view.terminalView, link: "repo:docs/readme.md", params: [:])
            #expect(paths == ["docs/readme.md"])
            #expect(modifiers == [[]])
        }

        @Test(
            "Web-link clicks retain their one-click destination through deferred activation",
            arguments: [NSEvent.ModifierFlags(), .command, .option, [.command, .option]], [false, true]
        )
        func webLinkClickDestination(modifiers: NSEvent.ModifierFlags, mouseReporting: Bool) async throws {
            for osc8 in [false, true] {
                let systemURLs = LockIsolated<[URL]>([])
                try await withDependencies {
                    $0[URLOpener.self] = URLOpener(openInDefaultBrowser: { url in systemURLs.withValue { $0.append(url) } })
                } operation: {
                    let (window, panes) = makeTerminalWindow()
                    defer { withExtendedLifetime(window) { } }
                    let view = panes[1]
                    let url = try #require(URL(string: "https://example.com/path"))
                    let text = osc8 ? "\u{1b}]8;;\(url.absoluteString)\u{7}website\u{1b}]8;;\u{7}" : url.absoluteString
                    view.feed(byteArray: Array("\u{1b}[H\u{1b}[2K\(text)".utf8)[...])
                    if mouseReporting {
                        enableMouseMode(1_002, in: view)
                    }
                    var urls: [URL] = []
                    var overrides: [BrowserLinkBehavior?] = []
                    var rawInput: [Data] = []
                    view.onRawInput = { rawInput.append($0) }
                    view.onOpenURL = { url, behavior in
                        urls.append(url)
                        overrides.append(behavior)
                        return behavior != .alwaysInDefaultBrowser
                    }

                    try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: modifiers)
                    #expect(urls.isEmpty)
                    try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))

                    let expected: BrowserLinkBehavior? = modifiers.contains(.command) ? .alwaysInApp
                        : modifiers.contains(.option) ? .alwaysInDefaultBrowser : nil
                    #expect(urls == [url])
                    #expect(overrides == [expected])
                    #expect(systemURLs.value == (expected == .alwaysInDefaultBrowser ? [url] : []))
                    #expect(rawInput.isEmpty)
                }
            }
        }

        @Test("An explicit Host click never falls back to this device's browser")
        func unhandledHostLinkDoesNotOpenLocally() async throws {
            let systemURLs = LockIsolated<[URL]>([])
            try await withDependencies {
                $0[URLOpener.self] = URLOpener(openInDefaultBrowser: { url in systemURLs.withValue { $0.append(url) } })
            } operation: {
                let (window, panes) = makeTerminalWindow()
                defer { withExtendedLifetime(window) { } }
                let view = panes[0]
                view.feed(byteArray: Array("\u{1b}[H\u{1b}[2Khttps://example.com".utf8)[...])
                var calls = 0
                view.onOpenURL = { _, behavior in
                    calls += 1
                    #expect(behavior == .alwaysInApp)
                    return false
                }

                try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: .command)
                try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))

                #expect(calls == 1)
                #expect(systemURLs.value.isEmpty)
            }
        }

        @Test(
            "Modified drag and multi-click selection never open web links",
            arguments: [NSEvent.ModifierFlags.command, .option], ["drag", "doubleClick", "tripleClick"]
        )
        func modifiedLinkSelection(modifiers: NSEvent.ModifierFlags, action: String) async throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            view.feed(byteArray: Array("\u{1b}[H\u{1b}[2Khttps://example.com".utf8)[...])
            var opened = 0
            view.onOpenURL = { _, _ in
                opened += 1
                return true
            }

            if action == "drag" {
                try drag(in: view, modifiers: modifiers)
            } else {
                try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: modifiers)
                try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: modifiers, clickCount: 2)
                if action == "tripleClick" {
                    try gesture(in: view, steps: [(.leftMouseDown, 2), (.leftMouseUp, 2)], modifiers: modifiers, clickCount: 3)
                }
            }
            try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))

            #expect(opened == 0)
            #expect(view.getSelectedTextTrimmed() != nil)
        }

        @Test("Wheel reporting follows the same Shift and reporting policy", arguments: [false, true], [false, true])
        func wheelRouting(holdShift: Bool, captureShift: Bool) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            enableMouseMode(1_002, in: view)
            if captureShift {
                view.feed(byteArray: Array("\u{1b}[>1s".utf8)[...])
            }
            var rawInput: [Data] = []
            view.onRawInput = { rawInput.append($0) }
            let recipient = try mouseRecipient(in: view)
            let event = TerminalTestScrollEvent(
                window: window,
                location: view.terminalView.convert(NSPoint(x: 20, y: 500), to: nil),
                modifiers: holdShift ? .shift : []
            )

            recipient.scrollWheel(with: event)
            let expectedButtons = holdShift && !captureShift ? [] : [holdShift ? 68 : 64]
            #expect(mouseButtons(rawInput) == expectedButtons)

            rawInput.removeAll()
            view.terminalView.allowMouseReporting = false
            recipient.scrollWheel(with: event)
            #expect(rawInput.isEmpty)
        }

        @Test("Codex fullscreen trackpad distance is compensated, physical wheel is unchanged", arguments: [false, true])
        func codexWheelDistance(precise: Bool) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            view.scrollingPluginID = "codex"
            view.feed(byteArray: Array("\u{1b}[?1049h".utf8)[...])
            enableMouseMode(1_002, in: view)
            var raw = Data()
            var keys: [TmuxKey] = []
            view.onRawInput = { raw.append($0) }
            view.onInput = { keys += $0 }
            let recipient = try mouseRecipient(in: view)
            recipient.scrollWheel(with: TerminalTestScrollEvent(
                window: window, location: view.terminalView.convert(NSPoint(x: 20, y: 500), to: nil), modifiers: [],
                delta: precise ? view.cellSize.height * 12 : 4, precise: precise
            ))
            #expect(view.isMouseModeActive)
            #expect(String(decoding: raw, as: UTF8.self).components(separatedBy: "\u{1b}[<64;").count - 1 == 4)
            #expect(keys.isEmpty)
        }

        @Test("Fullscreen Codex wheel scrolling never becomes input-history arrows without mouse flags", arguments: [false, true], [false, true])
        func codexWheelWithoutMouseFlags(precise: Bool, down: Bool) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            view.scrollingPluginID = "codex"
            view.feed(byteArray: Array("\u{1b}[?1049h".utf8)[...])
            var raw = Data(), keys: [TmuxKey] = []
            view.onRawInput = { raw.append($0) }
            view.onInput = { keys += $0 }
            #expect(!view.isMouseModeActive)
            try mouseRecipient(in: view).scrollWheel(with: TerminalTestScrollEvent(
                window: window, location: view.terminalView.convert(NSPoint(x: 20, y: 500), to: nil), modifiers: [],
                delta: (precise ? view.cellSize.height * 12 : 4) * (down ? -1 : 1), precise: precise
            ))
            #expect(keys.isEmpty, "Reading the transcript must not type Up/Down into the composer")
            #expect(String(decoding: raw, as: UTF8.self).components(separatedBy: "\u{1b}[<\(down ? 65 : 64);").count - 1 == 4)
        }

        @Test("Fullscreen Codex without mouse flags preserves Option horizontal panning", arguments: [false, true], [0.0, -1.0, 1.0])
        func codexHorizontalWheel(precise: Bool, verticalDrift: Double) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            view.scrollingPluginID = "codex"
            view.feed(byteArray: Array("\u{1b}[?1049h".utf8)[...])
            view.setTerminalSize(NSSize(width: view.bounds.width + 400, height: view.bounds.height))
            #expect(!view.isMouseModeActive)
            #expect(view.terminalView.frame.width > view.bounds.width)
            let recipient = try mouseRecipient(in: view)
            var raw = Data(), keys: [TmuxKey] = []
            view.onRawInput = { raw.append($0) }
            view.onInput = { keys += $0 }
            for deltaX: CGFloat in [-80, 80] {
                recipient.scrollWheel(with: TerminalTestScrollEvent(
                    window: window, location: view.convert(NSPoint(x: 20, y: 500), to: nil), modifiers: .option,
                    delta: CGFloat(verticalDrift), deltaX: deltaX, precise: precise
                ))
                #expect(view.terminalView.frame.minX == (deltaX < 0 ? -80 : 0))
                #expect(raw.isEmpty && keys.isEmpty)
            }
        }

        @Test("Local-only fullscreen Codex scrolling does not emit keys", arguments: ["disabled", "shift"], [false, true])
        func codexLocalWheelCannotEditHistory(mode: String, down: Bool) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            view.scrollingPluginID = "codex"
            view.feed(byteArray: Array("\u{1b}[?1049h".utf8)[...])
            enableMouseMode(1_003, in: view)
            view.terminalView.allowMouseReporting = mode != "disabled"
            var raw = Data(), keys: [TmuxKey] = []
            view.onRawInput = { raw.append($0) }
            view.onInput = { keys += $0 }
            try mouseRecipient(in: view).scrollWheel(with: TerminalTestScrollEvent(
                window: window, location: view.terminalView.convert(NSPoint(x: 20, y: 500), to: nil), modifiers: mode == "shift" ? .shift : [], delta: down ? -4 : 4
            ))
            #expect(keys.isEmpty && raw.isEmpty)
        }

        @Test("Shell and inline Codex wheel gestures still scroll local history", arguments: [false, true])
        func normalBufferWheel(codex: Bool) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            view.scrollingPluginID = codex ? "codex" : nil
            view.feed(byteArray: Array(String(repeating: "scrollback line\r\n", count: 100).utf8)[...])
            view.terminalView.scroll(toPosition: 1)
            let terminal = view.getTerminal()
            let before = terminal.getTopVisibleRow()
            #expect(before > 4)
            var raw = Data(), keys: [TmuxKey] = []
            view.onRawInput = { raw.append($0) }
            view.onInput = { keys += $0 }
            try mouseRecipient(in: view).scrollWheel(with: TerminalTestScrollEvent(
                window: window, location: view.terminalView.convert(NSPoint(x: 20, y: 500), to: nil), modifiers: [], delta: 4
            ))
            #expect(terminal.getTopVisibleRow() == before - 4)
            #expect(keys.isEmpty && raw.isEmpty)
        }

        @Test("Inline Codex and other fullscreen TUIs keep their sensitivity", arguments: ["codex", "claude-code"])
        func uncompensatedModes(agent: String) throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            view.scrollingPluginID = agent
            if agent != "codex" {
                view.feed(byteArray: Array("\u{1b}[?1049h".utf8)[...])
            }
            enableMouseMode(1_002, in: view)
            var raw = Data()
            view.onRawInput = { raw.append($0) }
            try mouseRecipient(in: view).scrollWheel(with: TerminalTestScrollEvent(
                window: window, location: view.terminalView.convert(NSPoint(x: 20, y: 500), to: nil), modifiers: [], delta: view.cellSize.height * 3, precise: true
            ))
            #expect(String(decoding: raw, as: UTF8.self).components(separatedBy: "\u{1b}[<64;").count - 1 == 3)
        }

        @Test("Trackpad start forgets the last gesture but native momentum retains its remainder")
        func trackpadPhases() throws {
            let (window, panes) = makeTerminalWindow()
            defer { withExtendedLifetime(window) { } }
            let view = panes[1]
            view.scrollingPluginID = "codex"
            view.feed(byteArray: Array("\u{1b}[?1049h".utf8)[...])
            enableMouseMode(1_002, in: view)
            var raw: [Data] = []
            view.onRawInput = { raw.append($0) }
            let recipient = try mouseRecipient(in: view)
            func wheel(rows: CGFloat, phase: NSEvent.Phase = [], momentum: NSEvent.Phase = []) {
                recipient.scrollWheel(with: TerminalTestScrollEvent(
                    window: window, location: view.terminalView.convert(NSPoint(x: 20, y: 500), to: nil), modifiers: [], delta: view.cellSize.height * rows,
                    precise: true, phase: phase, momentum: momentum
                ))
            }
            wheel(rows: 2, phase: .began)
            wheel(rows: 1, phase: .began)
            #expect(raw.isEmpty)
            wheel(rows: 0, phase: .ended)
            wheel(rows: 2, momentum: .began)
            #expect(raw.count == 1)
            wheel(rows: 2, momentum: .changed)
            wheel(rows: 0, momentum: .ended)
            wheel(rows: 1, phase: .began)
            #expect(raw.count == 1)
        }

        private func makeTerminalWindow(key: Bool = false) -> (NSWindow, [InteractiveTerminalView]) {
            _ = NSApplication.shared
            let window = TerminalMouseTestWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1_600, height: 600),
                styleMask: .borderless, backing: .buffered, defer: false
            )
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 1_600, height: 600))
            window.contentView = root
            let panes = [0, 1].map { index in
                let view = InteractiveTerminalView(
                    frame: NSRect(x: CGFloat(index) * 800, y: 0, width: 800, height: 600)
                )
                view.autoFocusEnabled = false
                view.showsFocusIndicator = true
                root.addSubview(view)
                view.feed(byteArray: Array("alpha bravo charlie\r\nsecond row\r\n".utf8)[...])
                return view
            }
            window.keyForTesting = key
            return (window, panes)
        }

        private func enableMouseMode(_ mode: Int, in view: InteractiveTerminalView) {
            view.feed(byteArray: Array("\u{1b}[?\(mode)h\u{1b}[?1006h".utf8)[...])
        }

        private func mouseRecipient(in view: InteractiveTerminalView) throws -> NSView {
            let root = try #require(view.window?.contentView)
            let point = view.terminalView.convert(
                NSPoint(x: view.cellSize.width, y: view.terminalView.frame.height - view.cellSize.height / 2),
                to: root
            )
            return try #require(root.hitTest(point))
        }

        private func drag(in view: InteractiveTerminalView, modifiers: NSEvent.ModifierFlags = []) throws {
            try gesture(
                in: view,
                steps: [(.leftMouseDown, 1), (.leftMouseDragged, 2), (.leftMouseDragged, 8), (.leftMouseUp, 8)],
                modifiers: modifiers
            )
        }

        private func gesture(
            in view: InteractiveTerminalView,
            steps: [(NSEvent.EventType, CGFloat)],
            modifiers: NSEvent.ModifierFlags,
            clickCount: Int = 1,
            afterStep: (Int) -> Void = { _ in }
        ) throws {
            let window = try #require(view.window)
            let recipient = try mouseRecipient(in: view)
            for (index, step) in steps.enumerated() {
                let point = view.terminalView.convert(
                    NSPoint(
                        x: step.1 * view.cellSize.width,
                        y: view.terminalView.frame.height - view.cellSize.height / 2
                    ),
                    to: nil
                )
                let event = try #require(NSEvent.mouseEvent(
                    with: step.0, location: point, modifierFlags: modifiers,
                    timestamp: Double(index), windowNumber: window.windowNumber,
                    context: nil, eventNumber: index, clickCount: clickCount, pressure: 1
                ))
                switch step.0 {
                case .leftMouseDown: recipient.mouseDown(with: event)
                case .leftMouseDragged: recipient.mouseDragged(with: event)
                default: recipient.mouseUp(with: event)
                }
                afterStep(index)
            }
        }

        private func mouseButtons(_ packets: [Data]) -> [Int] {
            packets.compactMap { packet in
                let text = String(decoding: packet, as: UTF8.self)
                guard
                    text.hasPrefix("\u{1b}[<"),
                    let button = text.dropFirst(3).split(separator: ";").first
                else { return nil }
                return Int(button)
            }
        }
    }

    /// CGEvent-based wheel events have no window, so AppKit cannot route them
    /// through the hit-tested decoration to the terminal's event overlay.
    final private class TerminalTestScrollEvent: NSEvent {
        private let targetWindow: NSWindow
        private let targetWindowNumber: Int
        private let point: NSPoint
        private let flags: NSEvent.ModifierFlags
        private let delta: CGFloat
        private let horizontalDelta: CGFloat
        private let precise: Bool
        private let eventPhase: NSEvent.Phase
        private let momentum: NSEvent.Phase

        @MainActor
        init(
            window: NSWindow, location: NSPoint, modifiers: NSEvent.ModifierFlags,
            delta: CGFloat = 1, deltaX: CGFloat = 0, precise: Bool = false,
            phase: NSEvent.Phase = [], momentum: NSEvent.Phase = []
        ) {
            self.targetWindow = window
            self.targetWindowNumber = window.windowNumber
            self.point = location
            self.flags = modifiers
            self.delta = delta
            self.horizontalDelta = deltaX
            self.precise = precise
            self.eventPhase = phase
            self.momentum = momentum
            super.init()
        }

        required init?(coder: NSCoder) {
            nil
        }

        override var type: NSEvent.EventType {
            .scrollWheel
        }

        override var window: NSWindow? {
            targetWindow
        }

        override var windowNumber: Int {
            targetWindowNumber
        }

        override var locationInWindow: NSPoint {
            point
        }

        override var modifierFlags: NSEvent.ModifierFlags {
            flags
        }

        override var scrollingDeltaY: CGFloat {
            delta
        }

        override var scrollingDeltaX: CGFloat {
            horizontalDelta
        }

        override var hasPreciseScrollingDeltas: Bool {
            precise
        }

        override var phase: NSEvent.Phase {
            eventPhase
        }

        override var momentumPhase: NSEvent.Phase {
            momentum
        }
    }
#endif
