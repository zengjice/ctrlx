#if os(macOS)
    import AppKit
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor
    struct MacKeyboardShortcutsTests {
        @Test("Defaults retain existing commands and have no duplicate assignments")
        func defaults() {
            let settings = MacKeyboardShortcuts(preferences: .inMemory())
            let bindings = MacShortcutAction.allCases.compactMap { settings.binding(for: $0) }
            #expect(bindings.count == MacShortcutAction.allCases.count)
            for action in MacShortcutAction.allCases {
                #expect(settings.conflict(for: action.defaultBinding, excluding: action) == nil)
                #expect(action.defaultBinding.shortcut != nil)
            }
            #expect(settings.binding(for: .newTerminal) == MacKeyBinding("t"))
            #expect(settings.binding(for: .newTab) == MacKeyBinding("t", modifiers: [.command, .shift]))
            #expect(settings.binding(for: .fork) == MacKeyBinding("f"))
            #expect(settings.binding(for: .newAgentNote) == MacKeyBinding("n"))
            #expect(settings.binding(for: .showAgentNotes) == MacKeyBinding("j"))
            #expect(settings.binding(for: .newRoom) == MacKeyBinding("n", modifiers: [.command, .shift]))
            #expect(settings.binding(for: .findInFiles) == MacKeyBinding("f", modifiers: [.command, .shift]))
            #expect(settings.binding(for: .voiceInput) == MacKeyBinding("m", modifiers: [.command, .shift]))
            #expect(settings.binding(for: .showWorkflows) == MacKeyBinding("w", modifiers: [.command, .shift]))
            #expect(settings.binding(for: .showStatusBar) == MacKeyBinding("/"))
            #expect(MacShortcutAction.tabActions.count == 9)
        }

        @Test("Custom bindings, disabled actions and resets survive reloading preferences")
        func persistence() throws {
            let preferences = PreferencesService.inMemory()
            let settings = MacKeyboardShortcuts(preferences: preferences)
            let custom = MacKeyBinding("y", modifiers: [.command, .option])
            try settings.set(custom, for: .newTerminal)
            try settings.set(nil, for: .fork)
            let loaded = MacKeyboardShortcuts(preferences: preferences)
            #expect(loaded.binding(for: .newTerminal) == custom)
            #expect(loaded.binding(for: .fork) == nil)
            #expect(loaded.isCustomized(.fork))
            try loaded.set(MacShortcutAction.newTerminal.defaultBinding, for: .newTerminal)
            #expect(!loaded.isCustomized(.newTerminal))
            try loaded.resetAll()
            let reset = MacKeyboardShortcuts(preferences: preferences)
            #expect(reset.binding(for: .fork) == MacShortcutAction.fork.defaultBinding)
            #expect(!reset.isCustomized(.fork))
        }

        @Test
        func roomShortcutsReadLegacyOverrides() throws {
            let preferences = PreferencesService.inMemory()
            try preferences.setData(JSONSerialization.data(withJSONObject: [
                "newSession": ["binding": ["key": "j", "modifiers": NSEvent.ModifierFlags.command.rawValue]],
            ]), "macKeyboardShortcuts.v1")
            let settings = MacKeyboardShortcuts(preferences: preferences)
            #expect(settings.binding(for: .newRoom) == MacKeyBinding("j"))
            #expect(settings.isCustomized(.newRoom))
            #expect(settings.binding(for: .showAgentNotes) == nil)
        }

        @Test("Saved custom shortcuts and the Orbie global shortcut take precedence over new defaults")
        func defaultConflictsWithCustomBindings() throws {
            let preferences = PreferencesService.inMemory()
            try preferences.setData(JSONSerialization.data(withJSONObject: [
                "newTerminal": ["binding": ["key": "n", "modifiers": NSEvent.ModifierFlags.command.rawValue]],
                "newSession": [:],
            ]), "macKeyboardShortcuts.v1")
            let settings = MacKeyboardShortcuts(preferences: preferences)
            #expect(settings.binding(for: .newTerminal) == MacKeyBinding("n"))
            #expect(settings.binding(for: .newAgentNote) == nil)
            try settings.resetAll()
            settings.globalBinding = MacKeyBinding("j")
            #expect(settings.binding(for: .showAgentNotes) == nil)
            settings.globalBinding = nil
            #expect(settings.binding(for: .showAgentNotes) == MacKeyBinding("j"))
        }

        @Test("The new picker shortcut preserves existing custom and global assignments")
        func newTabDefaultConflict() throws {
            let preferences = PreferencesService.inMemory()
            let binding = MacShortcutAction.newTab.defaultBinding
            try preferences.setData(JSONSerialization.data(withJSONObject: [
                "newTerminal": ["binding": ["key": binding.key, "modifiers": binding.modifiers]],
            ]), "macKeyboardShortcuts.v1")
            let settings = MacKeyboardShortcuts(preferences: preferences)
            #expect(settings.binding(for: .newTerminal) == binding)
            #expect(settings.binding(for: .newTab) == nil)
            try settings.resetAll()
            settings.globalBinding = binding
            #expect(settings.binding(for: .newTab) == nil)
            settings.globalBinding = nil
            #expect(settings.binding(for: .newTab) == binding)
        }

        @Test("Conflicts and standard editing shortcuts are rejected without replacing the old value")
        func conflicts() throws {
            let settings = MacKeyboardShortcuts(preferences: .inMemory())
            for binding in [MacKeyBinding("f"), MacKeyBinding("c"), MacKeyBinding("k", modifiers: .control)] {
                #expect(throws: ShortcutError.self) { try settings.set(binding, for: .newTerminal) }
                #expect(settings.binding(for: .newTerminal) == MacShortcutAction.newTerminal.defaultBinding)
            }
            try settings.set(nil, for: .newTerminal)
            try settings.set(MacKeyBinding("t"), for: .fork)
            #expect(settings.binding(for: .fork) == MacKeyBinding("t"))
            #expect(throws: ShortcutError.self) { try settings.set(MacShortcutAction.newTerminal.defaultBinding, for: .newTerminal) }
            #expect(settings.binding(for: .newTerminal) == nil)
        }

        @Test("Retired full-conversation bindings do not reserve shortcuts in the unified Orbie window")
        func retiredFullConversationBinding() throws {
            let preferences = PreferencesService.inMemory()
            try preferences.setData(JSONSerialization.data(withJSONObject: [
                "orbieFullConversation": ["binding": ["key": "j", "modifiers": NSEvent.ModifierFlags.command.rawValue]],
            ]), "macKeyboardShortcuts.v1")
            let settings = MacKeyboardShortcuts(preferences: preferences)
            #expect(!MacShortcutAction.allCases.contains { $0.rawValue == "orbieFullConversation" })
            #expect(settings.conflict(for: MacKeyBinding("g")) == nil)
            #expect(settings.binding(for: .orbieActions) == MacKeyBinding("k"))
            try settings.set(MacKeyBinding("g"), for: .orbieActions)
            let loaded = MacKeyboardShortcuts(preferences: preferences)
            #expect(loaded.binding(for: .orbieActions) == MacKeyBinding("g"))
            #expect(loaded.help("Conversation options", for: .orbieActions) == "Conversation options (⌘G)")
        }

        @Test("Shifted symbols use one canonical combination for menus, capture and conflict checks")
        func shiftedSymbols() throws {
            let plus = try event("+", modifiers: [.command, .shift])
            #expect(MacKeyBinding.capture(plus) == MacShortcutAction.increaseFont.defaultBinding)
            let settings = MacKeyboardShortcuts(preferences: .inMemory())
            #expect(try settings.conflict(for: #require(MacKeyBinding.capture(plus))) != nil)
            #expect(MacKeyBinding("+", modifiers: [.command, .shift]).label == "⌘+")
            #expect(MacKeyBinding("n", modifiers: [.command, .shift]).label == "⇧⌘N")
        }

        @Test("Browser matching updates immediately and stops recognizing removed or cleared bindings")
        func browserBindingChanges() throws {
            let settings = MacKeyboardShortcuts(preferences: .inMemory())
            let original = try event("l")
            let replacement = try event("y", modifiers: [.command, .option])
            #expect(BrowserKeyboardShortcut.matching(original, settings: settings) == .focusAddress)
            try settings.set(MacKeyBinding("y", modifiers: [.command, .option]), for: .browserAddress)
            #expect(BrowserKeyboardShortcut.matching(original, settings: settings) == nil)
            #expect(BrowserKeyboardShortcut.matching(replacement, settings: settings) == .focusAddress)
            settings.isRecording = true
            #expect(BrowserKeyboardShortcut.matching(replacement, settings: settings) == nil)
            settings.isRecording = false
            try settings.set(nil, for: .browserAddress)
            #expect(BrowserKeyboardShortcut.matching(replacement, settings: settings) == nil)
        }

        private func event(_ key: String, modifiers: NSEvent.ModifierFlags = .command) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 16))
        }
    }
#endif
