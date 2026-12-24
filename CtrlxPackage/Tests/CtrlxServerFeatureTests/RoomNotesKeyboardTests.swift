import AppKit
import CtrlxNetworking
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxServerFeature

@MainActor @Suite(.serialized)
struct RoomNotesKeyboardTests {
    @Test("New and saved notes keep the same toolbar layout and copy unsaved drafts")
    func consistentEditorToolbar() async throws {
        var copied: RoomNoteContent?
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.continuousClock = ContinuousClock()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
        } operation: {
            let f = Fixture()
            defer { f.dispose() }
            let panel = try await f.open(newNote: true)
            try await Self.wait { Self.editor(panel.contentView)?.isEditable == true }
            let editor = try #require(Self.editor(panel.contentView))
            let identifiers = ["agent-note-add-images", "agent-note-editor-done", "agent-note-editor-copy", "agent-note-editor-delete", "agent-note-editor-save"]
            let controls = try identifiers.map { try #require(Self.node($0, in: panel)) }
            #expect(!Self.enabled(controls[2]) && !Self.enabled(controls[3]))
            editor.insertText("An unsaved draft", replacementRange: .init(location: 0, length: 0))
            try await Self.wait { Self.enabled(controls[1]) && Self.enabled(controls[2]) }
            let before = try controls.map { try #require($0 as? NSAccessibilityElementProtocol).accessibilityFrame() }
            #expect(zip(before, before.dropFirst()).allSatisfy { $0.maxX <= $1.minX })
            let selector = NSSelectorFromString("accessibilityPerformPress")
            let method = try #require(controls[2].method(for: selector))
            #expect(unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(controls[2], selector))
            try await Self.wait { copied?.plainText == "An unsaved draft" }
            #expect(f.store.notes(for: f.scope).isEmpty && panel.firstResponder === editor)
            try Self.command("s", code: 1, in: panel)
            try await Self.wait { f.store.notes(for: f.scope).count == 1 && Self.enabled(Self.node("agent-note-editor-delete", in: panel)) }
            let after = try identifiers.map { try #require(Self.node($0, in: panel) as? NSAccessibilityElementProtocol).accessibilityFrame() }
            #expect(zip(before, after).allSatisfy { abs($0.minX - $1.minX) < 1 && abs($0.midY - $1.midY) < 1 })
            #expect(Self.editor(panel.contentView) === editor && panel.isVisible)
        }
    }

    @Test("Moving a Notes panel keeps it above its parent and preserves its position across modes and reopening")
    func movablePanelKeepsPositionAndStacking() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let f = Fixture()
            defer { f.dispose() }
            let panel = try await f.open(newNote: true)
            try await Self.wait { Self.editor(panel.contentView)?.isEditable == true }
            #expect(panel.isMovable && panel.parent === f.parent)
            let parentFrame = f.parent.frame
            let level = panel.level
            let origin = NSPoint(x: panel.frame.minX + 45, y: panel.frame.minY - 30)
            panel.setFrameOrigin(origin)
            await f.controller.show(scope: f.scope, access: f.store.access(for: f.scope), title: "Fixture", newNote: false)
            try await Self.wait { Self.editor(panel.contentView) == nil }
            #expect(panel.frame.origin == origin && f.parent.frame == parentFrame)
            #expect(panel.parent === f.parent && f.parent.childWindows?.contains(panel) == true && panel.level == level)
            try Self.command("j", code: 38, in: panel)
            try await Self.wait { !panel.isVisible }
            await f.controller.show(scope: f.scope, access: f.store.access(for: f.scope), title: "Fixture", newNote: true)
            #expect(f.controller.window === panel && panel.frame.origin == origin)
            #expect(panel.parent === f.parent && panel.isVisible && panel.level == level)
        }
    }

    @Test("Long notes scroll to the last line and remain editable in the bounded Mac panel", arguments: [false, true])
    func longNoteScrolling(existing: Bool) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let f = Fixture()
            defer { f.dispose() }
            let content = (0..<400).map { "Line \($0): a long Room note must remain scrollable and editable." }.joined(separator: "\n")
            if existing {
                _ = try f.store.save(content, for: f.scope)
            }
            let panel = try await f.open(newNote: !existing)
            if existing {
                let id = try #require(f.store.notes(for: f.scope).first).id
                try await Self.wait { Self.node("agent-note-open-\(id)", in: panel) != nil }
                try Self.key("\r", code: 36, in: panel)
            }
            try await Self.wait { Self.editor(panel.contentView)?.isEditable == true }
            let editor = try #require(Self.editor(panel.contentView))
            if !existing {
                editor.insertText(content, replacementRange: .init(location: 0, length: 0))
            }
            try await Task.sleep(for: .milliseconds(100))
            panel.contentView?.layoutSubtreeIfNeeded()
            let scroll = try #require(editor.enclosingScrollView)
            let container = try #require(editor.textContainer)
            editor.layoutManager?.ensureLayout(for: container)
            #expect(scroll.contentView.bounds.height > 50)
            #expect(scroll.frame.height < (panel.contentView?.bounds.height ?? 0))
            #expect(editor.bounds.height > scroll.contentView.bounds.height * 5)
            let end = NSRange(location: (editor.string as NSString).length, length: 0)
            editor.setSelectedRange(end)
            editor.scrollRangeToVisible(end)
            #expect(editor.visibleRect.minY > 0)
            editor.insertText("\nEdited at the bottom", replacementRange: end)
            try Self.command("s", code: 1, in: panel)
            try await Self.wait { f.store.notes(for: f.scope).first?.text.hasSuffix("Edited at the bottom") == true && editor.isEditable }
            #expect(Self.editor(panel.contentView) === editor && panel.isVisible)
        }
    }

    @Test("Native shortcuts copy image notes, save in place, create continuously and toggle the retained panel")
    func keyboardFlow() async throws {
        var copied: RoomNoteContent?
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
        } operation: {
            let f = Fixture()
            defer { f.dispose() }
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let image = try RoomNoteImage(data: #require(bitmap.representation(using: .png, properties: [:])), format: .png)
            let content = RoomNoteContent(blocks: [.text("An image note"), .image(image)])
            let id = UUID()
            _ = try f.store.apply(.saveContent(id: id, content: content, expectedContent: nil), for: f.scope)
            let panel = try await f.open(newNote: false)
            try await Self.wait { Self.node("agent-note-open-\(id)", in: panel) != nil }
            try Self.command("c", code: 8, in: panel)
            try await Self.wait { copied != nil }
            #expect(copied == content)
            #expect(Self.editor(panel.contentView) == nil)

            try Self.key("\r", code: 36, in: panel)
            try await Self.wait { Self.editor(panel.contentView) != nil }
            let firstEditor = try #require(Self.editor(panel.contentView))
            firstEditor.insertText("Saved without closing", replacementRange: .init(location: 0, length: (firstEditor.string as NSString).length))
            try Self.command("s", code: 1, in: panel)
            try await Self.wait { f.store.notes(for: f.scope).first?.text == "Saved without closing" && firstEditor.isEditable }
            #expect(panel.isVisible && Self.editor(panel.contentView) === firstEditor)

            try Self.command("n", code: 45, in: panel)
            try await Self.wait { Self.editor(panel.contentView).map { $0 !== firstEditor && $0.string.isEmpty && $0.isEditable } == true }
            let secondEditor = try #require(Self.editor(panel.contentView))
            secondEditor.insertText("Second thought", replacementRange: .init(location: 0, length: 0))
            try Self.command("j", code: 38, in: panel)
            try await Self.wait { Self.editor(panel.contentView) == nil && f.store.notes(for: f.scope).count == 2 }
            #expect(panel.isVisible)
            try Self.command("j", code: 38, in: panel)
            try await Self.wait { !panel.isVisible }
            #expect(f.parent.firstResponder === f.originalResponder)
            f.parent.fixtureKey = false
            await f.controller.show(scope: f.scope, access: f.store.access(for: f.scope), title: "Background Room", newNote: true, shortcuts: f.shortcuts)
            #expect(!panel.isVisible)
            f.parent.fixtureKey = true
            let reopened = try await f.open(newNote: false)
            #expect(reopened === panel)
            try await Self.wait { Self.values(panel).contains("Room Notes") }
            #expect(Self.editor(panel.contentView) == nil)
        }
    }

    @Test("Failed saves preserve the editor through Save, New, Show Notes and Close shortcuts")
    func failedSave() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let f = Fixture()
            defer { f.dispose() }
            var fail = true
            var attempts = 0
            let source = f.store.access(for: f.scope)
            let access = RoomNotesAccess(revision: source.revision) { operation in
                if case .save = operation {
                    attempts += 1
                    if fail {
                        throw RoomNotesWire.Failure("Fixture Host unavailable")
                    }
                }
                return try await source.perform(operation)
            }
            let panel = try await f.open(newNote: true, access: access)
            try await Self.wait { Self.editor(panel.contentView)?.isEditable == true }
            let text = try #require(Self.editor(panel.contentView))
            text.insertText("Keep this draft", replacementRange: .init(location: 0, length: 0))
            for (index, value) in [("s", UInt16(1)), ("n", 45), ("j", 38), ("w", 13)].enumerated() {
                try Self.command(value.0, code: value.1, in: panel)
                try await Self.wait { attempts == index + 1 && Self.editor(panel.contentView)?.isEditable == true }
                #expect(panel.isVisible && Self.editor(panel.contentView) === text)
                #expect(text.string == "Keep this draft")
            }
            fail = false
            try Self.command("\r", code: 36, in: panel)
            try await Self.wait { !panel.isVisible }
            #expect(f.store.notes(for: f.scope).map(\.text) == ["Keep this draft"])
        }
    }

    @Test("Hiding and reopening the same Room keeps the Done filter, page and selected card")
    func listPosition() async throws {
        var copied: RoomNoteContent?
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
        } operation: {
            let f = Fixture()
            defer { f.dispose() }
            for index in 0..<16 {
                let id = try #require(try f.store.save("Done \(index)", for: f.scope))
                _ = try f.store.apply(.setCompleted(id: id, completed: true), for: f.scope)
            }
            _ = try f.store.save("Active", for: f.scope)
            let panel = try await f.open(newNote: false)
            try await Self.wait { Self.node("agent-notes-done-list", in: panel) != nil }
            let button = try #require(Self.node("agent-notes-done-list", in: panel))
            let selector = NSSelectorFromString("accessibilityPerformPress")
            let method = try #require(button.method(for: selector))
            #expect(unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(button, selector))
            try await Self.wait { Self.values(panel).contains("Done Notes") }
            for _ in 0..<9 {
                try Self.key("\u{f703}", code: 124, in: panel)
                try await Task.sleep(for: .milliseconds(30))
            }
            try Self.command("c", code: 8, in: panel)
            try await Self.wait { copied != nil }
            let before = copied
            #expect(before?.plainText.hasPrefix("Done ") == true)
            try Self.command("j", code: 38, in: panel)
            try await Self.wait { !panel.isVisible }
            let inserted = try #require(try f.store.save("Done from another device", for: f.scope))
            _ = try f.store.apply(.setCompleted(id: inserted, completed: true), for: f.scope)
            _ = try await f.open(newNote: false)
            try await Self.wait { Self.values(panel).contains("17 done notes") }
            copied = nil
            try Self.command("c", code: 8, in: panel)
            try await Self.wait { copied != nil }
            #expect(copied == before)
        }
    }

    @Test("Identical Room IDs on different Hosts cannot reuse the same panel or draft")
    func hostScope() async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let f = Fixture()
            defer { f.dispose() }
            let first = try await f.open(newNote: true)
            try await Self.wait { Self.editor(first.contentView)?.isEditable == true }
            try #require(Self.editor(first.contentView)).insertText("First Host", replacementRange: .init(location: 0, length: 0))
            let other = RoomNoteScope(hostID: "other-host", roomID: f.scope.roomID)
            f.parent.makeKeyAndOrderFront(nil)
            await f.controller.show(scope: other, access: f.store.access(for: other), title: "Other Host", newNote: true, shortcuts: f.shortcuts)
            let second = try #require(f.controller.window)
            try await Self.wait { Self.editor(second.contentView) != nil }
            #expect(second !== first)
            #expect(Self.editor(second.contentView)?.string.isEmpty == true)
            #expect(f.store.notes(for: f.scope).map(\.text) == ["First Host"])
            #expect(f.store.notes(for: other).isEmpty)
        }
    }

    @Test("A delayed save cannot bring the notes panel over another foreground window")
    func delayedSaveKeepsForegroundWindow() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let f = Fixture()
            defer { f.dispose() }
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            var saving = false
            let source = f.store.access(for: f.scope)
            let access = RoomNotesAccess(revision: source.revision) { operation in
                if case .save = operation {
                    saving = true
                    for await _ in gate.stream {
                        break
                    }
                }
                return try await source.perform(operation)
            }
            let panel = try #require(try await f.open(newNote: true, access: access) as? Fixture.Panel)
            try await Self.wait { Self.editor(panel.contentView)?.isEditable == true }
            try #require(Self.editor(panel.contentView)).insertText("Save before switching", replacementRange: .init(location: 0, length: 0))
            let presentations = panel.presentations
            let transition = Task { await f.controller.show(scope: f.scope, access: access, title: "Fixture", newNote: true, shortcuts: f.shortcuts) }
            try await Self.wait { saving }
            f.parent.fixtureKey = false
            panel.fixtureKey = false
            gate.continuation.yield()
            await transition.value
            #expect(panel.presentations == presentations)
            #expect(f.store.notes(for: f.scope).map(\.text) == ["Save before switching"])
        }
    }

    @MainActor
    final private class Fixture {
        final class Window: NSWindow {
            var fixtureKey = true
            override var isKeyWindow: Bool {
                fixtureKey
            }
        }

        final class Panel: NSPanel {
            var fixtureKey = true
            var presentations = 0
            override var isKeyWindow: Bool {
                isVisible && fixtureKey
            }

            override var canBecomeKey: Bool {
                true
            }

            override var canBecomeMain: Bool {
                false
            }

            override func makeKeyAndOrderFront(_ sender: Any?) {
                presentations += 1
                super.makeKeyAndOrderFront(sender)
            }
        }

        let controller = AgentNotesPanelController(makePanel: { frame in
            Panel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        })
        let store = AgentNotesStore()
        let scope = RoomNoteScope(hostID: nil, roomID: UUID())
        let shortcuts = MacKeyboardShortcuts(preferences: .inMemory())
        let parent: Window
        let originalResponder = NSTextView()

        init() {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            self.parent = Window(contentRect: .init(x: -10_000, y: -10_000, width: 800, height: 600), styleMask: .titled, backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            parent.contentView = originalResponder
            parent.makeKeyAndOrderFront(nil)
            parent.makeFirstResponder(originalResponder)
            controller.attach(to: parent)
        }

        func open(newNote: Bool, access: RoomNotesAccess? = nil) async throws -> NSPanel {
            parent.makeKeyAndOrderFront(nil)
            try await RoomNotesKeyboardTests.wait { parent.isKeyWindow }
            await controller.show(scope: scope, access: access ?? store.access(for: scope), title: "Keyboard Fixture", newNote: newNote, shortcuts: shortcuts)
            let panel = try #require(controller.window)
            // Keyboard fixtures must not acquire hover selection from the real pointer.
            panel.setFrameOrigin(.init(x: -10_000, y: -10_000))
            try await RoomNotesKeyboardTests.wait { panel.isKeyWindow }
            return panel
        }

        func dispose() {
            controller.window?.contentView = nil
            controller.window?.close()
            parent.close()
        }
    }

    private static func wait(sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () -> Bool) async throws {
        for _ in 0..<150 {
            if predicate() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(predicate(), sourceLocation: sourceLocation)
    }

    private static func editor(_ view: NSView?) -> AgentNoteNativeTextView? {
        guard let view else { return nil }
        return (view as? AgentNoteNativeTextView) ?? view.subviews.lazy.compactMap { editor($0) }.first
    }

    private static func command(_ key: String, code: UInt16, in window: NSWindow) throws {
        let event = try event(key, code: code, modifiers: .command, in: window)
        #expect(window.performKeyEquivalent(with: event), "Shortcut \(key) was not handled by the notes panel")
    }

    private static func key(_ key: String, code: UInt16, in window: NSWindow) throws {
        try window.sendEvent(event(key, code: code, modifiers: [], in: window))
    }

    private static func event(_ key: String, code: UInt16, modifiers: NSEvent.ModifierFlags, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
    }

    private static func attribute(_ name: String, _ object: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }

    private static func enabled(_ object: NSObject?) -> Bool {
        let selector = NSSelectorFromString("isAccessibilityEnabled")
        guard let object, let method = object.method(for: selector) else { return false }
        return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
    }

    private static func nodes(_ object: NSObject) -> [NSObject] {
        let children = (attribute("accessibilityChildren", object) as? [NSObject] ?? []) + ((object as? NSView)?.subviews ?? [])
        return [object] + children.flatMap(nodes)
    }

    private static func values(_ window: NSWindow) -> [String] {
        guard let view = window.contentView else { return [] }
        return nodes(view).flatMap { object in [attribute("accessibilityLabel", object), attribute("accessibilityValue", object)].compactMap { $0 as? String } }
    }

    private static func node(_ id: String, in window: NSWindow) -> NSObject? {
        guard let view = window.contentView else { return nil }
        return nodes(view).first { attribute("accessibilityIdentifier", $0) as? String == id }
    }
}
