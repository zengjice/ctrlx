import AppKit
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct RoomNoteCompletionTests {
    @Test("Completion preserves text/images, survives reloads and merges with later edits", arguments: [false, true])
    func persistence(images: Bool) async throws {
        let preferences = PreferencesService.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = preferences
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore(), room = UUID(), id = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            var content = RoomNoteContent(text: "Keep this note")
            if images {
                let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
                content.blocks.append(.image(.init(data: bytes, format: .png)))
            }
            _ = try store.apply(.saveContent(id: id, content: content, expectedContent: nil), for: scope)
            _ = try store.save("Neighbor", for: scope)
            let order = store.notes(for: scope).map(\.id)
            let access = RoomNotesAccess.remote(roomID: room, revision: { store.revision }) { request in
                try store.handle(request, senderID: "viewer")
            }
            let done = try await access.perform(.setCompleted(id: id, completed: true))
            #expect(done.map(\.id) == order)
            let note = try #require(done.first { $0.id == id })
            #expect(note.isCompleted && note.content == content)
            #expect(AgentNotesStore().notes(for: scope) == done)
            let archive = try #require(preferences.data(AgentNotesStore.storageKey))
            #expect(try (JSONSerialization.jsonObject(with: archive) as? [String: Any])?["version"] as? Int == 4)
            let revision = store.revision
            #expect(try await access.perform(.setCompleted(id: id, completed: true)) == done)
            #expect(store.revision == revision)
            let edited = images ? RoomNoteContent(blocks: content.blocks + [.text(" edited elsewhere")]) : RoomNoteContent(text: content.plainText + " edited elsewhere")
            _ = try store.apply(.saveContent(id: id, content: edited, expectedContent: content), for: scope)
            #expect(store.notes(for: scope).first { $0.id == id }?.isCompleted == true)
            let restored = try await access.perform(.setCompleted(id: id, completed: false))
            #expect(restored.first { $0.id == id }?.content == edited)
            #expect(restored.allSatisfy { !$0.isCompleted })
            #expect(AgentNotesStore().notes(for: scope) == restored)
            #expect(throws: AgentNotesStore.NoteError.self) { try store.apply(.setCompleted(id: UUID(), completed: true), for: scope) }
        }
    }

    @Test("Existing notes decode as active and old Hosts receive no completion commands")
    func compatibility() async throws {
        let old = RoomNote(id: UUID(), text: "Existing", createdAt: .distantPast, updatedAt: .distantPast)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        object.removeValue(forKey: "completedAt")
        let decoded = try JSONDecoder().decode(RoomNote.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(!decoded.isCompleted && decoded.content == old.content)
        var sent = false
        let access = RoomNotesAccess.remote(roomID: UUID(), revision: { nil }, supportsCompletion: { false }) { _ in
            sent = true
            return .acknowledged
        }
        do {
            _ = try await access.perform(.setCompleted(id: old.id, completed: true))
            Issue.record("An old Host must not receive a completion command")
        } catch { #expect(error.localizedDescription.contains("Update")) }
        #expect(!sent)
        let summary = ManageRoomNotes(roomID: UUID(), operation: .setCompleted(id: old.id, completed: true)).commandType.diagnosticDescription
        #expect(summary.hasPrefix("manageRoomNotes.setCompleted roomID="))
    }

    @Test("Card/editor Done retains the note, updates the bucket and restores without opening accidentally", arguments: ["card", "editor", "failure"])
    func nativeControls(entry: String) async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let id = try #require(try store.save("A note to finish", for: scope))
                var operations: [ManageRoomNotes.Operation] = []
                let access = RoomNotesAccess(revision: { store.revision }) { operation in
                    operations.append(operation)
                    if entry == "failure", case .setCompleted = operation {
                        throw RoomNotesWire.Failure("Host disconnected")
                    }
                    return try store.apply(operation, for: scope)
                }
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 480), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: RoomNotesView(access: access, title: "Fixture Room", newNote: false, close: { }).environment(\.colorScheme, .light).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }
                _ = try await waitFor("agent-note-done-\(id)", in: window)
                if entry == "card", let path = ProcessInfo.processInfo.environment["CTRLX_ROOM_NOTES_DONE_PREVIEW"] {
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let data = try #require(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: URL(fileURLWithPath: path))
                }
                if entry == "editor" {
                    try await press("agent-note-open-\(id)", in: window)
                    let editor = try await waitFor("agent-note-editor", in: window)
                    func textView(in view: NSView) -> AgentNoteNativeTextView? {
                        (view as? AgentNoteNativeTextView) ?? view.subviews.lazy.compactMap { textView(in: $0) }.first
                    }
                    _ = editor
                    let text = try #require(textView(in: host))
                    text.insertText("Edited before Done", replacementRange: .init(location: 0, length: (text.string as NSString).length))
                    await Task.megaYield()
                    try await press("agent-note-editor-done", in: window)
                } else {
                    try await press("agent-note-done-\(id)", in: window)
                }
                for _ in 0..<100 where !operations.contains(where: {
                    if case .setCompleted = $0 {
                        return true
                    }
                    return false
                }) {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(!operations.contains(where: {
                    if case .delete = $0 {
                        return true
                    }
                    return false
                }))
                if entry == "failure" {
                    #expect(store.notes(for: scope).count == 1 && !store.notes(for: scope)[0].isCompleted)
                    _ = try await waitFor("agent-note-open-\(id)", in: window)
                    return
                }
                let done = try #require(store.notes(for: scope).first)
                #expect(store.notes(for: scope).count == 1 && done.isCompleted)
                #expect(done.text == (entry == "editor" ? "Edited before Done" : "A note to finish"))
                let bucket = try await waitFor("agent-notes-done-list", in: window)
                #expect(bucket.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "1 done notes")
                #expect(element("agent-note-editor", in: window) == nil)
                try await press("agent-notes-done-list", in: window)
                _ = try await waitFor("agent-note-open-\(id)", in: window)
                try await press("agent-note-done-\(id)", in: window)
                for _ in 0..<100 where store.notes(for: scope).first?.isCompleted == true {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(store.notes(for: scope).first?.isCompleted == false)
                try await press("agent-notes-done-list", in: window)
                _ = try await waitFor("agent-note-open-\(id)", in: window)
                #expect(AgentNotesStore().notes(for: scope) == store.notes(for: scope))
            }
        }
    }

    private func element(_ id: String, in root: Any) -> NSObject? {
        guard let object = root as? NSObject else { return nil }
        let selector = NSSelectorFromString("accessibilityIdentifier")
        if object.responds(to: selector), object.perform(selector)?.takeUnretainedValue() as? String == id {
            return object
        }
        let children = NSSelectorFromString("accessibilityChildren")
        if object.responds(to: children), let values = object.perform(children)?.takeUnretainedValue() as? [Any] {
            for child in values {
                if let value = element(id, in: child) {
                    return value
                }
            }
        }
        if let view = object as? NSView {
            for child in view.subviews {
                if let value = element(id, in: child) {
                    return value
                }
            }
        }
        return nil
    }

    private func waitFor(_ id: String, in window: NSWindow) async throws -> NSObject {
        for _ in 0..<100 {
            window.contentView?.layoutSubtreeIfNeeded()
            if let object = element(id, in: window) {
                return object
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw RoomNotesWire.Failure("Missing note control: \(id)")
    }

    private func press(_ id: String, in window: NSWindow) async throws {
        let object = try await waitFor(id, in: window)
        let selector = NSSelectorFromString("accessibilityPerformPress")
        let method = try #require(object.method(for: selector))
        #expect(unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector))
        await Task.megaYield()
    }
}
