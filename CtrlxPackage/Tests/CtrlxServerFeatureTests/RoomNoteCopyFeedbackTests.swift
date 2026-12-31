import AppKit
import Clocks
import ConcurrencyExtras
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
struct RoomNoteCopyFeedbackTests {
    @Test("Copy confirms the whole draft, restarts its timer and preserves the editor", arguments: [false, true])
    func copiedFeedback(images: Bool) async throws {
        let clock = TestClock()
        var copies: [RoomNoteContent] = []
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
                $0.continuousClock = clock
                $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copies.append($0) })
            } operation: {
                var content = RoomNoteContent(text: "Copy the complete note")
                if images {
                    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                    try content.blocks.append(.image(.init(data: #require(bitmap.representation(using: .png, properties: [:])), format: .png)))
                }
                let fixture = try Fixture(content: content)
                defer { fixture.dispose() }
                let editor = try await fixture.open()
                try #require(fixture.window.makeFirstResponder(editor))
                let bounds = editor.bounds
                let copy = try #require(Self.node("agent-note-editor-copy", in: fixture.window))
                let frame = try #require(copy as? NSAccessibilityElementProtocol).accessibilityFrame()
                #expect(Self.node("agent-note-copy-feedback", in: fixture.window) == nil)
                try Self.press(copy)
                try await Self.wait { Self.node("agent-note-copy-feedback", in: fixture.window) != nil }
                #expect(copies == [content])
                #expect(Self.value(copy) == "Copied")
                #expect(editor.bounds == bounds && fixture.window.firstResponder === editor)

                await Task.megaYield()
                await clock.advance(by: .milliseconds(1_500))
                try Self.press(copy)
                await Task.megaYield()
                #expect(copies == [content, content])
                await clock.advance(by: .milliseconds(600))
                #expect(Self.node("agent-note-copy-feedback", in: fixture.window) != nil)
                await clock.advance(by: .milliseconds(1_500))
                try await Self.wait { Self.node("agent-note-copy-feedback", in: fixture.window) == nil }
                #expect(Self.value(copy) == "")
                #expect(try #require(copy as? NSAccessibilityElementProtocol).accessibilityFrame() == frame)
                #expect(editor.bounds == bounds && fixture.window.firstResponder === editor)

                try Self.press(copy)
                try await Self.wait { Self.node("agent-note-copy-feedback", in: fixture.window) != nil }
                let present = try #require(fixture.callbacks.present)
                _ = await present(.showList)
                try await Self.wait { fixture.editor == nil }
                _ = try await fixture.open()
                #expect(Self.node("agent-note-copy-feedback", in: fixture.window) == nil)
            }
        }
    }

    @Test("Failed copy has no success receipt; copying never clears an unrelated save error", arguments: ["clipboard", "save"])
    func failureFeedback(failure: String) async throws {
        let clock = TestClock()
        var rejectCopy = failure == "clipboard"
        var copies: [RoomNoteContent] = []
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
                $0.continuousClock = clock
                $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: {
                    if rejectCopy {
                        throw RoomNotesWire.Failure("Clipboard unavailable")
                    }
                    copies.append($0)
                })
            } operation: {
                let fixture = try Fixture(content: .init(text: "Original note"), rejectsSave: failure == "save")
                defer { fixture.dispose() }
                let editor = try await fixture.open()
                if failure == "save" {
                    editor.insertText("Draft not saved", replacementRange: .init(location: 0, length: (editor.string as NSString).length))
                    let finish = try #require(fixture.callbacks.finish)
                    #expect(await finish(false) == false)
                    try await Self.wait { Self.values(fixture.window).contains("Save unavailable") }
                }
                let copy = try #require(Self.node("agent-note-editor-copy", in: fixture.window))
                try Self.press(copy)
                if failure == "clipboard" {
                    try await Self.wait { Self.values(fixture.window).contains("Clipboard unavailable") }
                    #expect(Self.node("agent-note-copy-feedback", in: fixture.window) == nil && copies.isEmpty)
                    rejectCopy = false
                    try Self.press(copy)
                }
                try await Self.wait { Self.node("agent-note-copy-feedback", in: fixture.window) != nil }
                #expect(copies.last?.plainText == (failure == "save" ? "Draft not saved" : "Original note"))
                #expect(!Self.values(fixture.window).contains("Clipboard unavailable"))
                #expect(Self.values(fixture.window).contains("Save unavailable") == (failure == "save"))
                await Task.megaYield()
                await clock.advance(by: .seconds(2))
                try await Self.wait { Self.node("agent-note-copy-feedback", in: fixture.window) == nil }
            }
        }
    }

    @MainActor
    final private class Callbacks {
        var finish: ((Bool) async -> Bool)?
        var present: (@MainActor (RoomNotesView.PresentationAction) async -> RoomNotesView.PresentationOutcome)?
    }

    @MainActor
    private struct Fixture {
        let window: NSWindow
        let noteID: UUID
        let callbacks = Callbacks()

        init(content: RoomNoteContent, rejectsSave: Bool = false) throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID()), id = UUID()
            _ = try store.apply(.saveContent(id: id, content: content, expectedContent: nil), for: scope)
            self.noteID = id
            let base = store.access(for: scope)
            let access = RoomNotesAccess(revision: base.revision) { operation in
                if rejectsSave, case .save = operation {
                    throw RoomNotesWire.Failure("Save unavailable")
                }
                return try await base.perform(operation)
            }
            self.window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 500), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let callbacks = callbacks
            window.contentView = NSHostingView(rootView: RoomNotesView(access: access, title: "Copy Fixture", newNote: false, registerClose: { callbacks.finish = $0 }, registerPresentation: { callbacks.present = $0 }, close: { }).transaction { $0.disablesAnimations = true })
            window.orderBack(nil)
        }

        var editor: AgentNoteNativeTextView? {
            func find(_ view: NSView) -> AgentNoteNativeTextView? {
                (view as? AgentNoteNativeTextView) ?? view.subviews.lazy.compactMap(find).first
            }
            return window.contentView.flatMap(find)
        }

        func open() async throws -> AgentNoteNativeTextView {
            try await RoomNoteCopyFeedbackTests.wait { RoomNoteCopyFeedbackTests.node("agent-note-open-\(noteID)", in: window) != nil }
            try RoomNoteCopyFeedbackTests.press(#require(RoomNoteCopyFeedbackTests.node("agent-note-open-\(noteID)", in: window)))
            try await RoomNoteCopyFeedbackTests.wait { editor?.isEditable == true }
            return try #require(editor)
        }

        func dispose() {
            window.contentView = nil
            window.close()
        }
    }

    private static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw RoomNotesWire.Failure("Copy feedback did not update")
    }

    private static func nodes(_ root: NSObject) -> [NSObject] {
        var queue = [root], result: [NSObject] = [], seen: Set<ObjectIdentifier> = []
        while !queue.isEmpty {
            let item = queue.removeFirst()
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            result.append(item)
            let selector = NSSelectorFromString("accessibilityChildren")
            if item.responds(to: selector) {
                queue += item.perform(selector)?.takeUnretainedValue() as? [NSObject] ?? []
            }
            queue += (item as? NSView)?.subviews ?? []
            if let window = item as? NSWindow, let content = window.contentView {
                queue.append(content)
            }
        }
        return result
    }

    private static func node(_ id: String, in root: NSObject) -> NSObject? {
        let selector = NSSelectorFromString("accessibilityIdentifier")
        return nodes(root).first { $0.responds(to: selector) && $0.perform(selector)?.takeUnretainedValue() as? String == id }
    }

    private static func value(_ object: NSObject) -> String? {
        let selector = NSSelectorFromString("accessibilityValue")
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() as? String : nil
    }

    private static func values(_ root: NSObject) -> [String] {
        nodes(root).compactMap(value)
    }

    private static func press(_ object: NSObject) throws {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        let method = try #require(object.method(for: selector))
        #expect(unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector))
    }
}
