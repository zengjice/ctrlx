@testable import CtrlxCore
import AppKit
import CtrlxCommon
import CtrlxEncryption
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor @Suite(.serialized)
struct KeyboardShortcutRecorderTests {
    @Test("The unified Settings page records a real binding and preserves it after reopening settings", arguments: [MacShortcutAction.newTerminal, .newTab])
    func settingsPage(action: MacShortcutAction) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            let coordinator = AppCoordinator()
            let settings = coordinator.settings
            settings.selectedSettingsTab = .keyboardShortcuts
            let host = NSHostingView(rootView: SettingsView().environment(settings).environment(coordinator))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 900, height: 650), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            var button: KeyboardShortcutRecorder.Recorder?
            for _ in 0..<100 where button == nil {
                button = recorders(in: host).first { $0.valueLabel == action.defaultBinding.label }
                if button == nil {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            let recorder = try #require(button)
            recorder.record()
            try recorder.keyDown(with: event("y", code: 16, modifiers: [.command, .option]))
            let expected = MacKeyBinding("y", modifiers: [.command, .option])
            #expect(settings.keyboardShortcuts.binding(for: action) == expected)
            #expect(AppSettings().keyboardShortcuts.binding(for: action) == expected)
            #expect(!settings.keyboardShortcuts.isRecording)
            for _ in 0..<100 where recorder.title != expected.label {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(recorder.title == expected.label)
            if let path = ProcessInfo.processInfo.environment["CTRLX_SHORTCUTS_UI_SNAPSHOT"] {
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
    }

    private func recorders(in view: NSView) -> [KeyboardShortcutRecorder.Recorder] {
        (view as? KeyboardShortcutRecorder.Recorder).map { [$0] } ?? view.subviews.flatMap { recorders(in: $0) }
    }

    @Test("Recording consumes key equivalents; Escape cancels, Delete clears and focus loss stops recording")
    func recorder() throws {
        _ = NSApplication.shared
        let button = KeyboardShortcutRecorder.Recorder()
        var states: [Bool] = []
        var values: [String?] = []
        button.valueLabel = "⌘T"
        button.recordingChanged = { states.append($0) }
        button.captured = { values.append($0?.charactersIgnoringModifiers) }
        button.record()
        #expect(try button.performKeyEquivalent(with: event("y", code: 16)))
        #expect(values.count == 1 && values[0] == "y")
        #expect(states == [true, false])
        button.record()
        try button.keyDown(with: event("\u{1b}", code: 53, modifiers: []))
        #expect(values.count == 1)
        button.record()
        try button.keyDown(with: event("\u{7f}", code: 51, modifiers: []))
        #expect(values.count == 2 && values[1] == nil)
        button.record()
        _ = button.resignFirstResponder()
        #expect(!button.recording && states.last == false)
    }

    @Test("Closing or deactivating a cached settings window ends shortcut recording")
    func windowLifetime() async {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 500, height: 200), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let button = KeyboardShortcutRecorder.Recorder()
        window.contentView = button
        var paused = false
        button.recordingChanged = { paused = $0 }
        defer { button.stop()
            window.close()
        }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            button.record()
            #expect(paused)
            NotificationCenter.default.post(name: name, object: window)
            for _ in 0..<100 {
                await Task.yield()
            }
            #expect(!paused && !button.recording)
        }
    }

    @Test("Mounted native buttons follow shared configuration changes in two windows")
    func liveMenuBindings() async throws {
        _ = NSApplication.shared
        let settings = MacKeyboardShortcuts(preferences: .inMemory())
        var invoked = 0
        let windows = (0..<2).map { _ in
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 500, height: 200), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: Button("New Terminal") { invoked += 1 }.macKeyboardShortcut(.newTerminal, settings: settings))
            window.orderBack(nil)
            return window
        }
        defer { for window in windows {
            window.close()
        } }
        try await settle()
        #expect(try windows[0].performKeyEquivalent(with: event("t", code: 17)))
        #expect(invoked == 1)
        try settings.set(MacKeyBinding("y", modifiers: [.command, .option]), for: .newTerminal)
        try await settle()
        #expect(try !windows[0].performKeyEquivalent(with: event("t", code: 17)))
        for window in windows {
            #expect(try window.performKeyEquivalent(with: event("y", code: 16, modifiers: [.command, .option])))
        }
        #expect(invoked == 3)
        try settings.set(nil, for: .newTerminal)
        try await settle()
        #expect(try !windows[1].performKeyEquivalent(with: event("y", code: 16, modifiers: [.command, .option])))
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(50))
    }

    private func event(_ key: String, code: UInt16, modifiers: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
    }
}
