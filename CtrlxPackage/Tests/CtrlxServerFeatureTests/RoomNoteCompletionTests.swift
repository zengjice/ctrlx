import AppKit
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import Observation
import SwiftUI
import Testing
@testable import CtrlxCommon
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
                    let button = try await waitFor("agent-note-done-\(id)", in: window)
                    #expect(button.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Pending Acceptance")
                    let bucket = try await waitFor("agent-notes-done-list", in: window)
                    #expect(bucket.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "0 done notes")
                    if entry == "card", let path = ProcessInfo.processInfo.environment["CTRLX_ROOM_NOTES_STATUS_PREVIEW"] {
                        host.layoutSubtreeIfNeeded()
                        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
                    }
                    try await press("agent-note-done-\(id)", in: window)
                }
                for _ in 0..<100 where store.notes(for: scope).first?.isCompleted != true {
                    try await Task.sleep(for: .milliseconds(20))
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

    @Test("Mouse movement reaches the middle card from either side of the raised fan")
    func nativeHoverReachesMiddleCard() async throws {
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
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 780, height: 520), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.acceptsMouseMovedEvents = true
                let host = NSHostingView(rootView: RoomNotesView(access: store.access(for: scope), title: "Hover Fixture", newNote: false, close: { }).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }
                _ = try await waitFor("agent-note-open-\(notes[0].id)", in: window)
                @MainActor
                func hover(_ point: NSPoint, selecting index: Int) async throws {
                    let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
                    let card = try await waitFor("agent-note-open-\(notes[index].id)", in: window)
                    func selected() -> Bool {
                        card.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Active, Selected"
                    }
                    NSApp.sendEvent(event)
                    try await Task.sleep(for: .milliseconds(20))
                    for _ in 0..<50 where !selected() {
                        NSApp.sendEvent(event)
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    #expect(selected(), "Hover should select card \(index) and keep its status button reachable")
                }
                for index in [6, 3, 0, 3, 2, 3, 4, 3] {
                    let position = AgentNoteFanPosition(index: index, count: notes.count, width: 780)
                    try await hover(.init(x: 390 + position.x, y: 180), selecting: index)
                }
                for index in [0, 6, 2, 4, 3] {
                    let position = AgentNoteFanPosition(index: index, count: notes.count, width: 780)
                    try await hover(.init(x: 390 + position.x, y: 180), selecting: index)
                    let button = try await waitFor("agent-note-done-\(notes[index].id)", in: window)
                    let selector = NSSelectorFromString("accessibilityFrame")
                    let method = try #require(button.method(for: selector))
                    let frame = unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(button, selector)
                    #expect(!frame.isEmpty)
                    let point = window.convertPoint(fromScreen: .init(x: frame.midX, y: frame.midY))
                    #expect(host.bounds.contains(host.convert(point, from: nil)))
                    try await hover(point, selecting: index)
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
                try await press("agent-note-done-\(id)", in: window)
                for _ in 0..<100 {
                    let button = element("agent-note-done-\(id)", in: window)
                    if button?.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "Pending Acceptance" {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                try await Task.sleep(for: .milliseconds(100))
                #expect(reads == 2)
                observed.value = store.revision
                try await Task.sleep(for: .milliseconds(100))
                #expect(reads == 2)
                let external = try #require(try store.save("Another device", for: scope))
                observed.value = store.revision
                _ = try await waitFor("agent-note-open-\(external)", in: window)
                #expect(reads == 3)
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
