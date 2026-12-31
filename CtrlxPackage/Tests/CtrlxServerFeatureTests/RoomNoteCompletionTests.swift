import AppKit
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import Observation
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct RoomNoteCompletionTests {
    @Test("Reminder controls save new/date-only edits, clear dates, and keep failed drafts for retry", arguments: ["new", "date-only", "clear", "date-failure", "old-host"])
    func reminderEditor(entry: String) async throws {
        try await withMainSerialExecutor {
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = now
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let isNew = ["new", "date-failure", "old-host"].contains(entry)
                let expectedDate = try #require(RoomNoteDate(now))
                var savedID: UUID?
                if !isNew {
                    savedID = try store.save("Saved note", for: scope)
                    if entry == "clear", let savedID {
                        _ = try store.apply(.setReminderDate(id: savedID, date: expectedDate, expectedDate: nil), for: scope)
                    }
                }
                var reject = entry == "date-failure"
                var operations: [ManageRoomNotes.Operation] = []
                let access = RoomNotesAccess(revision: { store.revision }, supportsDates: { entry != "old-host" }) { operation in
                    operations.append(operation)
                    if reject, case .setReminderDate = operation {
                        throw RoomNotesWire.Failure("Date save unavailable")
                    }
                    return try store.apply(operation, for: scope)
                }
                var closed = false
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 520), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: RoomNotesView(access: access, title: "Reminder Fixture", newNote: isNew, close: { closed = true }).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }
                if let savedID {
                    try await press("agent-note-open-\(savedID)", in: window)
                }
                _ = try await waitFor("agent-note-editor-save", in: window)
                func editor(_ view: NSView) -> AgentNoteNativeTextView? {
                    (view as? AgentNoteNativeTextView) ?? view.subviews.lazy.compactMap { editor($0) }.first
                }
                let text = try #require(editor(host))
                if isNew {
                    text.insertText("Dated draft", replacementRange: .init(location: 0, length: 0))
                    await Task.megaYield()
                }
                if entry == "clear" {
                    try await press("agent-note-reminder-clear", in: window)
                }
                let control = try await waitFor("agent-note-reminder-add", in: window)
                let reminder = try #require(control as? NSAccessibilityElementProtocol)
                #expect(control.perform(NSSelectorFromString("accessibilityLabel"))?.takeUnretainedValue() as? String == "Remind on")
                #expect(reminder.accessibilityFrame().height >= 44)
                if entry == "old-host" {
                    let selector = NSSelectorFromString("isAccessibilityEnabled")
                    let method = try #require(control.method(for: selector))
                    #expect(!unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(control, selector))
                } else if entry != "clear" {
                    try await press("agent-note-reminder-add", in: window)
                    _ = try await waitFor("agent-note-reminder-date", in: window)
                }
                try await press("agent-note-editor-save", in: window)
                if reject {
                    for _ in 0..<100 where !operations.contains(where: {
                        if case .setReminderDate = $0 {
                            return true
                        }
                        return false
                    }) {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    #expect(!closed && text.string == "Dated draft")
                    #expect(store.notes(for: scope).count == 1)
                    savedID = store.notes(for: scope).first?.id
                    #expect(store.notes(for: scope).first?.reminderDate == nil)
                    reject = false
                    try await press("agent-note-editor-save", in: window)
                }
                for _ in 0..<100 where !closed {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(closed)
                let note = try #require(store.notes(for: scope).first)
                #expect(store.notes(for: scope).count == 1)
                #expect(note.reminderDate == (["clear", "old-host"].contains(entry) ? nil : expectedDate))
                if let savedID {
                    #expect(note.id == savedID)
                }
                #expect(note.text == (isNew ? "Dated draft" : "Saved note"))
                if entry == "date-only" || entry == "clear" {
                    #expect(!operations.contains(where: {
                        if case .save = $0 {
                            return true
                        }
                        return false
                    }))
                }
            }
        }
    }

    @Test("New notes expose Active in the shared editor toolbar and save before advancing status", arguments: ["new", "legacy", "save-only", "save-failure", "status-failure"])
    func newNoteStatus(entry: String) async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                var operations: [ManageRoomNotes.Operation] = []
                var reject = entry.hasSuffix("failure")
                let access = RoomNotesAccess(revision: { store.revision }, supportsStatus: { entry != "legacy" }) { operation in
                    operations.append(operation)
                    if reject {
                        if entry == "save-failure", case .save = operation {
                            throw RoomNotesWire.Failure("Save unavailable")
                        }
                        if entry == "status-failure", case .setStatus = operation {
                            throw RoomNotesWire.Failure("Status unavailable")
                        }
                    }
                    return try store.apply(operation, for: scope)
                }
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 480), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: RoomNotesView(access: access, title: "New Note Fixture", newNote: true, close: { }).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }
                let status = try await waitFor("agent-note-editor-done", in: window)
                let save = try await waitFor("agent-note-editor-save", in: window)
                let copy = try await waitFor("agent-note-editor-copy", in: window)
                _ = try await waitFor("agent-note-add-images", in: window)
                let enabledSelector = NSSelectorFromString("isAccessibilityEnabled")
                let enabledMethod = try #require(status.method(for: enabledSelector))
                #expect(!unsafeBitCast(enabledMethod, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(status, enabledSelector))
                #expect(status.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Active")
                let statusFrame = try #require(status as? NSAccessibilityElementProtocol).accessibilityFrame()
                let saveFrame = try #require(save as? NSAccessibilityElementProtocol).accessibilityFrame()
                let copyFrame = try #require(copy as? NSAccessibilityElementProtocol).accessibilityFrame()
                #expect(statusFrame.maxX <= copyFrame.minX && copyFrame.maxX <= saveFrame.minX)
                func editor(_ view: NSView) -> AgentNoteNativeTextView? {
                    (view as? AgentNoteNativeTextView) ?? view.subviews.lazy.compactMap { editor($0) }.first
                }
                let text = try #require(editor(host))
                text.insertText("A new note", replacementRange: .init(location: 0, length: 0))
                await Task.megaYield()
                if entry == "new", let path = ProcessInfo.processInfo.environment["CTRLX_NEW_NOTE_PREVIEW"] {
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
                }
                let control = entry == "save-only" ? "agent-note-editor-save" : "agent-note-editor-done"
                try await press(control, in: window)
                if reject {
                    for _ in 0..<100 where !operations.contains(where: { operation in
                        if entry == "save-failure", case .save = operation {
                            return true
                        }
                        if entry == "status-failure", case .setStatus = operation {
                            return true
                        }
                        return false
                    }) {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    await Task.megaYield()
                    #expect(text.string == "A new note")
                    #expect(store.notes(for: scope).count == (entry == "save-failure" ? 0 : 1))
                    #expect(store.notes(for: scope).first?.status != .pendingAcceptance)
                    reject = false
                    try await press(control, in: window)
                }
                let expected: RoomNoteStatus = entry == "save-only" ? .active : entry == "legacy" ? .done : .pendingAcceptance
                for _ in 0..<100 where store.notes(for: scope).first?.status != expected {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let note = try #require(store.notes(for: scope).first)
                #expect(store.notes(for: scope).count == 1 && note.text == "A new note" && note.status == expected)
                #expect(operations.contains {
                    if case .save = $0 {
                        true
                    } else {
                        false
                    }
                })
            }
        }
    }

    @Test("Externally deleted notes disable status changes while keeping drafts copyable", arguments: [false, true])
    func externallyDeletedEditor(edited: Bool) async throws {
        try await withMainSerialExecutor {
            var copied: RoomNoteContent?
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.continuousClock = ContinuousClock()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
                $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let id = try #require(try store.save("Saved note", for: scope))
                _ = try store.apply(.setStatus(id: id, status: .pendingAcceptance), for: scope)
                let observed = RevisionProbe()
                observed.value = store.revision
                var operations: [ManageRoomNotes.Operation] = []
                let access = RoomNotesAccess.remote(roomID: scope.roomID, revision: { observed.value }, supportsStatus: { true }, supportsSync: { true }) { request in
                    operations.append(request.operation)
                    return try store.handle(request, senderID: "viewer")
                }
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 480), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: RoomNotesView(access: access, title: "Deleted Note Fixture", newNote: false, close: { }).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }
                try await press("agent-note-open-\(id)", in: window)
                let initialStatus = try await waitFor("agent-note-editor-done", in: window)
                #expect(initialStatus.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Pending Acceptance")
                func editor(_ view: NSView) -> AgentNoteNativeTextView? {
                    (view as? AgentNoteNativeTextView) ?? view.subviews.lazy.compactMap { editor($0) }.first
                }
                let text = try #require(editor(host))
                let draft = edited ? "Unsaved draft" : "Saved note"
                if edited {
                    text.insertText(draft, replacementRange: .init(location: 0, length: (text.string as NSString).length))
                    await Task.megaYield()
                }
                _ = try store.apply(.delete(id: id), for: scope)
                observed.value = store.revision
                for _ in 0..<100 {
                    let status = element("agent-note-editor-done", in: window)
                    if status?.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String != "Pending Acceptance" {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let status = try await waitFor("agent-note-editor-done", in: window)
                #expect(status.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Unavailable")
                let enabledSelector = NSSelectorFromString("isAccessibilityEnabled")
                let enabledMethod = try #require(status.method(for: enabledSelector))
                #expect(!unsafeBitCast(enabledMethod, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(status, enabledSelector))
                let pressSelector = NSSelectorFromString("accessibilityPerformPress")
                let pressMethod = try #require(status.method(for: pressSelector))
                _ = unsafeBitCast(pressMethod, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(status, pressSelector)
                await Task.megaYield()
                try await press("agent-note-editor-copy", in: window)
                #expect(copied?.plainText == draft && text.string == draft && store.notes(for: scope).isEmpty)
                #expect(!operations.contains(where: isStatusChange))
                #expect(!operations.contains {
                    switch $0 {
                    case .save,
                         .saveContent,
                         .savePatch,
                         .writeChunk,
                         .setReminderDate: true
                    default: false
                    }
                })
            }
        }
    }

    @Test("Completion preserves text/images, survives reloads and merges with later edits", arguments: [false, true])
    func persistence(images: Bool) async throws {
        let preferences = PreferencesService.inMemory()
        let storage = RoomNotesStorageClient.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = storage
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
            let neighborID = try #require(try store.save("Neighbor", for: scope))
            #expect(store.notes(for: scope).map(\.id) == [neighborID, id])
            let access = RoomNotesAccess.remote(roomID: room, revision: { store.revision }) { request in
                try store.handle(request, senderID: "viewer")
            }
            let done = try await access.perform(.setCompleted(id: id, completed: true))
            #expect(done.map(\.id) == [id, neighborID])
            let note = try #require(done.first { $0.id == id })
            #expect(note.isCompleted && note.content == content)
            #expect(AgentNotesStore().notes(for: scope) == done)
            let archive = try #require(try storage.load())
            #expect(preferences.data(AgentNotesStore.storageKey) == nil)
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

    @Test("Card/editor status advances through pending acceptance and Done; old Hosts keep Done/Restore", arguments: ["card", "editor", "failure", "legacy"])
    func nativeControls(entry: String) async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let id = try #require(try store.save("A note to finish", for: scope))
                var operations: [ManageRoomNotes.Operation] = []
                let access = RoomNotesAccess(revision: { store.revision }, supportsStatus: { entry != "legacy" }) { operation in
                    operations.append(operation)
                    if entry == "failure", case .setStatus = operation {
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
                for _ in 0..<100 where !operations.contains(where: isStatusChange) {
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
                if entry != "legacy" {
                    for _ in 0..<100 where store.notes(for: scope).first?.status != .pendingAcceptance {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    #expect(store.notes(for: scope).first?.status == .pendingAcceptance)
                    if entry == "editor" {
                        // In-place editor status update keeps the editor open and updates the status pill.
                        let editorStatus = try await waitFor("agent-note-editor-done", in: window)
                        #expect(editorStatus.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Pending Acceptance")
                        #expect(element("agent-note-editor", in: window) != nil)
                        try await press("agent-note-editor-done", in: window)
                    } else {
                        let button = try await waitFor("agent-note-done-\(id)", in: window)
                        #expect(button.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Pending Acceptance")
                        let bucket = try await waitFor("agent-notes-done-list", in: window)
                        #expect(bucket.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "0 done notes")
                        try await press("agent-note-done-\(id)", in: window)
                    }
                }
                for _ in 0..<100 where store.notes(for: scope).first?.isCompleted != true {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let done = try #require(store.notes(for: scope).first)
                #expect(store.notes(for: scope).count == 1 && done.isCompleted)
                #expect(done.text == (entry == "editor" ? "Edited before Done" : "A note to finish"))
                if entry == "editor" {
                    let editorStatus = try await waitFor("agent-note-editor-done", in: window)
                    #expect(editorStatus.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Done")
                    try await press("agent-note-back", in: window)
                    // Returning from a note marked Done inside the editor lands on the Active filter list.
                    let activeBucket = try await waitFor("agent-notes-active-list", in: window)
                    #expect(activeBucket.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "0 active notes")
                    let bucket = try await waitFor("agent-notes-done-list", in: window)
                    #expect(bucket.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "1 done notes")
                    #expect(element("agent-note-editor", in: window) == nil)
                    #expect(element("agent-note-open-\(id)", in: window) == nil)
                    try await press("agent-notes-done-list", in: window)
                    _ = try await waitFor("agent-note-open-\(id)", in: window)
                } else {
                    let bucket = try await waitFor("agent-notes-done-list", in: window)
                    #expect(bucket.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "1 done notes")
                    #expect(element("agent-note-editor", in: window) == nil)
                    try await press("agent-notes-done-list", in: window)
                    _ = try await waitFor("agent-note-open-\(id)", in: window)
                }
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

    @Test("Adaptive grid exposes every note card and status control without overlap")
    func adaptiveGridExposesEveryCardAndStatusButton() async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                for index in 0..<7 {
                    try store.save("Note \(index)", for: scope)
                }
                let notes = store.notes(for: scope)
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 780, height: 640), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: RoomNotesView(access: store.access(for: scope), title: "Grid Fixture", newNote: false, close: { }).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }
                for note in notes {
                    let card = try await waitFor("agent-note-open-\(note.id)", in: window)
                    let button = try await waitFor("agent-note-done-\(note.id)", in: window)
                    let frameSelector = NSSelectorFromString("accessibilityFrame")
                    let cardMethod = try #require(card.method(for: frameSelector))
                    let cardFrame = unsafeBitCast(cardMethod, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(card, frameSelector)
                    let buttonMethod = try #require(button.method(for: frameSelector))
                    let buttonFrame = unsafeBitCast(buttonMethod, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(button, frameSelector)
                    #expect(!cardFrame.isEmpty && !buttonFrame.isEmpty)
                    #expect(buttonFrame.width >= 44 && buttonFrame.height >= 44)
                }
                try await press("agent-note-done-\(notes[3].id)", in: window)
                for _ in 0..<50 where store.notes(for: scope).first(where: { $0.id == notes[3].id })?.status != .pendingAcceptance {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(store.notes(for: scope).first { $0.id == notes[3].id }?.status == .pendingAcceptance)
                #expect(store.notes(for: scope).filter { $0.status != .active }.map(\.id) == [notes[3].id])
                try await press("agent-note-open-\(notes[3].id)", in: window)
                _ = try await waitFor("agent-note-editor", in: window)
            }
        }
    }

    private func isStatusChange(_ operation: ManageRoomNotes.Operation) -> Bool {
        switch operation {
        case .setStatus,
             .setCompleted: true
        default: false
        }
    }

    @MainActor @Observable
    final fileprivate class RevisionProbe {
        var value = UUID()
    }

    @Test("A status receipt avoids duplicate refreshes, including its delayed revision broadcast")
    func refreshReceipts() async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let id = try #require(try store.save("Update status", for: scope))
                let observed = RevisionProbe()
                observed.value = store.revision
                var reads = 0
                let access = RoomNotesAccess.remote(roomID: scope.roomID, revision: { observed.value }, supportsStatus: { true }, supportsSync: { true }) { request in
                    if case .synchronize = request.operation {
                        reads += 1
                    }
                    return try store.handle(request, senderID: "viewer")
                }
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 480), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: RoomNotesView(access: access, title: "Receipt Fixture", newNote: false, close: { }).transaction { $0.disablesAnimations = true })
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }
                _ = try await waitFor("agent-note-done-\(id)", in: window)
                #expect(reads == 1)
                // Back-to-back advance (R1) and immediate revert (R2) while broadcast stays on R0.
                try await press("agent-note-done-\(id)", in: window)
                for _ in 0..<100 {
                    let button = element("agent-note-done-\(id)", in: window)
                    if button?.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Pending Acceptance" {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let rev1 = store.revision
                try await Task.sleep(for: .milliseconds(60))
                #expect(reads == 2)

                try await press("agent-note-revert-\(id)", in: window)
                for _ in 0..<100 {
                    let button = element("agent-note-done-\(id)", in: window)
                    if button?.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Active" {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let rev2 = store.revision
                #expect(rev1 != rev2)
                try await Task.sleep(for: .milliseconds(60))
                #expect(reads == 3)

                // Delayed R1 broadcast followed by R2 broadcast must not trigger redundant refreshes.
                observed.value = rev1
                try await Task.sleep(for: .milliseconds(100))
                #expect(reads == 3)
                observed.value = rev2
                try await Task.sleep(for: .milliseconds(100))
                #expect(reads == 3)

                // A genuine external change (R3) still triggers a refresh.
                let external = try #require(try store.save("Another device", for: scope))
                observed.value = store.revision
                _ = try await waitFor("agent-note-open-\(external)", in: window)
                #expect(reads == 4)
            }
        }
    }

    @Test("Permanent deletion requires confirmation and retains editor drafts on failure", arguments: ["cancel", "confirm", "failure"])
    func nativeDelete(action: String) async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let id = try #require(try store.save("Keep original", for: scope))
                var deletes = 0
                let access = RoomNotesAccess(revision: { store.revision }) { operation in
                    if case .delete = operation {
                        deletes += 1
                        if action == "failure" {
                            throw RoomNotesWire.Failure("Host disconnected")
                        }
                    }
                    return try store.apply(operation, for: scope)
                }
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 480), styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: RoomNotesView(access: access, title: "Delete Fixture", newNote: false, close: { }).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer {
                    if let sheet = window.attachedSheet {
                        window.endSheet(sheet)
                    }
                    window.contentView = nil
                    window.close()
                }
                try await press("agent-note-open-\(id)", in: window)
                _ = try await waitFor("agent-note-editor", in: window)
                @MainActor
                func editor(_ view: NSView) -> AgentNoteNativeTextView? {
                    (view as? AgentNoteNativeTextView) ?? view.subviews.lazy.compactMap { editor($0) }.first
                }
                let text = try #require(editor(host))
                text.insertText("Unsaved draft", replacementRange: .init(location: 0, length: (text.string as NSString).length))
                await Task.megaYield()
                try await press("agent-note-editor-delete", in: window)
                for _ in 0..<100 where window.attachedSheet == nil {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let sheet = try #require(window.attachedSheet)
                #expect(deletes == 0 && store.notes(for: scope).first?.text == "Keep original")
                @MainActor
                func button(_ view: NSView, title: String) -> NSButton? {
                    if let button = view as? NSButton, button.title == title {
                        return button
                    }
                    return view.subviews.lazy.compactMap { button($0, title: title) }.first
                }
                let root = try #require(sheet.contentView)
                let control = try #require(button(root, title: action == "cancel" ? "Cancel" : "Delete"))
                control.performClick(nil)
                if action == "cancel" {
                    await Task.megaYield()
                    #expect(deletes == 0 && text.string == "Unsaved draft")
                } else {
                    for _ in 0..<100 where deletes == 0 {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    #expect(deletes == 1)
                    if action == "failure" {
                        _ = try await waitFor("agent-note-editor", in: window)
                        #expect(text.string == "Unsaved draft" && store.notes(for: scope).first?.text == "Keep original")
                    } else {
                        for _ in 0..<100 where !store.notes(for: scope).isEmpty {
                            try await Task.sleep(for: .milliseconds(20))
                        }
                        #expect(store.notes(for: scope).isEmpty && AgentNotesStore().notes(for: scope).isEmpty)
                    }
                }
            }
        }
    }

    @Test("Slow image previews do not block list display or opening the selected note")
    func nativeLazyOpening() async throws {
        try await withMainSerialExecutor {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let note = RoomNote(
                id: UUID(),
                text: "Open without previews",
                createdAt: .distantPast,
                updatedAt: .distantPast,
                richContent: .init(blocks: [.text("Open without previews"), .image(.init(data: Data([1]), format: .png))])
            )
            let summary = RoomNoteSummary(note), revision = UUID()
            var reads = 0
            let access = RoomNotesAccess(revision: { revision }, load: { _ in ([summary], revision) }, content: { _ in
                reads += 1
                return note
            }, thumbnail: { _ in
                try await Task.sleep(for: .seconds(30))
                return nil
            }) { _ in
                Issue.record("The list must not load all note bodies")
                return []
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 480), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: RoomNotesView(access: access, title: "Lazy Fixture", newNote: false, close: { }).transaction { $0.disablesAnimations = true })
            window.orderBack(nil)
            defer { window.contentView = nil
                window.close()
            }
            _ = try await waitFor("agent-note-open-\(note.id)", in: window)
            #expect(reads == 0)
            try await press("agent-note-open-\(note.id)", in: window)
            _ = try await waitFor("agent-note-editor", in: window)
            #expect(reads == 1)
        }
    }

    @Test("Pending acceptance exposes Back to Active on card and editor, moves to front, and hides on Active, Done, and legacy Hosts", arguments: ["card", "editor", "save-failure", "status-failure", "legacy"])
    func revertStatusControls(entry: String) async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let id = try #require(try store.save("Target note", for: scope))
                if entry != "legacy" {
                    _ = try store.apply(.setStatus(id: id, status: .pendingAcceptance), for: scope)
                }
                let newerID = try #require(try store.save("Newer active note", for: scope))
                let doneID = try #require(try store.save("Completed note", for: scope))
                _ = try store.apply(.setStatus(id: doneID, status: .done), for: scope)
                #expect(store.notes(for: scope).filter { !$0.isCompleted }.map(\.id) == [newerID, id])

                var operations: [ManageRoomNotes.Operation] = []
                var reject = entry.hasSuffix("failure")
                let access = RoomNotesAccess(revision: { store.revision }, supportsStatus: { entry != "legacy" }) { operation in
                    operations.append(operation)
                    if reject {
                        if entry == "save-failure", case .save = operation {
                            throw RoomNotesWire.Failure("Save unavailable")
                        }
                        if entry == "status-failure", case .setStatus = operation {
                            throw RoomNotesWire.Failure("Status unavailable")
                        }
                    }
                    return try store.apply(operation, for: scope)
                }
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 480), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: RoomNotesView(access: access, title: "Revert Fixture", newNote: false, close: { }).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }

                _ = try await waitFor("agent-note-done-\(id)", in: window)
                // Active notes never show a revert button.
                #expect(element("agent-note-revert-\(newerID)", in: window) == nil)
                if entry == "legacy" {
                    #expect(element("agent-note-revert-\(id)", in: window) == nil)
                    // Done note on legacy Host also has no revert button.
                    try await press("agent-notes-done-list", in: window)
                    _ = try await waitFor("agent-note-done-\(doneID)", in: window)
                    #expect(element("agent-note-revert-\(doneID)", in: window) == nil)
                    try await press("agent-note-open-\(doneID)", in: window)
                    _ = try await waitFor("agent-note-editor-done", in: window)
                    #expect(element("agent-note-editor-revert-status", in: window) == nil)
                    #expect(!operations.contains(where: {
                        if case .setStatus = $0 {
                            return true
                        }
                        return false
                    }))
                    return
                }

                // Pending acceptance card exposes Back to Active.
                let cardRevert = try await waitFor("agent-note-revert-\(id)", in: window)
                #expect(cardRevert.perform(NSSelectorFromString("accessibilityLabel"))?.takeUnretainedValue() as? String == "Previous Status")
                #expect(cardRevert.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Active")
                #expect(cardRevert.perform(NSSelectorFromString("accessibilityHelp"))?.takeUnretainedValue() as? String == "Back to Active")

                // Done card and editor never show a revert button (Restore Note is primary).
                try await press("agent-notes-done-list", in: window)
                _ = try await waitFor("agent-note-done-\(doneID)", in: window)
                #expect(element("agent-note-revert-\(doneID)", in: window) == nil)
                try await press("agent-note-open-\(doneID)", in: window)
                _ = try await waitFor("agent-note-editor-done", in: window)
                #expect(element("agent-note-editor-revert-status", in: window) == nil)
                try await press("agent-note-back", in: window)
                try await press("agent-notes-active-list", in: window)
                _ = try await waitFor("agent-note-revert-\(id)", in: window)

                if entry == "card" {
                    try await press("agent-note-revert-\(id)", in: window)
                    for _ in 0..<100 where store.notes(for: scope).first(where: { $0.id == id })?.status != .active {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    #expect(store.notes(for: scope).filter { !$0.isCompleted }.map(\.id) == [id, newerID])
                    for _ in 0..<100 where element("agent-note-revert-\(id)", in: window) != nil {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    #expect(element("agent-note-revert-\(id)", in: window) == nil)
                    return
                }

                // Editor path (including save-failure and status-failure recovery).
                try await press("agent-note-open-\(id)", in: window)
                let editorRevert = try await waitFor("agent-note-editor-revert-status", in: window)
                #expect(editorRevert.perform(NSSelectorFromString("accessibilityLabel"))?.takeUnretainedValue() as? String == "Previous Status")
                #expect(editorRevert.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Active")
                #expect(editorRevert.perform(NSSelectorFromString("accessibilityHelp"))?.takeUnretainedValue() as? String == "Back to Active")

                @MainActor
                func editorView(_ view: NSView) -> AgentNoteNativeTextView? {
                    if let textView = view as? AgentNoteNativeTextView {
                        return textView
                    }
                    return view.subviews.lazy.compactMap { editorView($0) }.first
                }
                let text = try #require(editorView(host))
                text.insertText("Revised before revert", replacementRange: .init(location: 0, length: (text.string as NSString).length))
                await Task.megaYield()

                try await press("agent-note-editor-revert-status", in: window)
                if reject {
                    for _ in 0..<100 where !operations.contains(where: { op in
                        if entry == "save-failure", case .save = op {
                            return true
                        }
                        if entry == "status-failure", case .setStatus = op {
                            return true
                        }
                        return false
                    }) {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    await Task.megaYield()
                    // Editor remains open with draft intact and status unchanged for safe retry.
                    #expect(element("agent-note-editor", in: window) != nil)
                    #expect(text.string == "Revised before revert")
                    #expect(store.notes(for: scope).first(where: { $0.id == id })?.status == .pendingAcceptance)
                    if entry == "save-failure" {
                        #expect(!operations.contains(where: isStatusChange))
                    }
                    reject = false
                    try await press("agent-note-editor-revert-status", in: window)
                }

                for _ in 0..<100 where store.notes(for: scope).first(where: { $0.id == id })?.status != .active {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(store.notes(for: scope).filter { !$0.isCompleted }.map(\.id) == [id, newerID])
                #expect(store.notes(for: scope).first(where: { $0.id == id })?.text == "Revised before revert")
                // Editor stays open, status updates to Active, and revert button disappears.
                let statusPill = try await waitFor("agent-note-editor-done", in: window)
                #expect(statusPill.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Active")
                #expect(element("agent-note-editor", in: window) != nil)
                for _ in 0..<100 where element("agent-note-editor-revert-status", in: window) != nil {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(element("agent-note-editor-revert-status", in: window) == nil)
            }
        }
    }

    @Test("Editor revert re-checks note status by ID after saving draft when another device already changed or deleted it", arguments: ["active", "done", "deleted"])
    func editorRevertConcurrencyRecheck(remoteChange: String) async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let id = try #require(try store.save("Pending note", for: scope))
                _ = try store.apply(.setStatus(id: id, status: .pendingAcceptance), for: scope)

                var injectedRemote = false
                var statusCalls = 0
                let access = RoomNotesAccess(revision: { store.revision }, supportsStatus: { true }) { operation in
                    if case .save = operation, !injectedRemote {
                        injectedRemote = true
                        switch remoteChange {
                        case "active":
                            _ = try store.apply(.setStatus(id: id, status: .active), for: scope)
                        case "done":
                            _ = try store.apply(.setStatus(id: id, status: .done), for: scope)
                        default:
                            _ = try store.apply(.delete(id: id), for: scope)
                        }
                    }
                    if case .setStatus = operation {
                        statusCalls += 1
                    }
                    return try store.apply(operation, for: scope)
                }

                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 480), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: RoomNotesView(access: access, title: "Concurrency Fixture", newNote: false, close: { }).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }

                try await press("agent-note-open-\(id)", in: window)
                _ = try await waitFor("agent-note-editor-revert-status", in: window)
                @MainActor
                func editorView(_ view: NSView) -> AgentNoteNativeTextView? {
                    if let textView = view as? AgentNoteNativeTextView {
                        return textView
                    }
                    return view.subviews.lazy.compactMap { editorView($0) }.first
                }
                let text = try #require(editorView(host))
                text.insertText("Edited concurrently", replacementRange: .init(location: 0, length: (text.string as NSString).length))
                await Task.megaYield()

                try await press("agent-note-editor-revert-status", in: window)
                for _ in 0..<100 where !injectedRemote {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try await Task.sleep(for: .milliseconds(80))
                #expect(statusCalls == 0)
                #expect(element("agent-note-editor", in: window) != nil)
                #expect(text.string == "Edited concurrently")
                switch remoteChange {
                case "active":
                    #expect(store.notes(for: scope).first?.status == .active)
                    #expect(store.notes(for: scope).first?.text == "Edited concurrently")
                    #expect(element("agent-note-editor-revert-status", in: window) == nil)
                case "done":
                    // Must stop reverting and keep Done intact (never silently reopen to Active).
                    #expect(store.notes(for: scope).first?.status == .done)
                    #expect(store.notes(for: scope).first?.text == "Edited concurrently")
                    let pill = try await waitFor("agent-note-editor-done", in: window)
                    #expect(pill.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Done")
                    #expect(element("agent-note-editor-revert-status", in: window) == nil)
                default:
                    #expect(store.notes(for: scope).isEmpty)
                }
            }
        }
    }

    @Test("Editor advance locks clicked target before saving and does not flip concurrent status changes", arguments: ["three-state-done", "three-state-active", "legacy-done"])
    func editorAdvanceConcurrencyRecheck(scenario: String) async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let id = try #require(try store.save("Concurrent advance note", for: scope))
                let isLegacy = scenario == "legacy-done"
                if !isLegacy {
                    _ = try store.apply(.setStatus(id: id, status: .pendingAcceptance), for: scope)
                }

                var injectedRemote = false
                var statusCalls = 0
                let access = RoomNotesAccess(revision: { store.revision }, supportsStatus: { !isLegacy }) { operation in
                    if case .save = operation, !injectedRemote {
                        injectedRemote = true
                        switch scenario {
                        case "three-state-done":
                            _ = try store.apply(.setStatus(id: id, status: .done), for: scope)
                        case "three-state-active":
                            _ = try store.apply(.setStatus(id: id, status: .active), for: scope)
                        default:
                            _ = try store.apply(.setCompleted(id: id, completed: true), for: scope)
                        }
                    }
                    if isStatusChange(operation) {
                        statusCalls += 1
                    }
                    return try store.apply(operation, for: scope)
                }

                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 480), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: RoomNotesView(access: access, title: "Advance Concurrency Fixture", newNote: false, close: { }).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }

                try await press("agent-note-open-\(id)", in: window)
                _ = try await waitFor("agent-note-editor-done", in: window)
                @MainActor
                func editorView(_ view: NSView) -> AgentNoteNativeTextView? {
                    if let textView = view as? AgentNoteNativeTextView {
                        return textView
                    }
                    return view.subviews.lazy.compactMap { editorView($0) }.first
                }
                let text = try #require(editorView(host))
                text.insertText("Edited while marking done", replacementRange: .init(location: 0, length: (text.string as NSString).length))
                await Task.megaYield()

                try await press("agent-note-editor-done", in: window)
                for _ in 0..<100 where !injectedRemote {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try await Task.sleep(for: .milliseconds(80))
                #expect(statusCalls == 0)
                #expect(element("agent-note-editor", in: window) != nil)
                #expect(text.string == "Edited while marking done")
                let expectedStatus: RoomNoteStatus = scenario == "three-state-active" ? .active : .done
                #expect(store.notes(for: scope).first?.status == expectedStatus)
                #expect(store.notes(for: scope).first?.text == "Edited while marking done")
                let pill = try await waitFor("agent-note-editor-done", in: window)
                let expectedTitle = expectedStatus == .done ? "Done" : "Active"
                #expect(pill.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == expectedTitle)
                #expect(element("agent-note-editor-revert-status", in: window) == nil)
            }
        }
    }

    @Test("Narrow 520pt panel lays out dual card buttons and editor toolbar with 44x44 targets and zero overlap")
    func narrowLayoutDualButtonsNoOverlap() async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let reminder = try #require(RoomNoteDate(year: 2_026, month: 12, day: 25))
                let idA = try #require(try store.save("Pending note A with reminder", for: scope))
                _ = try store.apply(.setStatus(id: idA, status: .pendingAcceptance), for: scope)
                _ = try store.apply(.setReminderDate(id: idA, date: reminder, expectedDate: nil), for: scope)
                let idB = try #require(try store.save("Pending note B with reminder", for: scope))
                _ = try store.apply(.setStatus(id: idB, status: .pendingAcceptance), for: scope)
                _ = try store.apply(.setReminderDate(id: idB, date: reminder, expectedDate: nil), for: scope)

                let sender = RoomNoteTerminalSender(canSendImages: { true }) {
                    RoomNoteTerminalTarget(canSendImages: true) { _ in }
                }
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: RoomNotesView(
                    access: store.access(for: scope),
                    title: "Narrow Fixture",
                    newNote: false,
                    terminalSender: sender,
                    close: { }
                ).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }

                func frame(of object: NSObject) throws -> CGRect {
                    try #require(object as? NSAccessibilityElementProtocol).accessibilityFrame()
                }
                for id in [idA, idB] {
                    let card = try await waitFor("agent-note-open-\(id)", in: window)
                    let revert = try await waitFor("agent-note-revert-\(id)", in: window)
                    let done = try await waitFor("agent-note-done-\(id)", in: window)
                    let cardFrame = try frame(of: card)
                    let revertFrame = try frame(of: revert)
                    let doneFrame = try frame(of: done)
                    #expect(revertFrame.width >= 44 && revertFrame.height >= 44)
                    #expect(doneFrame.width >= 44 && doneFrame.height >= 44)
                    #expect(revertFrame.maxX <= doneFrame.minX)
                    #expect(revertFrame.minX >= cardFrame.minX && doneFrame.maxX <= cardFrame.maxX)
                }

                try await press("agent-note-open-\(idA)", in: window)
                let toolbarIDs = [
                    "agent-note-add-images",
                    "agent-note-editor-revert-status",
                    "agent-note-editor-done",
                    "agent-note-editor-copy",
                    "agent-note-editor-send",
                    "agent-note-editor-delete",
                    "agent-note-editor-save",
                ]
                var frames: [CGRect] = []
                for identifier in toolbarIDs {
                    try await frames.append(frame(of: waitFor(identifier, in: window)))
                }
                let editorRevertFrame = frames[1]
                #expect(editorRevertFrame.width >= 44 && editorRevertFrame.height >= 44)
                #expect(zip(frames, frames.dropFirst()).allSatisfy { $0.maxX <= $1.minX + 0.5 })
                let windowFrame = window.frame
                #expect(try #require(frames.first).minX >= windowFrame.minX)
                #expect(try #require(frames.last).maxX <= windowFrame.maxX)
            }
        }
    }

    @Test("Card reminder date never overlaps dual 44x44 buttons at Mac 238pt and iOS 343pt card widths", arguments: [false, true])
    func narrowCardReminderClearsDualButtons(compactList: Bool) async throws {
        try await withMainSerialExecutor {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let reminder = try #require(RoomNoteDate(year: 2_026, month: 12, day: 25))
            let note = RoomNote(
                id: UUID(),
                text: "Pending acceptance card with reminder",
                createdAt: now,
                updatedAt: now,
                pendingAcceptanceAt: now,
                reminderDate: reminder
            )
            let summary = RoomNoteSummary(note)
            let cardWidth: CGFloat = compactList ? 343 : 238
            let cardView = AgentNoteCard(
                note: summary,
                colorIndex: 0,
                compactList: compactList,
                hasRevertAction: true,
                thumbnail: { _ in nil }
            )
            .overlay(alignment: .bottomTrailing) {
                RoomNoteCardStatusOverlay(
                    status: summary.status,
                    nextActionTitle: "Mark as Done",
                    previousStatus: .active,
                    noteID: summary.id,
                    canChangeStatus: true,
                    onRevert: { },
                    onAdvance: { }
                )
            }
            .frame(width: cardWidth)

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: cardWidth + 32, height: 260), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: cardView.padding(16).transaction { $0.disablesAnimations = true })
            window.orderBack(nil)
            defer { window.contentView = nil
                window.close()
            }

            func frame(of object: NSObject) throws -> CGRect {
                try #require(object as? NSAccessibilityElementProtocol).accessibilityFrame()
            }
            let reminderElement = try await waitFor("agent-note-card-reminder", in: window)
            let revertElement = try await waitFor("agent-note-revert-\(summary.id)", in: window)
            let doneElement = try await waitFor("agent-note-done-\(summary.id)", in: window)
            let reminderFrame = try frame(of: reminderElement)
            let revertFrame = try frame(of: revertElement)
            let doneFrame = try frame(of: doneElement)
            #expect(!reminderFrame.isEmpty)
            #expect(revertFrame.width >= 44 && revertFrame.height >= 44)
            #expect(doneFrame.width >= 44 && doneFrame.height >= 44)
            #expect(revertFrame.maxX <= doneFrame.minX)
            #expect(reminderFrame.maxX <= revertFrame.minX)
            #expect(!reminderFrame.intersects(revertFrame) && !reminderFrame.intersects(doneFrame))
        }
    }

    @Test("iOS 375pt editor reminder and status row fits without overlap or truncation, and wraps under large text", arguments: ["normal-no-date", "normal-with-date", "large-font-with-date"])
    func ios375EditorReminderAndStatusRowLayout(scenario: String) async throws {
        try await withMainSerialExecutor {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let hasReminderDate = scenario != "normal-no-date"
            let isLargeFont = scenario == "large-font-with-date"
            let initialDate = hasReminderDate ? try #require(RoomNoteDate(year: 2_026, month: 12, day: 25)) : nil
            let font: Font? = isLargeFont ? .system(size: 28, weight: .regular) : nil

            func frame(of object: NSObject) throws -> CGRect {
                try #require(object as? NSAccessibilityElementProtocol).accessibilityFrame()
            }

            // Measure the uncompressed single-line status button with the exact same font and style.
            let baselineView = HStack(spacing: 6) {
                RoomNoteEditorStatusControls(
                    status: .pendingAcceptance,
                    nextActionTitle: "Mark as Done",
                    previousStatus: .active,
                    unavailable: false,
                    disabled: false,
                    flexibleStatusPill: true,
                    allowsMultilineStatus: false,
                    onRevert: { },
                    onAdvance: { }
                )
            }
            .font(font)
            .fixedSize()
            let baselineWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 900, height: 180), styleMask: .titled, backing: .buffered, defer: false)
            baselineWindow.isReleasedWhenClosed = false
            baselineWindow.contentView = NSHostingView(rootView: baselineView.transaction { $0.disablesAnimations = true })
            baselineWindow.orderBack(nil)
            defer { baselineWindow.contentView = nil
                baselineWindow.close()
            }
            let baselineStatusFrame = try await frame(of: waitFor("agent-note-editor-done", in: baselineWindow))
            #expect(baselineStatusFrame.width > 120)
            if isLargeFont {
                // Ensure the large-font test genuinely exceeds available single-line width on 375pt.
                #expect(baselineStatusFrame.width > (375 - 32 - 44 - 6))
            }

            let row = RoomNoteEditorStatusReminderRow(
                reminderDate: .constant(initialDate),
                supportsDates: true,
                now: { now },
                reminderDisabled: false
            ) { allowsMultiline in
                RoomNoteEditorStatusControls(
                    status: .pendingAcceptance,
                    nextActionTitle: "Mark as Done",
                    previousStatus: .active,
                    unavailable: false,
                    disabled: false,
                    flexibleStatusPill: true,
                    allowsMultilineStatus: allowsMultiline,
                    onRevert: { },
                    onAdvance: { }
                )
            }
            .font(font)
            .padding(.horizontal, 16)
            .frame(width: 375)

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 375, height: 240), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: row.transaction { $0.disablesAnimations = true })
            window.orderBack(nil)
            defer { window.contentView = nil
                window.close()
            }

            let revertElement = try await waitFor("agent-note-editor-revert-status", in: window)
            let statusElement = try await waitFor("agent-note-editor-done", in: window)
            let revertFrame = try frame(of: revertElement)
            let statusFrame = try frame(of: statusElement)
            let windowFrame = window.frame
            let contentMinX = windowFrame.minX + 15
            let contentMaxX = windowFrame.maxX - 15

            #expect(revertFrame.width >= 44 && revertFrame.height >= 44)
            #expect(statusFrame.width >= 44 && statusFrame.height >= 44)
            #expect(revertFrame.maxX <= statusFrame.minX + 0.5)
            #expect(revertFrame.minX >= contentMinX && statusFrame.maxX <= contentMaxX)
            if isLargeFont {
                // Narrow width under large font must wrap onto multiple lines rather than single-line truncating.
                #expect(statusFrame.height > baselineStatusFrame.height + 4)
            } else {
                // Standard size on 375pt must match full uncompressed button width with zero truncation.
                #expect(statusFrame.width >= baselineStatusFrame.width - 0.5)
            }

            if hasReminderDate {
                let dateElement = try await waitFor("agent-note-reminder-date", in: window)
                let clearElement = try await waitFor("agent-note-reminder-clear", in: window)
                let dateFrame = try frame(of: dateElement)
                let clearFrame = try frame(of: clearElement)
                #expect(!dateFrame.isEmpty && !clearFrame.isEmpty)
                #expect(dateFrame.minX >= contentMinX && clearFrame.maxX <= contentMaxX)
                #expect(dateFrame.maxX <= clearFrame.minX + 0.5)
                // ViewThatFits wraps onto two vertical rows when date picker + dual status controls exceed 343pt.
                let reminderRowMinY = min(dateFrame.minY, clearFrame.minY)
                let reminderRowMaxY = max(dateFrame.maxY, clearFrame.maxY)
                let statusRowMinY = min(revertFrame.minY, statusFrame.minY)
                let statusRowMaxY = max(revertFrame.maxY, statusFrame.maxY)
                #expect(reminderRowMinY >= statusRowMaxY - 0.5 || statusRowMinY >= reminderRowMaxY - 0.5)
                #expect(!dateFrame.intersects(revertFrame) && !dateFrame.intersects(statusFrame))
                #expect(!clearFrame.intersects(revertFrame) && !clearFrame.intersects(statusFrame))
            } else {
                let addElement = try await waitFor("agent-note-reminder-add", in: window)
                let addFrame = try frame(of: addElement)
                #expect(addFrame.height >= 44)
                #expect(addFrame.minX >= contentMinX && addFrame.maxX <= contentMaxX)
                #expect(!addFrame.intersects(revertFrame) && !addFrame.intersects(statusFrame))
            }
        }
    }

    @Test("Reordering a card on status change preserves keyboard selection by note ID")
    func selectionFollowsNoteIDOnStatusMove() async throws {
        var copied: RoomNoteContent?
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
                $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let idC = try #require(try store.save("Note C", for: scope))
                _ = try store.apply(.setStatus(id: idC, status: .pendingAcceptance), for: scope)
                let idB = try #require(try store.save("Note B", for: scope))
                let idA = try #require(try store.save("Note A", for: scope))
                // Order is [A, B, C].
                #expect(store.notes(for: scope).map(\.id) == [idA, idB, idC])

                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 480), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: RoomNotesView(access: store.access(for: scope), title: "Selection Fixture", newNote: false, close: { }).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }

                let cardA = try await waitFor("agent-note-open-\(idA)", in: window)
                #expect((cardA.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String)?.contains("Selected") == true)
                // Revert C (at index 2) -> moves C to index 0; list becomes [C, A, B].
                try await press("agent-note-revert-\(idC)", in: window)
                for _ in 0..<100 where store.notes(for: scope).map(\.id) != [idC, idA, idB] {
                    try await Task.sleep(for: .milliseconds(20))
                }
                // Selection must remain on Note A (now index 1), NOT shift onto Note C!
                for _ in 0..<100 {
                    let valA = element("agent-note-open-\(idA)", in: window)?.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String ?? ""
                    let valC = element("agent-note-open-\(idC)", in: window)?.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String ?? ""
                    if valA.contains("Selected") && !valC.contains("Selected") {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let finalA = try #require(element("agent-note-open-\(idA)", in: window)?.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String)
                let finalC = try #require(element("agent-note-open-\(idC)", in: window)?.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String)
                #expect(finalA.contains("Selected") && !finalC.contains("Selected"))

                // Keyboard Cmd+C must copy Note A, not Note C.
                let cmdC = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8))
                #expect(window.performKeyEquivalent(with: cmdC))
                for _ in 0..<100 where copied == nil {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(copied?.plainText == "Note A")

                // Advancing the currently selected Note A (now index 1) moves it to index 0 and keeps it selected.
                try await press("agent-note-done-\(idA)", in: window)
                for _ in 0..<100 where store.notes(for: scope).map(\.id) != [idA, idC, idB] {
                    try await Task.sleep(for: .milliseconds(20))
                }
                for _ in 0..<100 {
                    let valA = element("agent-note-open-\(idA)", in: window)?.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String ?? ""
                    if valA.contains("Pending Acceptance") && valA.contains("Selected") {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                copied = nil
                #expect(window.performKeyEquivalent(with: cmdC))
                for _ in 0..<100 where copied == nil {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(copied?.plainText == "Note A")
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
