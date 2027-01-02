#if os(iOS)
    import CtrlxCommon
    import CtrlxCore
    import CtrlxEncryption
    import CtrlxNetworking
    import Dependencies
    import Observation
    import SwiftTerm
    import SwiftUI
    import Testing
    import UIKit
    @testable import CtrlxFeature

    @MainActor
    @Suite("Terminal shortcut accessory", .serialized)
    struct TerminalShortcutAccessoryTests {
        // MARK: - TC8: 10-key layout, height contract, compact vs regular, single-shot Alt (EX-5)

        @Test("Shortcut buttons share the 40pt/32pt height contract and 10-key ordered layout")
        func sharedHeightAndLayout() async throws {
            let fixture = TerminalSelectionRoutingTests()
            let (window, terminal) = await fixture.makeView()
            defer { fixture.close(window, terminal) }
            let accessory = try #require(terminal.inputAccessoryView as? CtrlxTerminalAccessory)

            #expect(accessory.buttonHeight == TerminalInputControlMetrics.buttonHeight)
            #expect(accessory.bounds.height == TerminalInputControlMetrics.buttonHeight + 8)
            #expect(accessory.views.count == 10)

            let expectedIDs = [
                "terminal-accessory-ctrl",
                "terminal-accessory-alt",
                "terminal-accessory-tab",
                "terminal-accessory-tilde",
                "terminal-accessory-pipe",
                "terminal-accessory-slash",
                "terminal-accessory-dash",
                "terminal-accessory-down",
                "terminal-accessory-up",
                "terminal-accessory-keyboard",
            ]
            #expect(accessory.views.map(\.accessibilityIdentifier) == expectedIDs)

            for button in accessory.views {
                #expect(button.frame.height == TerminalInputControlMetrics.buttonHeight)
                #expect(button.accessibilityLabel?.isEmpty == false)
            }

            // Regular width (>= 380pt) uses text titles for ctrl and alt.
            accessory.bounds = CGRect(x: 0, y: 0, width: 420, height: TerminalInputControlMetrics.buttonHeight + 8)
            accessory.layoutIfNeeded()
            #expect(!accessory.usesCompactLayout)
            #expect(accessory.controlButton?.title(for: .normal) == "ctrl")
            #expect(accessory.altButton?.title(for: .normal) == "alt")
            #expect(accessory.controlButton?.image(for: .normal) == nil)
            #expect(accessory.altButton?.image(for: .normal) == nil)

            // Compact width (< 380pt) switches ctrl and alt to SF Symbols while retaining accessibility metadata.
            accessory.bounds = CGRect(x: 0, y: 0, width: 360, height: TerminalInputControlMetrics.buttonHeight + 8)
            accessory.layoutIfNeeded()
            #expect(accessory.usesCompactLayout)
            #expect(accessory.controlButton?.title(for: .normal) == "")
            #expect(accessory.altButton?.title(for: .normal) == "")
            #expect(accessory.controlButton?.image(for: .normal) != nil)
            #expect(accessory.altButton?.image(for: .normal) != nil)
            #expect(accessory.controlButton?.accessibilityLabel == "Control")
            #expect(accessory.altButton?.accessibilityLabel == "Alt")

            terminal.updateInput(isEnabled: true, keyboardRequested: false)
            #expect(terminal.inputView?.bounds.height == accessory.bounds.height)
            terminal.updateInput(isEnabled: false, keyboardRequested: false)
        }

        @Test("Retained accessory buttons and single-shot sticky Ctrl/Alt (no Alt-Lock EX-5)")
        func retainedActionsAndSingleShotAlt() throws {
            let terminal = makeTerminal()
            let accessory = try #require(terminal.inputAccessoryView as? CtrlxTerminalAccessory)
            var sent: [[TmuxKey]] = []
            terminal.onInput = { sent.append($0) }

            try press(id: "terminal-accessory-tab", in: accessory)
            try press(id: "terminal-accessory-tilde", in: accessory)
            try press(id: "terminal-accessory-pipe", in: accessory)
            try press(id: "terminal-accessory-slash", in: accessory)
            try press(id: "terminal-accessory-dash", in: accessory)
            try press(id: "terminal-accessory-down", in: accessory)
            try press(id: "terminal-accessory-up", in: accessory)
            #expect(sent == [[.tab], [.text("~")], [.text("|")], [.text("/")], [.text("-")], [.down], [.up]])
            #expect(accessory.repeatTask == nil)

            // Sticky ctrl single-shot
            try press(id: "terminal-accessory-ctrl", in: accessory)
            #expect(accessory.controlModifier)
            #expect(accessory.controlButton?.isSelected == true)
            terminal.insertText("c")
            #expect(sent.last == [.ctrl("c")])
            #expect(!accessory.controlModifier)
            #expect(accessory.controlButton?.isSelected == false)

            // Sticky alt single-shot + EX-5 double-tap cancels (never enters Alt-Lock)
            try press(id: "terminal-accessory-alt", in: accessory)
            #expect(accessory.altModifier)
            #expect(accessory.altButton?.isSelected == true)
            try press(id: "terminal-accessory-alt", in: accessory)
            #expect(!accessory.altModifier)
            #expect(accessory.altButton?.isSelected == false)

            // Sticky alt + accessory keys emit single atomic payloads and auto-clear
            sent.removeAll()
            try press(id: "terminal-accessory-alt", in: accessory)
            try press(id: "terminal-accessory-tab", in: accessory)
            #expect(sent.last == [.text("\u{1b}\t")])
            #expect(!accessory.altModifier)

            try press(id: "terminal-accessory-alt", in: accessory)
            try press(id: "terminal-accessory-slash", in: accessory)
            #expect(sent.last == [.text("\u{1b}/")])
            #expect(!accessory.altModifier)

            try press(id: "terminal-accessory-alt", in: accessory)
            try press(id: "terminal-accessory-dash", in: accessory)
            #expect(sent.last == [.text("\u{1b}-")])
            #expect(!accessory.altModifier)
        }

        // MARK: - TC9: P1-1 TerminalInputProxyView pre-edit interception, IME/paste, and EX-4

        @Test("P1-1: Alt chords are consumed before TerminalInputProxyView mutates its shadow document")
        func proxyInterceptionAvoidsShadowPollutionAndPreservesIMEAndPaste() async throws {
            let fixture = TerminalSelectionRoutingTests()
            let (window, terminal) = await fixture.makeView()
            defer { fixture.close(window, terminal) }
            let accessory = try #require(terminal.inputAccessoryView as? CtrlxTerminalAccessory)
            let proxy = try #require(findInputProxy(in: window))

            var sent: [[TmuxKey]] = []
            var pasted: [String] = []
            terminal.onInput = { sent.append($0) }
            terminal.onPasteText = { pasted.append($0) }

            // 1. Alt + "b" via proxy sends [.alt("b")], leaves no "b" in proxy document,
            // and subsequent deleteBackward sends exactly one [.backspace].
            try press(id: "terminal-accessory-alt", in: accessory)
            proxy.insertText("b")
            #expect(sent == [[.alt("b")]])
            #expect(!accessory.altModifier)
            #expect(proxy.text == "\u{200B}")

            proxy.deleteBackward()
            #expect(sent == [[.alt("b")], [.backspace]])

            // 2. Existing shadow text before Alt+b does not cause over-deletion on next backspace.
            sent.removeAll()
            proxy.insertText("echo")
            #expect(sent == [[.text("echo")]])
            try press(id: "terminal-accessory-alt", in: accessory)
            proxy.insertText("b")
            #expect(sent == [[.text("echo")], [.alt("b")]])
            #expect(proxy.text == "\u{200B}")
            proxy.deleteBackward()
            #expect(sent == [[.text("echo")], [.alt("b")], [.backspace]])

            // 3. Alt + Backspace (DEL and Control-H) & Alt + Enter via proxy.
            sent.removeAll()
            terminal.backspaceSendsControlH = false
            try press(id: "terminal-accessory-alt", in: accessory)
            proxy.deleteBackward()
            #expect(sent == [[.text("\u{1b}\u{7f}")]])
            #expect(!accessory.altModifier)

            terminal.backspaceSendsControlH = true
            try press(id: "terminal-accessory-alt", in: accessory)
            proxy.deleteBackward()
            #expect(sent == [[.text("\u{1b}\u{7f}")], [.text("\u{1b}\u{08}")]])
            terminal.backspaceSendsControlH = false

            try press(id: "terminal-accessory-alt", in: accessory)
            proxy.insertText("\n")
            #expect(sent.last == [.text("\u{1b}\r")])
            #expect(!accessory.altModifier)
            #expect(proxy.text == "\u{200B}")

            // 4. Ctrl+Alt A2 boundary through proxy: letter sends .ctrlAlt, non-letter drops without polluting shadow.
            sent.removeAll()
            try press(id: "terminal-accessory-ctrl", in: accessory)
            try press(id: "terminal-accessory-alt", in: accessory)
            proxy.insertText("X")
            #expect(sent == [[.ctrlAlt("x")]])
            #expect(!accessory.controlModifier && !accessory.altModifier)

            sent.removeAll()
            try press(id: "terminal-accessory-ctrl", in: accessory)
            try press(id: "terminal-accessory-alt", in: accessory)
            proxy.insertText("1")
            #expect(sent.isEmpty)
            #expect(!accessory.controlModifier && !accessory.altModifier)
            #expect(proxy.text == "\u{200B}")

            try press(id: "terminal-accessory-ctrl", in: accessory)
            try press(id: "terminal-accessory-alt", in: accessory)
            proxy.deleteBackward()
            #expect(sent.isEmpty)
            #expect(!accessory.controlModifier && !accessory.altModifier)

            // 5. Chinese IME marked-text composition clears Alt and commits without ESC.
            sent.removeAll()
            try press(id: "terminal-accessory-alt", in: accessory)
            proxy.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
            #expect(!accessory.altModifier)
            proxy.insertText("你")
            proxy.unmarkText()
            #expect(sent == [[.text("你")]])

            // 6. Direct multi-char / CJK insert while Alt is active clears Alt and sends unmodified.
            sent.removeAll()
            try press(id: "terminal-accessory-alt", in: accessory)
            proxy.insertText("你好")
            #expect(!accessory.altModifier)
            #expect(sent == [[.text("你好")]])

            sent.removeAll()
            try press(id: "terminal-accessory-alt", in: accessory)
            proxy.insertText("hello")
            #expect(!accessory.altModifier)
            #expect(sent == [[.text("hello")]])

            // 7. Paste clears Alt and sends unmodified clipboard text.
            try await withDependencies {
                $0[ClipboardClient.self].hasImage = { false }
                $0[ClipboardClient.self].getString = { "pasted text" }
            } operation: {
                sent.removeAll()
                pasted.removeAll()
                try press(id: "terminal-accessory-alt", in: accessory)
                terminal.paste(nil)
                #expect(!accessory.altModifier)
                #expect(pasted == ["pasted text"])
                #expect(sent.isEmpty)
            }

            // 8. P1-1 regression: `replace(_:withText:)` on existing shadow text while Alt or Ctrl
            // is active must forward plain backspace + replacement text, never ESC+DEL or Ctrl+D.
            sent.removeAll()
            proxy.insertText("abc")
            #expect(sent == [[.text("abc")]])
            let startPos = try #require(proxy.position(from: proxy.beginningOfDocument, offset: 3))
            let endPos = try #require(proxy.position(from: proxy.beginningOfDocument, offset: 4))
            let replaceRange = try #require(proxy.textRange(from: startPos, to: endPos))

            sent.removeAll()
            try press(id: "terminal-accessory-alt", in: accessory)
            #expect(accessory.altModifier)
            proxy.replace(replaceRange, withText: "d")
            #expect(sent == [[.backspace], [.text("d")]])
            #expect(!accessory.altModifier)
            #expect(!terminal.metaModifier)

            sent.removeAll()
            let ctrlStart = try #require(proxy.position(from: proxy.beginningOfDocument, offset: 3))
            let ctrlEnd = try #require(proxy.position(from: proxy.beginningOfDocument, offset: 4))
            let ctrlRange = try #require(proxy.textRange(from: ctrlStart, to: ctrlEnd))
            try press(id: "terminal-accessory-ctrl", in: accessory)
            #expect(accessory.controlModifier)
            proxy.replace(ctrlRange, withText: "e")
            #expect(sent == [[.backspace], [.text("e")]])
            #expect(!accessory.controlModifier)
            #expect(!terminal.controlModifier)

            // 9. P1-1 regression: Reverse IME timing (setMarkedText FIRST, then activate Alt/Ctrl,
            // then commit a single ASCII candidate) must emit plain text and clear the modifier.
            terminal.prepareForExternalInput()
            sent.removeAll()
            proxy.setMarkedText("a", selectedRange: NSRange(location: 1, length: 0))
            try press(id: "terminal-accessory-alt", in: accessory)
            #expect(accessory.altModifier)
            proxy.unmarkText()
            #expect(sent == [[.text("a")]])
            #expect(!accessory.altModifier)
            #expect(!terminal.metaModifier)

            terminal.prepareForExternalInput()
            sent.removeAll()
            proxy.setMarkedText("c", selectedRange: NSRange(location: 1, length: 0))
            try press(id: "terminal-accessory-ctrl", in: accessory)
            #expect(accessory.controlModifier)
            proxy.unmarkText()
            #expect(sent == [[.text("c")]])
            #expect(!accessory.controlModifier)
            #expect(!terminal.controlModifier)

            // 10. P2-3 regression: Ctrl-only soft keyboard input preserves SwiftTerm non-Kitty semantics
            // (Ctrl+Return and Ctrl+2 emit nothing and clear Ctrl without polluting shadow; Ctrl+C sends .ctrl("c");
            // Ctrl+I/J/M follow baseline TmuxKey.from(bytes:) as .tab / .enter / .enter;
            // plain software-keyboard backspace preserves Ctrl for the following key).
            terminal.prepareForExternalInput()
            sent.removeAll()
            try press(id: "terminal-accessory-ctrl", in: accessory)
            proxy.insertText("\n")
            #expect(sent.isEmpty)
            #expect(!accessory.controlModifier)
            #expect(proxy.text == "\u{200B}")

            try press(id: "terminal-accessory-ctrl", in: accessory)
            proxy.insertText("2")
            #expect(sent.isEmpty)
            #expect(!accessory.controlModifier)
            #expect(proxy.text == "\u{200B}")

            try press(id: "terminal-accessory-ctrl", in: accessory)
            proxy.insertText("c")
            #expect(sent == [[.ctrl("c")]])
            #expect(!accessory.controlModifier)
            #expect(proxy.text == "\u{200B}")

            sent.removeAll()
            try press(id: "terminal-accessory-ctrl", in: accessory)
            proxy.insertText("i")
            try press(id: "terminal-accessory-ctrl", in: accessory)
            proxy.insertText("j")
            try press(id: "terminal-accessory-ctrl", in: accessory)
            proxy.insertText("m")
            #expect(sent == [[.tab], [.enter], [.enter]])
            #expect(!accessory.controlModifier)

            // P2-3 trigger 1: Existing text "ab" + Ctrl + system keyboard backspace preserves Ctrl;
            // following 'c' sends C-c, and following Return emits nothing instead of executing Enter.
            terminal.prepareForExternalInput()
            sent.removeAll()
            proxy.insertText("ab")
            sent.removeAll()
            try press(id: "terminal-accessory-ctrl", in: accessory)
            proxy.deleteBackward()
            #expect(sent == [[.backspace]])
            #expect(accessory.controlModifier)
            proxy.insertText("c")
            #expect(sent == [[.backspace], [.ctrl("c")]])
            #expect(!accessory.controlModifier)

            terminal.prepareForExternalInput()
            sent.removeAll()
            proxy.insertText("ab")
            sent.removeAll()
            try press(id: "terminal-accessory-ctrl", in: accessory)
            proxy.deleteBackward()
            #expect(accessory.controlModifier)
            proxy.insertText("\n")
            #expect(sent == [[.backspace]], "Ctrl -> Backspace -> Return must not accidentally submit Enter")
            #expect(!accessory.controlModifier)

            // Anchor-boundary backspace also preserves Ctrl for the following key.
            terminal.prepareForExternalInput()
            sent.removeAll()
            try press(id: "terminal-accessory-ctrl", in: accessory)
            proxy.deleteBackward()
            #expect(sent == [[.backspace]])
            #expect(accessory.controlModifier)
            proxy.insertText("c")
            #expect(sent == [[.backspace], [.ctrl("c")]])
            #expect(!accessory.controlModifier)

            // Deleting via native `replace(_:withText: "")` still clears Ctrl/Alt (P1-1 preserved).
            terminal.prepareForExternalInput()
            proxy.insertText("ab")
            sent.removeAll()
            let delStart = try #require(proxy.position(from: proxy.beginningOfDocument, offset: 2))
            let delEnd = try #require(proxy.position(from: proxy.beginningOfDocument, offset: 3))
            let delRange = try #require(proxy.textRange(from: delStart, to: delEnd))
            try press(id: "terminal-accessory-ctrl", in: accessory)
            proxy.replace(delRange, withText: "")
            #expect(sent == [[.backspace]])
            #expect(!accessory.controlModifier)

            // Ctrl-only preserves unmodified toolbar and accessory buttons when Alt is off.
            sent.removeAll()
            try press(id: "terminal-accessory-ctrl", in: accessory)
            #expect(terminal.resolveExplicitToolbarKey(.left).keys == [.left])
            #expect(accessory.controlModifier)
            try press(id: "terminal-accessory-slash", in: accessory)
            #expect(sent == [[.text("/")]])
            #expect(accessory.controlModifier)
            accessory.clearModifiers()

            // 11. EX-4: Hardware keyboard optionAsMetaKey property remains untouched.
            let initialOptionAsMeta = terminal.optionAsMetaKey
            terminal.optionAsMetaKey.toggle()
            #expect(terminal.optionAsMetaKey != initialOptionAsMeta)
            terminal.optionAsMetaKey = initialOptionAsMeta
        }

        // MARK: - TC10: P2-1 extended keyboard, P2-2 3-state & lifecycle resets, A2 repeat

        @Test("P2-1: Extended keyboard sends complete Shift chords, F1-F10, Insert, and PageUp/Down", arguments: [false, true])
        func extendedKeyboardCompleteSequences(applicationCursor: Bool) throws {
            let terminal = makeTerminal()
            if applicationCursor { terminal.feed(text: "\u{1b}[?1h") }
            let accessory = try #require(terminal.inputAccessoryView as? CtrlxTerminalAccessory)
            terminal.inputView = nil
            try press(id: "terminal-accessory-keyboard", in: accessory)
            let keyboard = try #require(terminal.inputView as? CtrlxTerminalKeyboardView)
            #expect(keyboard.bounds.height >= CtrlxTerminalKeyboardView.minimumHeight)
            #expect(accessory.views.count == 10)
            #expect(accessory.isExtendedKeyboardActive)

            var sent: [[TmuxKey]] = []
            terminal.onInput = { sent.append($0) }

            let chords: [(String, TmuxKey)] = [
                ("⇧←", .text("\u{1b}[1;2D")), ("⇧→", .text("\u{1b}[1;2C")),
                ("⇧↑", .text("\u{1b}[1;2A")), ("⇧↓", .text("\u{1b}[1;2B")),
                ("⇧Tab", .backtab), ("⇧Enter", .shiftEnter),
            ]
            for (title, expected) in chords {
                sent.removeAll()
                try press(title: title, in: keyboard)
                #expect(sent == [[expected]])
                #expect(!accessory.controlModifier)
                #expect(!accessory.altModifier)
            }

            // Direct chords neither combine with nor clear a pending Ctrl or Alt.
            try press(id: "terminal-accessory-ctrl", in: accessory)
            try press(id: "terminal-accessory-alt", in: accessory)
            sent.removeAll()
            try press(title: "⇧←", in: keyboard)
            try press(title: "⇧Enter", in: keyboard)
            #expect(sent == [[.text("\u{1b}[1;2D")], [.shiftEnter]])
            #expect(accessory.controlModifier)
            #expect(accessory.altModifier)
            terminal.insertText("x")
            #expect(sent.last == [.ctrlAlt("x")])
            #expect(!accessory.controlModifier && !accessory.altModifier)

            // P2-1: F1-F10, Insert, Home, End, PageUp (fixing upstream typo), PageDown, Forward Delete.
            let extendedCases: [(String, [TmuxKey])] = [
                ("F1", [.text("\u{1b}OP")]),
                ("F2", [.text("\u{1b}OQ")]),
                ("F3", [.text("\u{1b}OR")]),
                ("F4", [.text("\u{1b}OS")]),
                ("F5", [.text("\u{1b}[15~")]),
                ("F6", [.text("\u{1b}[17~")]),
                ("F7", [.text("\u{1b}[18~")]),
                ("F8", [.text("\u{1b}[19~")]),
                ("F9", [.text("\u{1b}[20~")]),
                ("F10", [.text("\u{1b}[21~")]),
                ("ins", [.text("\u{1b}[2~")]),
                ("home", [.home]),
                ("end", [.end]),
                ("pgup", [.pageUp]),
                ("pgdn", [.pageDown]),
            ]
            for (title, expected) in extendedCases {
                sent.removeAll()
                try press(title: title, in: keyboard)
                #expect(sent == [expected], "Unexpected sequence for \(title)")
            }

            sent.removeAll()
            try press(id: "terminal-ext-del", in: keyboard)
            #expect(sent == [[.delete]])

            // Existing accessory arrows and text remain unmodified afterward.
            sent.removeAll()
            try press(id: "terminal-accessory-up", in: accessory)
            terminal.insertText("x")
            #expect(sent == [[.up], [.text("x")]])

            // Deferred focus release must not let the extended keyboard send to an inactive pane.
            terminal.updateInput(isEnabled: false, keyboardRequested: false)
            sent.removeAll()
            try press(title: "⇧Enter", in: keyboard)
            #expect(sent.isEmpty)
        }

        @Test("P2-2: Preserves hidden, system, and extended keyboard states and resets modifiers on lifecycle events")
        func keyboardThreeStatesAndLifecycleResets() async throws {
            let fixture = TerminalSelectionRoutingTests()
            let (window, terminal) = await fixture.makeView()
            defer { fixture.close(window, terminal) }
            let accessory = try #require(terminal.inputAccessoryView as? CtrlxTerminalAccessory)
            let proxy = try #require(findInputProxy(in: window))

            // 1. Collapsed (hiddenKeyboardView) <-> extended keyboard <-> hiddenKeyboardView.
            terminal.updateInput(isEnabled: true, keyboardRequested: false)
            try await waitUntil { terminal.inputView?.backgroundColor == .clear }
            let hiddenView = try #require(terminal.inputView)

            try press(id: "terminal-accessory-keyboard", in: accessory)
            #expect(terminal.inputView is CtrlxTerminalKeyboardView)
            #expect(accessory.isExtendedKeyboardActive)

            try press(id: "terminal-accessory-keyboard", in: accessory)
            #expect(terminal.inputView === hiddenView)
            #expect(!accessory.isExtendedKeyboardActive)

            // 2. System keyboard (nil) <-> extended keyboard <-> system keyboard (nil).
            terminal.updateInput(isEnabled: true, keyboardRequested: true)
            try await waitUntil { terminal.keyboardRequested && terminal.inputView == nil }

            try press(id: "terminal-accessory-keyboard", in: accessory)
            #expect(terminal.inputView is CtrlxTerminalKeyboardView)
            try press(id: "terminal-accessory-keyboard", in: accessory)
            #expect(terminal.inputView == nil)

            // 3. Lifecycle resets clear Ctrl/Alt and cancel active repeat:
            // a) isEnabled = false
            try press(id: "terminal-accessory-ctrl", in: accessory)
            try press(id: "terminal-accessory-alt", in: accessory)
            terminal.updateInput(isEnabled: false, keyboardRequested: false)
            #expect(!accessory.controlModifier && !accessory.altModifier)
            #expect(accessory.repeatTask == nil)

            // Re-enable for remaining lifecycle checks.
            terminal.updateInput(isEnabled: true, keyboardRequested: false)
            try await waitUntil { terminal.inputEnabled && proxy.isFirstResponder }

            // b) Resign first responder (blur)
            try press(id: "terminal-accessory-alt", in: accessory)
            #expect(accessory.altModifier)
            _ = proxy.resignFirstResponder()
            #expect(!accessory.altModifier)

            // c) Scene inactive
            try press(id: "terminal-accessory-ctrl", in: accessory)
            try press(id: "terminal-accessory-alt", in: accessory)
            terminal.isSceneActive = false
            #expect(!accessory.controlModifier && !accessory.altModifier)
            terminal.isSceneActive = true

            // d) App willResignActive / didEnterBackground notifications
            try press(id: "terminal-accessory-alt", in: accessory)
            NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
            #expect(!accessory.altModifier)

            try press(id: "terminal-accessory-ctrl", in: accessory)
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            #expect(!accessory.controlModifier)

            // e) Window detachment (pane switch / unmount)
            try press(id: "terminal-accessory-alt", in: accessory)
            let superview = terminal.superview
            terminal.removeFromSuperview()
            #expect(!accessory.altModifier)
            superview?.addSubview(terminal)
        }

        @Test("A2 ruling: Holding accessory arrow while Alt is active emits 1 Alt chord and aborts repeat until release")
        func accessoryHoldRepeatStopsOnAltAndResumesAfterRelease() async throws {
            let terminal = makeTerminal()
            let accessory = try #require(terminal.inputAccessoryView as? CtrlxTerminalAccessory)
            accessory.repeatInitialDelay = .milliseconds(40)
            accessory.repeatInterval = .milliseconds(25)

            var sent: [[TmuxKey]] = []
            terminal.onInput = { sent.append($0) }

            let downButton = try #require(accessory.views.compactMap { $0 as? UIButton }.first {
                $0.accessibilityIdentifier == "terminal-accessory-down"
            })

            // Hold ↓ with Alt active -> single Alt+↓, no auto-repeat while held.
            try press(id: "terminal-accessory-alt", in: accessory)
            trigger(downButton, for: .touchDown)
            try await Task.sleep(for: .milliseconds(130))
            #expect(sent == [[.text("\u{1b}[1;3B")]])
            #expect(!accessory.altModifier)
            #expect(accessory.repeatTask == nil)
            trigger(downButton, for: .touchUpInside)

            // Re-press ↓ after release -> ordinary auto-repeat resumes.
            sent.removeAll()
            trigger(downButton, for: .touchDown)
            try await Task.sleep(for: .milliseconds(140))
            trigger(downButton, for: .touchUpInside)
            #expect(sent.count >= 2)
            #expect(sent.allSatisfy { $0 == [.down] })
            #expect(accessory.repeatTask == nil)
        }

        @Test("P1-3: Accessory ↑/↓ hold-repeat stops across atomic terminal resets and resumes on fresh press")
        func accessoryHoldRepeatStopsAcrossAtomicStreamReset() async throws {
            let coordinator = StreamCoordinator(paneId: "%1", fontName: "Menlo", fontSize: 12)
            let lease = UUID()
            _ = coordinator.beginAttempt(leaseId: lease)
            coordinator.willSendStartRequest()
            coordinator.receiveStartAcknowledgement()
            coordinator.handleStreamMessage(
                TerminalStreamMessage(
                    paneId: "%1",
                    updateType: .initialState(.init(width: 40, height: 12, content: Data("boot".utf8))),
                    leaseId: lease
                )
            )
            let state = try #require(coordinator.terminalState)
            let tokenBeforeReset = try #require(coordinator.toolbarInputToken)

            var sent: [[TmuxKey]] = []
            let container = TerminalStreamContainerView(
                terminalState: state,
                theme: .defaultDark,
                scrollingPluginID: nil,
                codexQuestionID: nil,
                inputEnabled: true,
                mouseReportingEnabled: false,
                keyboardRequested: false,
                onKeyboardRequest: nil,
                keyboardIsTransitioning: false,
                questionExpansionEnabled: false,
                onExpandCodexQuestions: { _, _ in false },
                inputSessionTokenProvider: { coordinator.toolbarInputToken },
                onInput: { sent.append($0) },
                onRawInput: { _ in },
                onCompositionStart: { },
                onPasteText: { _ in },
                onPasteImage: nil,
                onViewportGridChange: { _ in },
                onInitialPresentation: { }
            )
            let host = UIHostingController(rootView: container)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            host.view.layoutIfNeeded()

            let terminal = try #require(findTerminal(in: host.view))
            let accessory = try #require(terminal.inputAccessoryView as? CtrlxTerminalAccessory)
            accessory.repeatInitialDelay = .milliseconds(80)
            accessory.repeatInterval = .milliseconds(25)

            let upButton = try #require(accessory.views.compactMap { $0 as? UIButton }.first {
                $0.accessibilityIdentifier == "terminal-accessory-up"
            })
            let downButton = try #require(accessory.views.compactMap { $0 as? UIButton }.first {
                $0.accessibilityIdentifier == "terminal-accessory-down"
            })

            // 1. Atomic reset starts AND completes inside repeatInitialDelay:
            // only initial touch-down ↑ is sent; 0 repeat ticks fire after recovery.
            trigger(upButton, for: .touchDown)
            #expect(sent == [[.up]])
            try await Task.sleep(for: .milliseconds(20))
            coordinator.handleStreamMessage(
                TerminalStreamMessage(
                    paneId: "%1",
                    updateType: .resetState(.init(width: 40, height: 12, content: Data("ab".utf8), contentByteCount: 4))
                )
            )
            #expect(coordinator.toolbarInputToken == nil)
            #expect(accessory.repeatTask == nil)
            try await Task.sleep(for: .milliseconds(20))
            coordinator.handleStreamMessage(
                TerminalStreamMessage(
                    paneId: "%1",
                    updateType: .dataChunk(.init(data: Data("cd".utf8)))
                )
            )
            let tokenAfterFirstReset = try #require(coordinator.toolbarInputToken)
            #expect(tokenAfterFirstReset != tokenBeforeReset)
            try await Task.sleep(for: .milliseconds(140))
            trigger(upButton, for: .touchUpInside)
            #expect(sent == [[.up]], "Atomic reset + recovery inside initialDelay must abort stale ↑ auto-repeat")

            // 2. Atomic reset spans past repeatInitialDelay: 0 sends during reset and 0 after recovery.
            sent.removeAll()
            trigger(downButton, for: .touchDown)
            #expect(sent == [[.down]])
            try await Task.sleep(for: .milliseconds(20))
            coordinator.handleStreamMessage(
                TerminalStreamMessage(
                    paneId: "%1",
                    updateType: .resetState(.init(width: 40, height: 12, content: Data("ef".utf8), contentByteCount: 4))
                )
            )
            #expect(coordinator.toolbarInputToken == nil)
            // Pressing a non-repeating accessory key mid-reset also fails closed.
            try press(id: "terminal-accessory-slash", in: accessory)
            #expect(sent == [[.down]])
            try await Task.sleep(for: .milliseconds(110))
            #expect(sent == [[.down]], "No ↓ repeat may fire while atomic reset is pending")
            coordinator.handleStreamMessage(
                TerminalStreamMessage(
                    paneId: "%1",
                    updateType: .dataChunk(.init(data: Data("gh".utf8)))
                )
            )
            let tokenAfterSecondReset = try #require(coordinator.toolbarInputToken)
            #expect(tokenAfterSecondReset != tokenAfterFirstReset)
            try await Task.sleep(for: .milliseconds(90))
            trigger(downButton, for: .touchUpInside)
            #expect(sent == [[.down]], "No ↓ repeat may resume after spanning atomic reset completes")

            // 3. Direct token rotation without explicit cancel callback (race guard):
            // repeat loop still detects token mismatch and aborts with 0 extra keys.
            sent.removeAll()
            var syntheticToken: UUID? = UUID()
            terminal.inputSessionTokenProvider = { syntheticToken }
            trigger(upButton, for: .touchDown)
            #expect(sent == [[.up]])
            syntheticToken = UUID()
            try await Task.sleep(for: .milliseconds(150))
            trigger(upButton, for: .touchUpInside)
            #expect(sent == [[.up]], "Token rotation race must still abort accessory repeat")
            #expect(accessory.repeatTask == nil)

            // 4. Fresh press after recovery restores ordinary auto-repeat, and Alt+↑ preserves A2 single chord.
            terminal.inputSessionTokenProvider = { coordinator.toolbarInputToken }
            sent.removeAll()
            trigger(upButton, for: .touchDown)
            try await Task.sleep(for: .milliseconds(150))
            trigger(upButton, for: .touchUpInside)
            #expect(sent.count >= 2)
            #expect(sent.allSatisfy { $0 == [.up] })

            sent.removeAll()
            try press(id: "terminal-accessory-alt", in: accessory)
            trigger(upButton, for: .touchDown)
            try await Task.sleep(for: .milliseconds(120))
            trigger(upButton, for: .touchUpInside)
            #expect(sent == [[.text("\u{1b}[1;3A")]])
            #expect(!accessory.altModifier)
        }

        // MARK: - TC11: P1-2 TerminalKeyboardBar explicit key linkage, A2 repeat, and non-key channel isolation

        @Test("P1-2 & A2: TerminalKeyboardBar explicit keys combine with Alt, abort hold-repeat, and isolate non-key actions")
        func toolbarExplicitKeyLinkageAndChannelIsolation() async throws {
            let terminal = makeTerminal()
            let accessory = try #require(terminal.inputAccessoryView as? CtrlxTerminalAccessory)

            // 1. Explicit single-key buttons from TerminalKeyboardBar: ←, →, ⌫, Send, ␣, $, esc.
            let toolbarCases: [(TmuxKey, [TmuxKey])] = [
                (.left, [.text("\u{1b}[1;3D")]),
                (.right, [.text("\u{1b}[1;3C")]),
                (.backspace, [.text("\u{1b}\u{7f}")]),
                (.enter, [.text("\u{1b}\r")]),
                (.space, [.text("\u{1b} ")]),
                (.text("$"), [.text("\u{1b}$")]),
                (.escape, [.escape]),
            ]
            for (key, expected) in toolbarCases {
                try press(id: "terminal-accessory-alt", in: accessory)
                #expect(accessory.altModifier)
                let resolution = terminal.resolveExplicitToolbarKey(key)
                #expect(resolution.keys == expected)
                #expect(resolution.didConsumeModifier)
                #expect(resolution.shouldSuppressRepeat)
                #expect(!accessory.altModifier)
            }

            // 2. P2-4 & A2: Cancelled touch (scroll/swipe before initialDelay) emits ZERO keys;
            // short tap emits 1 key; confirmed hold with Alt emits 1 Alt chord and aborts repeat;
            // next confirmed hold resumes ordinary repeat without trailing double-fire on release.
            let controller = TerminalKeyRepeatController(
                initialDelay: .milliseconds(80),
                repeatInterval: .milliseconds(25)
            )
            var sent: [[TmuxKey]] = []

            // 2a. P2-4: Touch-down on ⌫ then cancelled by horizontal scroll / vertical swipe after 35ms (no tap action).
            controller.pressBegan {
                let res = terminal.resolveExplicitToolbarKey(.backspace)
                if !res.keys.isEmpty { sent.append(res.keys) }
                return res.shouldSuppressRepeat ? .sentStopRepeat : .sentAllowRepeat
            }
            try await Task.sleep(for: .milliseconds(35))
            controller.pressEnded()
            try await Task.sleep(for: .milliseconds(90))
            #expect(sent.isEmpty, "Cancelled touch-down (scroll/swipe) must never emit an accidental backspace")
            #expect(!controller.isRepeating)

            // 2b. Short tap (touch-down -> release before initialDelay + confirmed tap action) emits exactly 1 key.
            controller.pressBegan {
                let res = terminal.resolveExplicitToolbarKey(.backspace)
                if !res.keys.isEmpty { sent.append(res.keys) }
                return res.shouldSuppressRepeat ? .sentStopRepeat : .sentAllowRepeat
            }
            try await Task.sleep(for: .milliseconds(20))
            controller.pressEnded()
            controller.activateTap {
                let res = terminal.resolveExplicitToolbarKey(.backspace)
                if !res.keys.isEmpty { sent.append(res.keys) }
                return res.shouldSuppressRepeat ? .sentStopRepeat : .sentAllowRepeat
            }
            #expect(sent == [[.backspace]])

            // 2c. A2: Confirmed hold past initialDelay with Alt active emits 1 Alt+← and aborts repeat until release;
            // lifting the finger does not fire a trailing second key regardless of whether SwiftUI delivers
            // `Button.action` (`activateTap`) before or after `onChange(of: isPressed)` (`pressEnded`).
            sent.removeAll()
            try press(id: "terminal-accessory-alt", in: accessory)
            controller.pressBegan {
                let res = terminal.resolveExplicitToolbarKey(.left)
                if !res.keys.isEmpty { sent.append(res.keys) }
                return res.shouldSuppressRepeat ? .sentStopRepeat : .sentAllowRepeat
            }
            try await Task.sleep(for: .milliseconds(160))
            #expect(sent == [[.text("\u{1b}[1;3D")]])
            #expect(!controller.isRepeating)
            #expect(!accessory.altModifier)
            controller.activateTap {
                let res = terminal.resolveExplicitToolbarKey(.left)
                if !res.keys.isEmpty { sent.append(res.keys) }
                return res.shouldSuppressRepeat ? .sentStopRepeat : .sentAllowRepeat
            }
            controller.pressEnded()
            #expect(sent == [[.text("\u{1b}[1;3D")]], "Release (action-before-isPressed) after confirmed Alt hold must not emit a trailing plain key")

            // Verify reverse release ordering (`pressEnded` before `activateTap`) as well.
            sent.removeAll()
            try press(id: "terminal-accessory-alt", in: accessory)
            controller.pressBegan {
                let res = terminal.resolveExplicitToolbarKey(.left)
                if !res.keys.isEmpty { sent.append(res.keys) }
                return res.shouldSuppressRepeat ? .sentStopRepeat : .sentAllowRepeat
            }
            try await Task.sleep(for: .milliseconds(160))
            #expect(sent == [[.text("\u{1b}[1;3D")]])
            controller.pressEnded()
            controller.activateTap {
                let res = terminal.resolveExplicitToolbarKey(.left)
                if !res.keys.isEmpty { sent.append(res.keys) }
                return res.shouldSuppressRepeat ? .sentStopRepeat : .sentAllowRepeat
            }
            #expect(sent == [[.text("\u{1b}[1;3D")]], "Release (isPressed-before-action) after confirmed Alt hold must not emit a trailing plain key")

            // 2d. Next confirmed hold after release restores ordinary repeat.
            sent.removeAll()
            controller.pressBegan {
                let res = terminal.resolveExplicitToolbarKey(.left)
                if !res.keys.isEmpty { sent.append(res.keys) }
                return res.shouldSuppressRepeat ? .sentStopRepeat : .sentAllowRepeat
            }
            try await Task.sleep(for: .milliseconds(170))
            controller.pressEnded()
            controller.activateTap {
                let res = terminal.resolveExplicitToolbarKey(.left)
                if !res.keys.isEmpty { sent.append(res.keys) }
                return res.shouldSuppressRepeat ? .sentStopRepeat : .sentAllowRepeat
            }
            #expect(sent.count >= 2)
            #expect(sent.allSatisfy { $0 == [.left] })

            // 3. P1-3 regression: Shared multi-pane toolbar hold binds original (hostID, paneID, inputBinding, streamToken).
            // Switching active pane mid-hold, losing readiness/connection, OR brief same-pane stream drop/recovery
            // (or atomic reset) inside the initialDelay window all reject the stale hold until a fresh press.
            let paneSwitchController = TerminalKeyRepeatController(
                initialDelay: .milliseconds(50),
                repeatInterval: .milliseconds(25)
            )
            let coordinator = StreamCoordinator(paneId: "%1", fontName: "Menlo", fontSize: 12)
            func bringStreamReady(_ streamCoordinator: StreamCoordinator, paneID: String) throws -> UUID {
                let lease = UUID()
                _ = streamCoordinator.beginAttempt(leaseId: lease)
                streamCoordinator.willSendStartRequest()
                streamCoordinator.receiveStartAcknowledgement()
                streamCoordinator.handleStreamMessage(
                    TerminalStreamMessage(
                        paneId: paneID,
                        updateType: .initialState(.init(width: 80, height: 24, content: Data("ready".utf8))),
                        leaseId: lease
                    )
                )
                return try #require(streamCoordinator.toolbarInputToken)
            }

            let initialToken = try bringStreamReady(coordinator, paneID: "%1")
            var activePane = "%1"
            var isConnected = true
            var paneEvents: [String] = []
            let paneATarget = TerminalToolbarKeyTarget(
                hostID: "host-1",
                paneID: "%1",
                inputBinding: .legacy(pairID: "host-1"),
                streamToken: initialToken
            )

            func sendBoundKey(
                _ key: TmuxKey,
                expectedTarget: TerminalToolbarKeyTarget?
            ) -> TerminalToolbarKeySendResult {
                let liveTarget = TerminalToolbarKeyTarget(
                    hostID: "host-1",
                    paneID: activePane,
                    inputBinding: .legacy(pairID: "host-1"),
                    streamToken: coordinator.toolbarInputToken
                )
                return TerminalToolbarKeyDispatch.send(
                    key,
                    expectedTarget: expectedTarget,
                    isHostConnected: isConnected,
                    liveTarget: liveTarget,
                    cancelVoiceIfEscape: { false },
                    deliver: { key, expectedStreamToken in
                        guard
                            coordinator.isReadyForToolbarInput,
                            let currentToken = coordinator.toolbarInputToken,
                            expectedStreamToken == nil || expectedStreamToken == currentToken else { return nil }
                        paneEvents.append("\(activePane)-\(key.tmuxKeyName)")
                        return .init(keys: [key], didConsumeModifier: false, shouldSuppressRepeat: false)
                    }
                )
            }

            paneSwitchController.pressBegan {
                sendBoundKey(.backspace, expectedTarget: paneATarget)
            }
            try await Task.sleep(for: .milliseconds(85))
            #expect(!paneEvents.isEmpty)
            #expect(paneEvents.allSatisfy { $0 == "%1-BSpace" })

            // Switch to pane %2 mid-hold without releasing: even if a repeat tick races before
            // SwiftUI delivers `.onChange(of: target)`, `.rejected` terminates repeat immediately
            // and releasing the finger does not fire a trailing tap onto %2.
            activePane = "%2"
            try await Task.sleep(for: .milliseconds(90))
            #expect(!paneSwitchController.isRepeating)
            paneSwitchController.activateTap {
                sendBoundKey(
                    .backspace,
                    expectedTarget: TerminalToolbarKeyTarget(
                        hostID: "host-1",
                        paneID: activePane,
                        inputBinding: .legacy(pairID: "host-1"),
                        streamToken: coordinator.toolbarInputToken
                    )
                )
            }
            paneSwitchController.pressEnded()
            #expect(paneEvents.allSatisfy { $0 == "%1-BSpace" }, "Switching panes mid-hold must never send backspaces to %2")

            // Switching target before initialDelay triggers `cancelActivePress()` and suppresses release tap.
            paneEvents.removeAll()
            activePane = "%1"
            paneSwitchController.pressBegan {
                sendBoundKey(.backspace, expectedTarget: paneATarget)
            }
            activePane = "%2"
            paneSwitchController.cancelActivePress()
            paneSwitchController.activateTap {
                sendBoundKey(
                    .backspace,
                    expectedTarget: TerminalToolbarKeyTarget(
                        hostID: "host-1",
                        paneID: activePane,
                        inputBinding: .legacy(pairID: "host-1"),
                        streamToken: coordinator.toolbarInputToken
                    )
                )
            }
            paneSwitchController.pressEnded()
            #expect(paneEvents.isEmpty, "Target change before initialDelay must suppress tap release onto new pane")

            // P1-3 round 2 regression: Same pane loses streaming eligibility and recovers INSIDE
            // the initialDelay window (host connection, paneID, and inputBinding all stay unchanged).
            // The stale hold must emit 0 backspaces even after recovery, until a fresh press begins.
            paneEvents.removeAll()
            activePane = "%1"
            let preDropToken = try #require(coordinator.toolbarInputToken)
            let preDropTarget = TerminalToolbarKeyTarget(
                hostID: "host-1",
                paneID: "%1",
                inputBinding: .legacy(pairID: "host-1"),
                streamToken: preDropToken
            )
            paneSwitchController.pressBegan {
                sendBoundKey(.backspace, expectedTarget: preDropTarget)
            }
            coordinator.handleStreamMessage(TerminalStreamMessage(paneId: "%1", updateType: .streamEnd))
            #expect(coordinator.toolbarInputToken == nil)
            let recoveredToken = try bringStreamReady(coordinator, paneID: "%1")
            #expect(recoveredToken != preDropToken)
            try await Task.sleep(for: .milliseconds(120))
            #expect(!paneSwitchController.isRepeating)
            paneSwitchController.activateTap {
                sendBoundKey(
                    .backspace,
                    expectedTarget: TerminalToolbarKeyTarget(
                        hostID: "host-1",
                        paneID: "%1",
                        inputBinding: .legacy(pairID: "host-1"),
                        streamToken: recoveredToken
                    )
                )
            }
            paneSwitchController.pressEnded()
            #expect(paneEvents.isEmpty, "Brief same-pane stream drop/recovery inside initialDelay must abort the old hold")

            // Same-pane atomic reset inside initialDelay also rotates toolbarInputToken and aborts stale hold.
            let preResetTarget = TerminalToolbarKeyTarget(
                hostID: "host-1",
                paneID: "%1",
                inputBinding: .legacy(pairID: "host-1"),
                streamToken: recoveredToken
            )
            paneSwitchController.pressBegan {
                sendBoundKey(.backspace, expectedTarget: preResetTarget)
            }
            coordinator.handleStreamMessage(
                TerminalStreamMessage(
                    paneId: "%1",
                    updateType: .resetState(.init(width: 80, height: 24, content: Data("ab".utf8), contentByteCount: 4))
                )
            )
            #expect(coordinator.toolbarInputToken == nil)
            coordinator.handleStreamMessage(
                TerminalStreamMessage(
                    paneId: "%1",
                    updateType: .dataChunk(.init(data: Data("cd".utf8)))
                )
            )
            let postResetToken = try #require(coordinator.toolbarInputToken)
            #expect(postResetToken != recoveredToken)
            try await Task.sleep(for: .milliseconds(120))
            #expect(!paneSwitchController.isRepeating)
            paneSwitchController.pressEnded()
            #expect(paneEvents.isEmpty, "Atomic reset inside initialDelay must abort the old hold")

            // A fresh press after recovery binds the new token and repeats normally.
            let freshTarget = TerminalToolbarKeyTarget(
                hostID: "host-1",
                paneID: "%1",
                inputBinding: .legacy(pairID: "host-1"),
                streamToken: postResetToken
            )
            paneSwitchController.pressBegan {
                sendBoundKey(.backspace, expectedTarget: freshTarget)
            }
            try await Task.sleep(for: .milliseconds(110))
            paneSwitchController.pressEnded()
            #expect(paneEvents.count >= 2)
            #expect(paneEvents.allSatisfy { $0 == "%1-BSpace" })

            // Temporary disconnect/unavailability stops repeat immediately and does not resume upon recovery.
            paneEvents.removeAll()
            activePane = "%1"
            isConnected = false
            paneSwitchController.pressBegan {
                sendBoundKey(.backspace, expectedTarget: freshTarget)
            }
            try await Task.sleep(for: .milliseconds(80))
            #expect(paneEvents.isEmpty)
            #expect(!paneSwitchController.isRepeating)

            isConnected = true
            try await Task.sleep(for: .milliseconds(80))
            #expect(paneEvents.isEmpty, "Recovering connection must not resume a rejected repeat loop")
            paneSwitchController.pressEnded()

            // 4. P1-2 isolation: non-key channels (voice, Quick Phrases, Agent commands, TerminalCustomButton)
            // call prepareForExternalInput() and enqueue raw keys without resolveExplicitToolbarKey;
            // they must NOT consume pending Alt or inject synthetic ESC.
            try press(id: "terminal-accessory-alt", in: accessory)
            #expect(accessory.altModifier)
            terminal.prepareForExternalInput()
            #expect(accessory.altModifier, "Non-key external input must not consume pending Alt")

            // 5. Mounted TerminalStreamContainerView wires TerminalState.resolveExplicitToolbarKey cleanly.
            let state = TerminalState(width: 40, height: 12, fontName: "Menlo", fontSize: 12)
            let container = TerminalStreamContainerView(
                terminalState: state, theme: .defaultDark, scrollingPluginID: nil, codexQuestionID: nil,
                inputEnabled: true, mouseReportingEnabled: false,
                keyboardRequested: false, onKeyboardRequest: nil, keyboardIsTransitioning: false,
                questionExpansionEnabled: false, onExpandCodexQuestions: { _, _ in false },
                onInput: { _ in }, onRawInput: { _ in }, onCompositionStart: { },
                onPasteText: { _ in }, onPasteImage: nil,
                onViewportGridChange: { _ in }, onInitialPresentation: { }
            )
            let host = UIHostingController(rootView: container)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            host.view.layoutIfNeeded()

            let mountedTerminal = try #require(findTerminal(in: host.view))
            let mountedAccessory = try #require(mountedTerminal.inputAccessoryView as? CtrlxTerminalAccessory)
            try press(id: "terminal-accessory-alt", in: mountedAccessory)
            #expect(mountedAccessory.altModifier)
            let wiredResolution = try #require(state.resolveExplicitToolbarKey?(.right))
            #expect(wiredResolution.keys == [.text("\u{1b}[1;3C")])
            #expect(wiredResolution.shouldSuppressRepeat)
            #expect(!mountedAccessory.altModifier)

            // Non-key channel on mounted TerminalState leaves pending Alt untouched.
            try press(id: "terminal-accessory-alt", in: mountedAccessory)
            state.prepareForExternalInput?()
            #expect(mountedAccessory.altModifier)
        }

        @Test("P1-3 & P2-4: Mounted shared TerminalKeyboardBar isolates pane switches and swipe gestures")
        func mountedSharedTerminalKeyboardBarPaneSwitchAndSwipeGesture() async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
            } operation: {
                let relayClient = ViewerRelayClient()
                let settings = IOSSettings()
                let shareInbox = IOSShareInbox()
                let voiceSession = TerminalVoiceInputSession()
                let tokenPane1 = UUID()
                let tokenPane2 = UUID()
                let harness = SharedToolbarHarness(activePaneID: "%1", activeStreamToken: tokenPane1)

                var deliveredKeys: [(String, TmuxKey)] = []
                var swipedDirections: [TerminalBarSwipePolicy.Direction] = []

                @MainActor
                func productionSendKey(
                    _ key: TmuxKey,
                    expectedTarget: TerminalToolbarKeyTarget?
                ) -> TerminalToolbarKeySendResult {
                    let liveTarget = TerminalToolbarKeyTarget(
                        hostID: "host-1",
                        paneID: harness.activePaneID,
                        inputBinding: .legacy(pairID: "host-1"),
                        streamToken: harness.activeStreamToken
                    )
                    return TerminalToolbarKeyDispatch.send(
                        key,
                        expectedTarget: expectedTarget,
                        isHostConnected: true,
                        liveTarget: liveTarget,
                        cancelVoiceIfEscape: { false },
                        deliver: { key, expectedToken in
                            guard let liveToken = harness.activeStreamToken,
                                  expectedToken == nil || expectedToken == liveToken else { return nil }
                            deliveredKeys.append((harness.activePaneID, key))
                            return .init(keys: [key], didConsumeModifier: false, shouldSuppressRepeat: false)
                        }
                    )
                }

                let host = UIHostingController(
                    rootView: SharedToolbarHostView(
                        harness: harness,
                        voiceSession: voiceSession,
                        relayClient: relayClient,
                        settings: settings,
                        shareInbox: shareInbox,
                        onSendKey: productionSendKey,
                        onSwipe: { direction in
                            swipedDirections.append(direction)
                        }
                    )
                )
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 180))
                window.rootViewController = host
                window.makeKeyAndVisible()
                defer { window.isHidden = true }
                host.view.layoutIfNeeded()

                // Verify mounted UIKit hierarchy contains the horizontal scroll view and
                // TerminalBarSwipeGesture's coordinator arbitrates against the scroll pan cleanly.
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                await Task.yield()
                let scrollViews = collectViews(of: UIScrollView.self, in: host.view)
                #expect(!scrollViews.isEmpty)
                let coordinator = TerminalBarSwipeGesture.Coordinator(
                    onSwipe: { swipedDirections.append($0) },
                    onProgress: nil
                )
                let swipePan = UIPanGestureRecognizer()
                swipePan.maximumNumberOfTouches = 1
                swipePan.cancelsTouchesInView = true
                swipePan.delaysTouchesBegan = false
                swipePan.delegate = coordinator
                #expect(scrollViews.contains {
                    coordinator.gestureRecognizer(swipePan, shouldBeRequiredToFailBy: $0.panGestureRecognizer)
                })

                // Verify TerminalBarSwipePolicy rejects swipe initiation past the hold threshold
                // while allowing fast swipe gestures (< 300ms, strictly before repeat initialDelay 500ms).
                #expect(TerminalBarSwipePolicy.startDirection(translation: CGPoint(x: 0, y: 18), elapsed: 0.12) == .down)
                #expect(TerminalBarSwipePolicy.startDirection(translation: CGPoint(x: 0, y: 18), elapsed: 0.5) == nil)
                #expect(deliveredKeys.isEmpty)
                #expect(swipedDirections.isEmpty)

                // Verify TerminalKeyboardBar.currentTarget propagates active paneID & activeStreamToken.
                let barForPane1 = TerminalKeyboardBar(
                    voiceSession: voiceSession,
                    relayClient: relayClient,
                    clipboardPaste: .constant(nil),
                    isEnabled: true,
                    activeStreamToken: tokenPane1,
                    sendKey: productionSendKey,
                    phraseContext: TerminalPhraseContext(
                        hostID: "host-1",
                        paneID: "%1",
                        inputRevision: 0,
                        isConnected: true,
                        isInputAvailable: true,
                        hasBlockingForm: false
                    ),
                    quickActionPresentation: .constant(.init()),
                    customButtonStore: settings.customButtons,
                    sendCustomButton: { _ in false }
                )
                #expect(barForPane1.currentTarget.hostID == "host-1")
                #expect(barForPane1.currentTarget.paneID == "%1")
                #expect(barForPane1.currentTarget.streamToken == tokenPane1)

                // Drive the production dispatch closure against the mounted shared bar state:
                // 1) Matching target delivers to %1.
                let pane1Target = TerminalToolbarKeyTarget(
                    hostID: barForPane1.currentTarget.hostID,
                    paneID: barForPane1.currentTarget.paneID,
                    inputBinding: .legacy(pairID: "host-1"),
                    streamToken: barForPane1.currentTarget.streamToken
                )
                #expect(productionSendKey(.backspace, expectedTarget: pane1Target) == .sentAllowRepeat)
                #expect(deliveredKeys.count == 1 && deliveredKeys[0].0 == "%1" && deliveredKeys[0].1 == .backspace)

                // 2) Switching activePaneID & streamToken on the mounted bar causes the production
                // dispatch guard to reject the stale %1 hold without delivering to %2.
                harness.activePaneID = "%2"
                harness.activeStreamToken = tokenPane2
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(30))

                #expect(productionSendKey(.backspace, expectedTarget: pane1Target) == .rejected)
                #expect(deliveredKeys.count == 1)

                // 3) Rotating streamToken on the same pane (%2) rejects stale %2 target.
                let pane2Target = TerminalToolbarKeyTarget(
                    hostID: "host-1",
                    paneID: "%2",
                    inputBinding: .legacy(pairID: "host-1"),
                    streamToken: tokenPane2
                )
                #expect(productionSendKey(.backspace, expectedTarget: pane2Target) == .sentAllowRepeat)
                harness.activeStreamToken = UUID()
                #expect(productionSendKey(.backspace, expectedTarget: pane2Target) == .rejected)
                #expect(deliveredKeys.count == 2)
            }
        }

        private func collectViews<T: UIView>(of type: T.Type, in root: UIView?) -> [T] {
            guard let root else { return [] }
            var result: [T] = []
            if let match = root as? T {
                result.append(match)
            }
            for child in root.subviews {
                result += collectViews(of: type, in: child)
            }
            return result
        }

        // MARK: - Helpers

        private func makeTerminal() -> InteractiveTerminalView {
            let terminal = InteractiveTerminalView(frame: CGRect(x: 0, y: 0, width: 420, height: 300), font: nil)
            terminal.updateInput(isEnabled: true, keyboardRequested: false)
            return terminal
        }

        private func press(title: String, in keyboard: CtrlxTerminalKeyboardView) throws {
            let button = try #require(keyboard.views.compactMap { $0 as? UIButton }.first {
                $0.title(for: .normal) == title
            })
            trigger(button, for: .touchDown)
            trigger(button, for: .touchUpInside)
        }

        private func press(id: String, in keyboard: CtrlxTerminalKeyboardView) throws {
            let button = try #require(keyboard.views.compactMap { $0 as? UIButton }.first {
                $0.accessibilityIdentifier == id
            })
            trigger(button, for: .touchDown)
            trigger(button, for: .touchUpInside)
        }

        private func press(id: String, in accessory: CtrlxTerminalAccessory) throws {
            let button = try #require(accessory.views.compactMap { $0 as? UIButton }.first {
                $0.accessibilityIdentifier == id
            })
            trigger(button, for: .touchDown)
            trigger(button, for: .touchUpInside)
        }

        private func trigger(_ button: UIButton, for event: UIControl.Event) {
            // Headless UIKit xctest runs without UIApplicationMain (`UIApp == nil`),
            // where `UIControl.sendActions(for:)` skips target-action dispatch.
            // Invoke the button's registered target-action pairs directly to test the real wiring.
            var invoked = false
            for target in button.allTargets {
                for actionName in button.actions(forTarget: target, forControlEvent: event) ?? [] {
                    _ = (target as AnyObject).perform(Selector(actionName), with: button)
                    invoked = true
                }
            }
            if !invoked, event == .touchDown {
                Issue.record("No target-action registered for touchDown on button \(button.accessibilityIdentifier ?? button.title(for: .normal) ?? "<unnamed>")")
            }
        }

        private func findTerminal(in view: UIView?) -> InteractiveTerminalView? {
            guard let view else { return nil }
            if let terminal = view as? InteractiveTerminalView {
                return terminal
            }
            for subview in view.subviews {
                if let found = findTerminal(in: subview) {
                    return found
                }
            }
            return nil
        }

        private func findInputProxy(in view: UIView?) -> TerminalInputProxyView? {
            guard let view else { return nil }
            if let proxy = view as? TerminalInputProxyView {
                return proxy
            }
            for subview in view.subviews {
                if let found = findInputProxy(in: subview) {
                    return found
                }
            }
            return nil
        }

        private func waitUntil(
            timeout: Duration = .seconds(2),
            condition: () -> Bool
        ) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while ContinuousClock.now < deadline {
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            Issue.record("Timed out waiting for terminal input state condition")
        }
    }

    @MainActor
    @Observable
    private final class SharedToolbarHarness {
        var activePaneID: String
        var activeStreamToken: UUID?
        var clipboardPaste: TerminalImagePasteRequest?
        var quickActionPresentation = TerminalQuickActionPresentation()

        init(activePaneID: String, activeStreamToken: UUID? = UUID()) {
            self.activePaneID = activePaneID
            self.activeStreamToken = activeStreamToken
        }
    }

    private struct SharedToolbarHostView: View {
        @Bindable var harness: SharedToolbarHarness
        let voiceSession: TerminalVoiceInputSession
        let relayClient: ViewerRelayClient
        let settings: IOSSettings
        let shareInbox: IOSShareInbox
        let onSendKey: (TmuxKey, TerminalToolbarKeyTarget?) -> TerminalToolbarKeySendResult
        let onSwipe: (TerminalBarSwipePolicy.Direction) -> Void

        var body: some View {
            TerminalKeyboardBar(
                voiceSession: voiceSession,
                relayClient: relayClient,
                clipboardPaste: $harness.clipboardPaste,
                isEnabled: harness.activeStreamToken != nil,
                activeStreamToken: harness.activeStreamToken,
                sendKey: onSendKey,
                phraseContext: TerminalPhraseContext(
                    hostID: "host-1",
                    paneID: harness.activePaneID,
                    inputRevision: 0,
                    isConnected: true,
                    isInputAvailable: true,
                    hasBlockingForm: false
                ),
                quickActionPresentation: $harness.quickActionPresentation,
                customButtonStore: settings.customButtons,
                sendCustomButton: { _ in false }
            )
            .gesture(TerminalBarSwipeGesture(isEnabled: true, onProgress: nil, onSwipe: onSwipe))
            .environment(shareInbox)
            .environment(settings)
        }
    }
#endif
