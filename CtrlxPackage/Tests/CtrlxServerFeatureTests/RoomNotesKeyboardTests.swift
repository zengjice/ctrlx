import AppKit
import CtrlxNetworking
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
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

    @Test("Opening a note from a scrolled Mac list and returning preserves the list scroll position")
    func openingAndExitingNotePreservesListScrollPosition() async throws {
        var copied: RoomNoteContent?
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
        } operation: {
            let f = Fixture()
            defer { f.dispose() }
            var noteIDs: [UUID] = []
            for index in 0..<24 {
                let id = try #require(try f.store.save("Scrollable Note \(index)\nLine 2 for height\nLine 3", for: f.scope))
                noteIDs.append(id)
            }
            let panel = try await f.open(newNote: false)
            try await Self.wait { Self.node("agent-notes-active-list", in: panel) != nil }
            try await Task.sleep(for: .milliseconds(80))
            panel.contentView?.layoutSubtreeIfNeeded()

            let scrollView = try #require(Self.scrollView(panel.contentView))
            let documentHeight = try #require(scrollView.documentView?.bounds.height)
            let visibleHeight = scrollView.contentView.bounds.height
            #expect(documentHeight > visibleHeight + 300)

            let targetY = min(320, documentHeight - visibleHeight - 20)
            #expect(targetY > 150)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            try await Task.sleep(for: .milliseconds(80))
            let beforeY = scrollView.contentView.bounds.origin.y
            #expect(abs(beforeY - targetY) < 2)

            let openedID = try #require(noteIDs.dropLast(10).last)
            try await Self.wait { Self.node("agent-note-open-\(openedID)", in: panel) != nil }
            try Self.press("agent-note-open-\(openedID)", in: panel)
            try await Self.wait { Self.editor(panel.contentView)?.isEditable == true }

            // Hidden list must not expose accessibility controls, intercept hit-testing, or scroll while editing.
            #expect(Self.node("agent-notes-active-list", in: panel) == nil)
            #expect(Self.node("agent-note-open-\(openedID)", in: panel) == nil)
            let contentBounds = try #require(panel.contentView?.bounds)
            for point in [
                NSPoint(x: contentBounds.midX, y: contentBounds.midY),
                NSPoint(x: contentBounds.midX, y: 24),
            ] {
                let hit = panel.contentView?.hitTest(point)
                #expect(hit !== scrollView && hit?.isDescendant(of: scrollView) != true)
            }
            if
                let cgEvent = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -120, wheel2: 0, wheel3: 0),
                let wheelEvent = NSEvent(cgEvent: cgEvent) {
                scrollView.scrollWheel(with: wheelEvent)
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(abs(scrollView.contentView.bounds.origin.y - beforeY) < 2)

            try Self.press("agent-note-back", in: panel)
            try await Self.wait { Self.editor(panel.contentView) == nil && Self.node("agent-notes-active-list", in: panel) != nil }
            try await Task.sleep(for: .milliseconds(80))
            panel.contentView?.layoutSubtreeIfNeeded()

            let restoredScrollView = try #require(Self.scrollView(panel.contentView))
            let afterY = restoredScrollView.contentView.bounds.origin.y
            #expect(abs(afterY - beforeY) < 2, "Expected scroll Y ~\(beforeY), got \(afterY)")

            // Returning restores list keyboard focus so shortcuts copy the selected note immediately.
            try Self.command("c", code: 8, in: panel)
            try await Self.wait { copied != nil }
            #expect(copied?.plainText.contains("Scrollable Note 13") == true)
        }
    }

    @Test("Editing, discarding, deleting, and reopening from editor keep Mac list scroll position")
    func siblingEditorExitsPreserveListScrollPosition() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let f = Fixture()
            defer {
                if let sheet = f.controller.window?.attachedSheet {
                    f.controller.window?.endSheet(sheet)
                }
                f.dispose()
            }
            var noteIDs: [UUID] = []
            for index in 0..<24 {
                let id = try #require(try f.store.save("Sibling Note \(index)\nLine 2\nLine 3", for: f.scope))
                noteIDs.append(id)
            }
            let panel = try await f.open(newNote: false)
            try await Self.wait { Self.node("agent-notes-active-list", in: panel) != nil }
            try await Task.sleep(for: .milliseconds(80))
            panel.contentView?.layoutSubtreeIfNeeded()

            let scrollView = try #require(Self.scrollView(panel.contentView))
            let documentHeight = try #require(scrollView.documentView?.bounds.height)
            let visibleHeight = scrollView.contentView.bounds.height
            let targetY = min(320, documentHeight - visibleHeight - 20)
            #expect(targetY > 150)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            try await Task.sleep(for: .milliseconds(80))
            let savedY = scrollView.contentView.bounds.origin.y
            #expect(abs(savedY - targetY) < 2)

            // 1. Edit note (moves it to index 0 on save) and exit via Cmd+J: keep scroll position instead of jumping to top.
            let editedID = try #require(noteIDs.dropLast(10).last)
            try await Self.wait { Self.node("agent-note-open-\(editedID)", in: panel) != nil }
            try Self.press("agent-note-open-\(editedID)", in: panel)
            try await Self.wait { Self.editor(panel.contentView)?.isEditable == true }
            let editor = try #require(Self.editor(panel.contentView))
            editor.insertText("Edited bottom note", replacementRange: .init(location: 0, length: (editor.string as NSString).length))
            try Self.command("j", code: 38, in: panel)
            try await Self.wait { Self.editor(panel.contentView) == nil && f.store.notes(for: f.scope).first?.id == editedID }
            try await Task.sleep(for: .milliseconds(80))
            #expect(abs((Self.scrollView(panel.contentView)?.contentView.bounds.origin.y ?? -1) - savedY) < 2)

            // 2. New Note -> type draft -> Discard: keep scroll position.
            try Self.press("agent-note-header-new", in: panel)
            try await Self.wait { Self.editor(panel.contentView)?.isEditable == true }
            let draftEditor = try #require(Self.editor(panel.contentView))
            draftEditor.insertText("Temporary scratch", replacementRange: .init(location: 0, length: 0))
            try await Self.wait { Self.node("agent-note-editor-discard", in: panel) != nil }
            try Self.press("agent-note-editor-discard", in: panel)
            try await Self.wait { Self.editor(panel.contentView) == nil }
            try await Task.sleep(for: .milliseconds(80))
            #expect(abs((Self.scrollView(panel.contentView)?.contentView.bounds.origin.y ?? -1) - savedY) < 2)

            // 3. Open note -> Delete -> return to list: keep scroll position.
            let deletedID = try #require(noteIDs.dropLast(11).last)
            try await Self.wait { Self.node("agent-note-open-\(deletedID)", in: panel) != nil }
            try Self.press("agent-note-open-\(deletedID)", in: panel)
            try await Self.wait { Self.editor(panel.contentView)?.isEditable == true }
            try Self.press("agent-note-editor-delete", in: panel)
            try await Self.wait { panel.attachedSheet != nil }
            let deleteRoot = try #require(panel.attachedSheet?.contentView)
            try #require(Self.button(deleteRoot, title: "Delete")).performClick(nil)
            try await Self.wait { Self.editor(panel.contentView) == nil && !f.store.notes(for: f.scope).contains(where: { $0.id == deletedID }) }
            try await Task.sleep(for: .milliseconds(80))
            #expect(abs((Self.scrollView(panel.contentView)?.contentView.bounds.origin.y ?? -1) - savedY) < 2)

            // 4. Open note -> hide panel while editing -> reopen in list mode: keep scroll position.
            let reopenedID = try #require(noteIDs.dropLast(12).last)
            try await Self.wait { Self.node("agent-note-open-\(reopenedID)", in: panel) != nil }
            try Self.press("agent-note-open-\(reopenedID)", in: panel)
            try await Self.wait { Self.editor(panel.contentView)?.isEditable == true }
            try Self.command("w", code: 13, in: panel)
            try await Self.wait { !panel.isVisible }
            _ = try await f.open(newNote: false)
            try await Self.wait { Self.editor(panel.contentView) == nil && panel.isVisible }
            try await Self.wait { abs((Self.scrollView(panel.contentView)?.contentView.bounds.origin.y ?? -1) - savedY) < 2 }
        }
    }

    @Test("Filter switching resets scroll between Active and Done, Done preserves its own scroll, and arrow navigation still scrolls")
    func filterSwitchingAndKeyboardScrollWorkWithPreservedScroll() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let f = Fixture()
            defer { f.dispose() }
            var activeIDs: [UUID] = []
            var doneIDs: [UUID] = []
            for index in 0..<24 {
                let activeID = try #require(try f.store.save("Active Card \(index)\nLine 2\nLine 3", for: f.scope))
                activeIDs.append(activeID)
                let doneID = try #require(try f.store.save("Done Card \(index)\nLine 2\nLine 3", for: f.scope))
                _ = try f.store.apply(.setCompleted(id: doneID, completed: true), for: f.scope)
                doneIDs.append(doneID)
            }

            // Direct New Note with warm cache must not eagerly mount the hidden list scroll view.
            let directPanel = try await f.open(newNote: true)
            try await Self.wait { Self.editor(directPanel.contentView)?.isEditable == true }
            #expect(Self.scrollView(directPanel.contentView) == nil)

            // Back to Active list starts at top, and Down Arrow navigation still scrolls down.
            try Self.press("agent-note-back", in: directPanel)
            try await Self.wait { Self.editor(directPanel.contentView) == nil && Self.node("agent-notes-active-list", in: directPanel) != nil }
            try await Task.sleep(for: .milliseconds(80))
            let activeScroll = try #require(Self.scrollView(directPanel.contentView))
            #expect(activeScroll.contentView.bounds.origin.y < 2)

            for _ in 0..<6 {
                try Self.key("\u{f701}", code: 125, in: directPanel)
                try await Task.sleep(for: .milliseconds(40))
            }
            try await Self.wait { (Self.scrollView(directPanel.contentView)?.contentView.bounds.origin.y ?? 0) > 50 }

            // Switching to Done resets to top instead of inheriting Active's offset.
            try Self.press("agent-notes-done-list", in: directPanel)
            try await Self.wait { Self.values(directPanel).contains("Done Notes") }
            try await Task.sleep(for: .milliseconds(80))
            let doneScroll = try #require(Self.scrollView(directPanel.contentView))
            #expect(doneScroll.contentView.bounds.origin.y < 2)

            // Scrolling Done, opening a Done note (or cancelling New Note), and returning keeps Done's scroll offset.
            let doneDocHeight = try #require(doneScroll.documentView?.bounds.height)
            let doneVisibleHeight = doneScroll.contentView.bounds.height
            let doneTargetY = min(300, doneDocHeight - doneVisibleHeight - 20)
            #expect(doneTargetY > 120)
            doneScroll.contentView.scroll(to: NSPoint(x: 0, y: doneTargetY))
            doneScroll.reflectScrolledClipView(doneScroll.contentView)
            try await Task.sleep(for: .milliseconds(80))
            let savedDoneY = doneScroll.contentView.bounds.origin.y
            #expect(abs(savedDoneY - doneTargetY) < 2)

            let openedDoneID = try #require(doneIDs.dropLast(10).last)
            try await Self.wait { Self.node("agent-note-open-\(openedDoneID)", in: directPanel) != nil }
            try Self.press("agent-note-open-\(openedDoneID)", in: directPanel)
            try await Self.wait { Self.editor(directPanel.contentView)?.isEditable == true }
            try Self.press("agent-note-back", in: directPanel)
            try await Self.wait { Self.editor(directPanel.contentView) == nil && Self.values(directPanel).contains("Done Notes") }
            try await Task.sleep(for: .milliseconds(80))
            #expect(abs((Self.scrollView(directPanel.contentView)?.contentView.bounds.origin.y ?? -1) - savedDoneY) < 2)

            // Opening + New Note from scrolled Done and backing out without saving also keeps Done's scroll offset.
            try Self.press("agent-note-header-new", in: directPanel)
            try await Self.wait { Self.editor(directPanel.contentView)?.isEditable == true }
            try Self.press("agent-note-back", in: directPanel)
            try await Self.wait { Self.editor(directPanel.contentView) == nil && Self.values(directPanel).contains("Done Notes") }
            try await Task.sleep(for: .milliseconds(80))
            #expect(abs((Self.scrollView(directPanel.contentView)?.contentView.bounds.origin.y ?? -1) - savedDoneY) < 2)
        }
    }

    @Test("Cancelling a blank or discarded new note in single-filter Rooms preserves scroll position and keyboard selection", arguments: [false, true])
    func cancellingNewNotePreservesSelectionAndScrollInSingleFilterRooms(doneOnly: Bool) async throws {
        var copied: RoomNoteContent?
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
        } operation: {
            let f = Fixture()
            defer { f.dispose() }
            for index in 0..<24 {
                let id = try #require(try f.store.save("Single Filter Note \(index)\nLine 2\nLine 3", for: f.scope))
                if doneOnly {
                    _ = try f.store.apply(.setCompleted(id: id, completed: true), for: f.scope)
                }
            }
            let firstNoteText = try #require(f.store.notes(for: f.scope).first?.text)

            let panel = try await f.open(newNote: false)
            if doneOnly {
                // Done-only Rooms auto-open New Note once; backing out enters Done Notes at top.
                try await Self.wait { Self.editor(panel.contentView)?.isEditable == true }
                try Self.press("agent-note-back", in: panel)
                try await Self.wait { Self.editor(panel.contentView) == nil && Self.values(panel).contains("Done Notes") }
            } else {
                try await Self.wait { Self.node("agent-notes-active-list", in: panel) != nil }
            }
            try await Task.sleep(for: .milliseconds(80))

            for _ in 0..<6 {
                try Self.key("\u{f701}", code: 125, in: panel)
                try await Task.sleep(for: .milliseconds(40))
            }
            try await Self.wait { (Self.scrollView(panel.contentView)?.contentView.bounds.origin.y ?? 0) > 50 }
            // Wait for the 0.15s keyboard scroll animation to settle before capturing the baseline offset.
            var lastY = try #require(Self.scrollView(panel.contentView)?.contentView.bounds.origin.y)
            for _ in 0..<10 {
                try await Task.sleep(for: .milliseconds(60))
                let currentY = try #require(Self.scrollView(panel.contentView)?.contentView.bounds.origin.y)
                if abs(currentY - lastY) < 0.5 {
                    lastY = currentY
                    break
                }
                lastY = currentY
            }
            let beforeY = lastY

            copied = nil
            try Self.command("c", code: 8, in: panel)
            try await Self.wait { copied != nil }
            let selectedBefore = try #require(copied?.plainText)
            #expect(selectedBefore != firstNoteText)

            // Cmd+N -> blank -> Cmd+J must preserve both scroll offset and the deep keyboard selection.
            try Self.command("n", code: 45, in: panel)
            try await Self.wait { Self.editor(panel.contentView)?.isEditable == true }
            try Self.command("j", code: 38, in: panel)
            try await Self.wait { Self.editor(panel.contentView) == nil }
            try await Task.sleep(for: .milliseconds(80))

            let afterBlankY = try #require(Self.scrollView(panel.contentView)?.contentView.bounds.origin.y)
            #expect(abs(afterBlankY - beforeY) < 2, "Expected scroll Y ~\(beforeY), got \(afterBlankY)")
            copied = nil
            try Self.command("c", code: 8, in: panel)
            try await Self.wait { copied != nil }
            #expect(copied?.plainText == selectedBefore)

            // Cmd+N -> unsaved draft -> Discard must likewise preserve scroll offset and selection.
            try Self.command("n", code: 45, in: panel)
            try await Self.wait { Self.editor(panel.contentView)?.isEditable == true }
            let draftEditor = try #require(Self.editor(panel.contentView))
            draftEditor.insertText("Unsaved scratch", replacementRange: .init(location: 0, length: 0))
            try await Self.wait { Self.node("agent-note-editor-discard", in: panel) != nil }
            try Self.press("agent-note-editor-discard", in: panel)
            try await Self.wait { Self.editor(panel.contentView) == nil }
            try await Task.sleep(for: .milliseconds(80))

            let afterDiscardY = try #require(Self.scrollView(panel.contentView)?.contentView.bounds.origin.y)
            #expect(abs(afterDiscardY - beforeY) < 2, "Expected scroll Y ~\(beforeY), got \(afterDiscardY)")
            copied = nil
            try Self.command("c", code: 8, in: panel)
            try await Self.wait { copied != nil }
            #expect(copied?.plainText == selectedBefore)

            // Subsequent Down Arrow navigation continues from the deep card instead of jumping back to top.
            try Self.key("\u{f701}", code: 125, in: panel)
            try await Task.sleep(for: .milliseconds(80))
            let afterArrowY = try #require(Self.scrollView(panel.contentView)?.contentView.bounds.origin.y)
            #expect(afterArrowY >= beforeY - 2)
            copied = nil
            try Self.command("c", code: 8, in: panel)
            try await Self.wait { copied != nil }
            #expect(copied?.plainText != firstNoteText && copied?.plainText != selectedBefore)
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

    @Test("A delayed cross-room save does not steal focus after switching away, but still opens when panel stays focused", arguments: [false, true])
    func delayedCrossRoomSaveRespectsPostSaveFocus(keepPanelFocused: Bool) async throws {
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
            let panelA = try #require(try await f.open(newNote: true, access: access) as? Fixture.Panel)
            try await Self.wait { Self.editor(panelA.contentView)?.isEditable == true }
            let draftText = keepPanelFocused ? "Focused cross-room draft" : "Backgrounded cross-room draft"
            try #require(Self.editor(panelA.contentView)).insertText(draftText, replacementRange: .init(location: 0, length: 0))

            let otherScope = RoomNoteScope(hostID: nil, roomID: UUID())
            let transition = Task {
                await f.controller.show(
                    scope: otherScope,
                    access: f.store.access(for: otherScope),
                    title: "Other Room",
                    newNote: true,
                    shortcuts: f.shortcuts
                )
            }
            try await Self.wait { saving }
            f.parent.fixtureKey = false
            panelA.fixtureKey = keepPanelFocused
            gate.continuation.yield()
            await transition.value

            #expect(f.store.notes(for: f.scope).map(\.text) == [draftText])
            if keepPanelFocused {
                let panelB = try #require(f.controller.window as? Fixture.Panel)
                #expect(panelB !== panelA)
                #expect(panelB.presentations == 1)
            } else {
                #expect(f.controller.window == nil)
            }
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

    private static func scrollView(_ view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        if let scroll = view as? NSScrollView, !(scroll.documentView is AgentNoteNativeTextView) {
            return scroll
        }
        return view.subviews.lazy.compactMap { scrollView($0) }.first
    }

    private static func press(_ id: String, in window: NSWindow) throws {
        let control = try #require(node(id, in: window))
        let selector = NSSelectorFromString("accessibilityPerformPress")
        let method = try #require(control.method(for: selector))
        #expect(unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(control, selector))
    }

    private static func button(_ view: NSView?, title: String) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.title == title {
            return button
        }
        return view.subviews.lazy.compactMap { button($0, title: title) }.first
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
