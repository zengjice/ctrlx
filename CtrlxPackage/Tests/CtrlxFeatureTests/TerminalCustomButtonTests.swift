import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxFeature

@MainActor
@Suite("iOS device-local custom terminal buttons")
struct TerminalCustomButtonTests {
    @Test("Names, IDs, actions and order survive recreation; deletion only removes its own ID")
    func persistence() throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let store = TerminalCustomButtonStore()
            #expect(store.buttons.isEmpty)
            try store.add(name: "  Continue  ", action: .text("继续 👩‍💻"))
            try store.add(name: "Stop", action: .key(.ctrlC))
            // Independent buttons can deliberately have the same name.
            try store.add(name: "Stop", action: .key(.escape))
            try store.add(name: "Draft", action: .text("继续", sendReturn: false))
            let saved = store.buttons
            #expect(saved.map(\.name) == ["Continue", "Stop", "Stop", "Draft"])
            #expect(Set(saved.map(\.id)).count == 4)
            #expect(TerminalCustomButtonStore().buttons == saved)
            try store.remove(saved[1].id)
            #expect(TerminalCustomButtonStore().buttons == [saved[0], saved[2], saved[3]])
            try store.remove(saved[1].id)
            #expect(store.buttons == [saved[0], saved[2], saved[3]])
        }
    }

    @Test("Text defaults to auto send; disabling it enters only literal text and preserves spaces")
    func literalText() {
        for text in ["  echo 'hello world' ", "继续 👩‍💻", "$(whoami)", "/model", " "] {
            #expect(TerminalCustomButton.Action.text(text).keys == [.text(text), .delay(200), .enter])
            #expect(TerminalCustomButton.Action.text(text, sendReturn: false).keys == [.text(text)])
            #expect(TerminalCustomButton.Action.text(text, sendReturn: true).keys == [.text(text), .delay(200), .enter])
        }
    }

    @Test("Previously saved buttons retain their send setting when the default changes")
    func existingSendPreferences() throws {
        let saved = Data("""
        [
          {"id":"00000000-0000-0000-0000-000000000001","name":"Draft","action":{"text":{"_0":"draft","sendReturn":false}}},
          {"id":"00000000-0000-0000-0000-000000000002","name":"Send","action":{"text":{"_0":"send","sendReturn":true}}}
        ]
        """.utf8)
        let preferences = PreferencesService.inMemory()
        preferences.setData(saved, TerminalCustomButtonStore.storageKey)
        try withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            let store = TerminalCustomButtonStore()
            #expect(store.loadError == nil)
            #expect(store.buttons.map(\.action.keys) == [[.text("draft")], [.text("send"), .delay(200), .enter]])
            #expect(preferences.data(TerminalCustomButtonStore.storageKey) == saved)
            let original = store.buttons
            try store.add(name: "New", action: .text("new"))
            let restored = TerminalCustomButtonStore()
            #expect(Array(restored.buttons.prefix(2)) == original)
            #expect(restored.buttons.last?.action.keys == [.text("new"), .delay(200), .enter])
        }
    }

    @Test("All special keys use existing tmux key operations and survive persistence")
    func specialKeys() throws {
        let expected: [TmuxKey] = [
            .tab, .backtab, .escape, .enter, .space, .home, .end, .pageUp, .pageDown,
            .up, .down, .left, .right, .backspace, .delete,
            .ctrl("c"), .ctrl("d"), .ctrl("z"), .ctrl("l"), .ctrl("a"), .ctrl("e"), .ctrl("u"), .ctrl("k"), .ctrl("w"),
        ]
        #expect(TerminalCustomButton.Key.allCases.map(\.tmuxKey) == expected)
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let store = TerminalCustomButtonStore()
            for key in TerminalCustomButton.Key.allCases {
                try store.add(name: key.title, action: .key(key))
            }
            #expect(store.buttons.map(\.action.keys) == expected.map { [$0] })
            #expect(TerminalCustomButtonStore().buttons == store.buttons)
        }
    }

    @Test("Empty names or payloads and hidden terminal controls cannot be saved")
    func invalidInput() throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let store = TerminalCustomButtonStore()
            try store.add(name: "Test", action: .key(.tab))
            let saved = store.buttons
            for name in ["", "   ", "a\nb", "a\rb", "a\tb", "a\u{1B}b", "a\u{2028}b", "a\u{85}b"] {
                #expect(throws: (any Error).self) { try store.add(name: name, action: .key(.tab)) }
                #expect(store.buttons == saved)
            }
            for text in ["", "a\nb", "a\rb", "a\tb", "a\u{1B}b", "a\u{7F}b", "a\u{85}b", "a\u{2028}b"] {
                #expect(throws: (any Error).self) { try store.add(name: "Test", action: .text(text)) }
                #expect(store.buttons == saved)
            }
            #expect(TerminalCustomButtonStore().buttons == saved)
        }
    }

    @Test("Unreadable or invalid saved data is reported without being overwritten")
    func corruptStorage() throws {
        let button = TerminalCustomButton(name: "Test", action: .key(.tab))
        for data in try [
            Data("broken".utf8),
            JSONEncoder().encode([button, button]),
            JSONEncoder().encode([TerminalCustomButton(name: "\n", action: .key(.tab))]),
            JSONEncoder().encode([TerminalCustomButton(name: "Test", action: .text("a\nb"))]),
        ] {
            let preferences = PreferencesService.inMemory()
            preferences.setData(data, TerminalCustomButtonStore.storageKey)
            withDependencies {
                $0[PreferencesService.self] = preferences
            } operation: {
                let store = TerminalCustomButtonStore()
                #expect(store.buttons.isEmpty)
                #expect(store.loadError != nil)
                #expect(throws: (any Error).self) { try store.add(name: "New", action: .key(.tab)) }
                #expect(preferences.data(TerminalCustomButtonStore.storageKey) == data)
            }
        }
    }

    @Test("Custom buttons are separate from the optionally synchronized phrase library")
    func separateLibrary() throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let phrases = QuickPhraseStore()
            let buttons = TerminalCustomButtonStore()
            try phrases.add("继续")
            try buttons.add(name: "Tab", action: .key(.tab))
            try buttons.remove(#require(buttons.buttons.first).id)
            #expect(QuickPhraseStore().phrases == phrases.phrases)
            #expect(TerminalCustomButtonStore().buttons.isEmpty)
        }
    }

    private func context(
        host: String = "host",
        pane: String? = "%1",
        revision: UInt64 = 0,
        connected: Bool = true,
        ready: Bool = true,
        editor: Bool = false,
        form: Bool = false
    ) -> TerminalPhraseContext {
        TerminalPhraseContext(
            hostID: host,
            paneID: pane,
            inputRevision: revision,
            isConnected: connected,
            isInputAvailable: ready,
            hasExternalEditor: editor,
            hasBlockingForm: form
        )
    }

    @Test("Both send modes share the same target and readiness checks", arguments: [false, true])
    func sendGuards(sendReturn: Bool) {
        let button = TerminalCustomButton(name: "Continue", action: .text("继续", sendReturn: sendReturn))
        let request = TerminalCustomButtonRequest(button: button, context: context())
        #expect(request.isValid(in: context(), savedButtons: [button]))
        for invalid in [
            context(host: "other"),
            context(pane: "%2"),
            context(revision: 1),
            context(pane: nil),
            context(connected: false),
            context(ready: false),
            context(editor: true),
            context(form: true),
        ] {
            #expect(!request.isValid(in: invalid, savedButtons: [button]))
            let blocked = TerminalCustomButtonRequest(button: button, context: invalid)
            #expect(!blocked.isValid(in: context(), savedButtons: [button]))
        }
        #expect(!request.isValid(in: context(), savedButtons: []))
        #expect(!request.isValid(in: context(), savedButtons: [TerminalCustomButton(name: button.name, action: button.action)]))
        #expect(!request.isValid(in: context(), savedButtons: [TerminalCustomButton(id: button.id, name: button.name, action: .key(.enter))]))
    }

    @Test("Editing a custom button preserves UUID, order, action mode, and send preference")
    func updatePreservesIdentityAndOrder() throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let store = TerminalCustomButtonStore()
            try store.add(name: "First", action: .key(.tab))
            try store.add(name: "Second", action: .text("draft", sendReturn: false))
            try store.add(name: "Third", action: .key(.escape))
            let originalIDs = store.buttons.map(\.id)

            try store.update(
                id: originalIDs[1],
                name: "  Updated Second  ",
                action: .text("updated", sendReturn: true)
            )
            #expect(store.buttons.map(\.id) == originalIDs)
            #expect(store.buttons[1].name == "Updated Second")
            #expect(store.buttons[1].action == .text("updated", sendReturn: true))
            #expect(TerminalCustomButtonStore().buttons == store.buttons)

            // Invalid edit must fail without mutating the saved list.
            let snapshot = store.buttons
            #expect(throws: (any Error).self) {
                try store.update(id: originalIDs[1], name: "   ", action: .key(.enter))
            }
            #expect(store.buttons == snapshot)
        }
    }

    @Test("Multi-window stores reload authoritative data before writing or sending, preventing overwrites and stale commands")
    func multiWindowInterleavedEditsAndStaleSendRejection() throws {
        let sharedPreferences = PreferencesService.inMemory()
        try withDependencies {
            $0[PreferencesService.self] = sharedPreferences
        } operation: {
            let windowA = TerminalCustomButtonStore()
            let windowB = TerminalCustomButtonStore()
            try windowA.add(name: "Build", action: .text("swift build"))
            let button = try #require(windowA.buttons.first)
            let staleRequestFromWindowB = TerminalCustomButtonRequest(button: button, context: context())

            // Window A edits button 1; Window B adds button 2 without overwriting A's edit.
            try windowA.update(id: button.id, name: "Build Release", action: .text("swift build -c release"))
            try windowB.add(name: "Test", action: .key(.ctrlC))

            let latest = windowB.currentButtons()
            #expect(latest.count == 2)
            #expect(latest[0].name == "Build Release")
            #expect(latest[0].action == .text("swift build -c release"))
            #expect(latest[1].name == "Test")

            // Stale command request captured before Window A's edit must be rejected.
            #expect(!staleRequestFromWindowB.isValid(in: context(), savedButtons: windowB.currentButtons()))

            // Window A deletes button 1; Window B trying to update it must fail and never revive it.
            try windowA.remove(button.id)
            #expect(throws: TerminalCustomButton.ValidationError.self) {
                try windowB.update(id: button.id, name: "Revived", action: .text("echo nope"))
            }
            #expect(windowB.currentButtons().map(\.name) == ["Test"])
        }
    }

    @Test("Concurrent edits to the same custom button reject stale overwrite while preserving latest command")
    func concurrentSameButtonEditRejectsStaleDraft() throws {
        let sharedPreferences = PreferencesService.inMemory()
        try withDependencies {
            $0[PreferencesService.self] = sharedPreferences
        } operation: {
            let windowA = TerminalCustomButtonStore()
            let windowB = TerminalCustomButtonStore()
            try windowA.add(name: "Deploy", action: .text("deploy --dry-run", sendReturn: true))
            let original = try #require(windowA.buttons.first)
            _ = windowB.currentButtons()

            // Window A edits the command and disables auto-send first.
            try windowA.update(
                id: original.id,
                expected: original,
                name: "Deploy",
                action: .text("deploy --staging", sendReturn: false)
            )

            // Window B still holds the pre-edit snapshot and tries to rename with the old command.
            #expect(throws: TerminalCustomButton.ValidationError.buttonModifiedExternally) {
                try windowB.update(
                    id: original.id,
                    expected: original,
                    name: "Deploy Staging",
                    action: original.action
                )
            }

            // Authoritative storage keeps Window A's newer command and auto-send preference.
            let latest = try #require(windowB.currentButtons().first)
            #expect(latest.id == original.id)
            #expect(latest.name == "Deploy")
            #expect(latest.action == .text("deploy --staging", sendReturn: false))
        }
    }
}
