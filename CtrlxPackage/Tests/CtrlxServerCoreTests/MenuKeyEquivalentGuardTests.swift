#if os(macOS)
    @testable import CtrlxCore
    import AppKit
    import Testing
    @testable import CtrlxServerCore

    @MainActor
    @Suite("Menu key equivalent guard", .serialized)
    struct MenuKeyEquivalentGuardTests {
        final private class ActionRecorder: NSObject {
            let name: String
            let onInvoke: @MainActor (String) -> Void

            init(_ name: String, onInvoke: @escaping @MainActor (String) -> Void) {
                self.name = name
                self.onInvoke = onInvoke
            }

            @objc
            @MainActor
            func invoke(_: Any?) {
                onInvoke(name)
            }
        }

        final private class SubclassedMenu: NSMenu {
            var superCalls = 0

            override func performKeyEquivalent(with event: NSEvent) -> Bool {
                superCalls += 1
                return super.performKeyEquivalent(with: event)
            }
        }

        final private class KeyDownRecordingTextView: NSTextView {
            var receivedKeyCodes: [UInt16] = []

            override func keyDown(with event: NSEvent) {
                receivedKeyCodes.append(event.keyCode)
            }
        }

        private static func makeKeyEvent(
            characters: String,
            charactersIgnoringModifiers: String,
            modifiers: NSEvent.ModifierFlags = [],
            keyCode: UInt16 = 0,
            windowNumber: Int = 0
        ) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: charactersIgnoringModifiers,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        @Test("Ignores keyDown events with empty charactersIgnoringModifiers and preserves real shortcuts")
        func predicateClassification() throws {
            for modifiers in [NSEvent.ModifierFlags(), .shift, .capsLock, .function, .command] {
                let empty = try Self.makeKeyEvent(characters: "", charactersIgnoringModifiers: "", modifiers: modifiers)
                #expect(MenuKeyEquivalentGuard.shouldIgnoreKeyEquivalent(empty))
            }

            let emptyIgnoringMods = try Self.makeKeyEvent(characters: "a", charactersIgnoringModifiers: "")
            #expect(MenuKeyEquivalentGuard.shouldIgnoreKeyEquivalent(emptyIgnoringMods))

            let deadKey = try Self.makeKeyEvent(characters: "", charactersIgnoringModifiers: "e", modifiers: [.command, .option])
            #expect(!MenuKeyEquivalentGuard.shouldIgnoreKeyEquivalent(deadKey))

            let letterShortcut = try Self.makeKeyEvent(characters: "t", charactersIgnoringModifiers: "t", modifiers: .command)
            #expect(!MenuKeyEquivalentGuard.shouldIgnoreKeyEquivalent(letterShortcut))

            let arrowChar = try String(#require(UnicodeScalar(NSLeftArrowFunctionKey)))
            let arrowShortcut = try Self.makeKeyEvent(
                characters: arrowChar,
                charactersIgnoringModifiers: arrowChar,
                modifiers: [.command, .option],
                keyCode: 123
            )
            #expect(!MenuKeyEquivalentGuard.shouldIgnoreKeyEquivalent(arrowShortcut))

            let spaceShortcut = try Self.makeKeyEvent(characters: " ", charactersIgnoringModifiers: " ", modifiers: [.command, .control])
            #expect(!MenuKeyEquivalentGuard.shouldIgnoreKeyEquivalent(spaceShortcut))

            let mouse = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
            #expect(!MenuKeyEquivalentGuard.shouldIgnoreKeyEquivalent(mouse))

            let flags = try #require(NSEvent.keyEvent(
                with: .flagsChanged,
                location: .zero,
                modifierFlags: .shift,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: 56
            ))
            #expect(!MenuKeyEquivalentGuard.shouldIgnoreKeyEquivalent(flags))
        }

        @Test("Installed guard blocks empty keyDown matching without breaking shortcuts or subclasses")
        func menuKeyEquivalentDispatch() throws {
            _ = NSApplication.shared
            MenuKeyEquivalentGuard.install()
            // Reinstalling must remain a safe no-op.
            MenuKeyEquivalentGuard.install()

            var fired: [String] = []
            var recorders: [ActionRecorder] = []

            func makeItem(
                title: String,
                keyEquivalent: String,
                modifiers: NSEvent.ModifierFlags
            ) -> NSMenuItem {
                let recorder = ActionRecorder(title) { fired.append($0) }
                recorders.append(recorder)
                let item = NSMenuItem(title: title, action: #selector(ActionRecorder.invoke(_:)), keyEquivalent: keyEquivalent)
                item.target = recorder
                item.keyEquivalentModifierMask = modifiers
                return item
            }

            let mainMenu = NSMenu(title: "MainMenu")
            let appMenuItem = NSMenuItem(title: "CtrlX", action: nil, keyEquivalent: "")
            let appMenu = NSMenu(title: "CtrlX")
            appMenu.autoenablesItems = false
            appMenu.addItem(makeItem(title: "About CtrlX", keyEquivalent: "", modifiers: []))
            appMenu.addItem(makeItem(title: "Check for Updates...", keyEquivalent: "", modifiers: []))
            appMenu.addItem(makeItem(title: "Command-Masked Empty", keyEquivalent: "", modifiers: .command))
            appMenu.addItem(makeItem(title: "Settings…", keyEquivalent: ",", modifiers: .command))
            appMenuItem.submenu = appMenu
            mainMenu.addItem(appMenuItem)

            let fileMenuItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
            let fileMenu = NSMenu(title: "File")
            fileMenu.autoenablesItems = false
            fileMenu.addItem(makeItem(title: "New Terminal", keyEquivalent: "t", modifiers: .command))
            let leftArrow = try String(#require(UnicodeScalar(NSLeftArrowFunctionKey)))
            fileMenu.addItem(makeItem(title: "Previous Tab", keyEquivalent: leftArrow, modifiers: [.command, .option]))
            fileMenu.addItem(makeItem(title: "Dead Key Shortcut", keyEquivalent: "e", modifiers: [.command, .option]))
            fileMenuItem.submenu = fileMenu
            mainMenu.addItem(fileMenuItem)

            for (chars, cim, mods) in [
                ("", "", NSEvent.ModifierFlags()),
                ("", "", .shift),
                ("", "", .capsLock),
                ("", "", .function),
                ("", "", .command),
                ("a", "", []),
            ] {
                let event = try Self.makeKeyEvent(characters: chars, charactersIgnoringModifiers: cim, modifiers: mods)
                #expect(!mainMenu.performKeyEquivalent(with: event))
            }
            #expect(fired.isEmpty)

            #expect(try mainMenu.performKeyEquivalent(with: Self.makeKeyEvent(characters: ",", charactersIgnoringModifiers: ",", modifiers: .command)))
            #expect(try mainMenu.performKeyEquivalent(with: Self.makeKeyEvent(characters: "t", charactersIgnoringModifiers: "t", modifiers: .command)))
            #expect(try mainMenu.performKeyEquivalent(with: Self.makeKeyEvent(characters: leftArrow, charactersIgnoringModifiers: leftArrow, modifiers: [.command, .option], keyCode: 123)))
            #expect(try mainMenu.performKeyEquivalent(with: Self.makeKeyEvent(characters: "", charactersIgnoringModifiers: "e", modifiers: [.command, .option], keyCode: 14)))
            #expect(fired == ["Settings…", "New Terminal", "Previous Tab", "Dead Key Shortcut"])

            let mouse = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
            #expect(!mainMenu.performKeyEquivalent(with: mouse))

            let subclassed = SubclassedMenu(title: "Sub")
            subclassed.autoenablesItems = false
            subclassed.addItem(makeItem(title: "No Shortcut", keyEquivalent: "", modifiers: []))
            let emptyEvent = try Self.makeKeyEvent(characters: "", charactersIgnoringModifiers: "")
            #expect(!subclassed.performKeyEquivalent(with: emptyEvent))
            #expect(subclassed.superCalls == 1)
            #expect(!fired.contains("No Shortcut"))
            withExtendedLifetime(recorders) { }
        }

        @Test("App and window event routing preserve focused text input without firing About")
        func sendEventPreservesFocusedTextViewInput() throws {
            let app = NSApplication.shared
            MenuKeyEquivalentGuard.install()

            let previousMenu = app.mainMenu
            var fired: [String] = []
            let recorder = ActionRecorder("About CtrlX") { fired.append($0) }

            let mainMenu = NSMenu(title: "MainMenu")
            let appMenuItem = NSMenuItem(title: "CtrlX", action: nil, keyEquivalent: "")
            let appMenu = NSMenu(title: "CtrlX")
            appMenu.autoenablesItems = false
            let aboutItem = NSMenuItem(title: "About CtrlX", action: #selector(ActionRecorder.invoke(_:)), keyEquivalent: "")
            aboutItem.target = recorder
            aboutItem.keyEquivalentModifierMask = []
            appMenu.addItem(aboutItem)
            appMenuItem.submenu = appMenu
            mainMenu.addItem(appMenuItem)
            app.mainMenu = mainMenu

            let window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 300, height: 200),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let textView = KeyDownRecordingTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
            window.contentView?.addSubview(textView)
            window.orderBack(nil)
            window.makeFirstResponder(textView)
            defer {
                window.close()
                app.mainMenu = previousMenu
            }
            #expect(window.windowNumber > 0)

            let fnKeyDown = try Self.makeKeyEvent(
                characters: "",
                charactersIgnoringModifiers: "",
                modifiers: .function,
                keyCode: 63,
                windowNumber: window.windowNumber
            )
            app.sendEvent(fnKeyDown)
            #expect(fired.isEmpty)

            // In headless unit tests NSApp is inactive (keyWindow == nil), so also
            // dispatch directly to the window to exercise NSWindow -> firstResponder
            // and NSWindow.keyDown -> routeKeyEquivalent -> mainMenu.
            window.sendEvent(fnKeyDown)
            #expect(fired.isEmpty)
            #expect(textView.receivedKeyCodes == [63])

            window.makeFirstResponder(window)
            let bareEmptyKeyDown = try Self.makeKeyEvent(
                characters: "",
                charactersIgnoringModifiers: "",
                modifiers: [],
                keyCode: 102,
                windowNumber: window.windowNumber
            )
            window.sendEvent(bareEmptyKeyDown)

            #expect(fired.isEmpty)
            withExtendedLifetime(recorder) { }
        }
    }
#endif
