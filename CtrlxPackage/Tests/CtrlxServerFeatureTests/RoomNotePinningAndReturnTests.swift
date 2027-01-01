import AppKit
import CtrlxNetworking
import Dependencies
import Foundation
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerFeature
@testable import CtrlxServerRuntime
@testable import CtrlxServerWorkflows

@MainActor
@Suite(.serialized)
struct RoomNotePinningAndReturnTests {
    // MARK: - AC2: Pinning Store, Ordering, Persistence, Cache & Compatibility

    @Test("Pinning preserves unpinned order, sorts pinned by pinnedAt descending, stays idempotent, auto-unpins on Done, and syncs across modes", arguments: ["full", "incremental", "catalog"])
    func pinningOrderingPersistenceAndSync(mode: String) async throws {
        let preferences = PreferencesService.inMemory()
        let storage = RoomNotesStorageClient.inMemory()
        let currentTime = LockIsolated(Date(timeIntervalSince1970: 1_700_000_000))
        try await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = storage
            $0.date = .init { currentTime.value }
        } operation: {
            let store = AgentNotesStore()
            let roomID = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: roomID)
            let n1 = try #require(try store.save("One", for: scope))
            let n2 = try #require(try store.save("Two", for: scope))
            let n3 = try #require(try store.save("Three", for: scope))
            let n4 = try #require(try store.save("Four", for: scope))
            #expect(store.notes(for: scope).map(\.id) == [n4, n3, n2, n1])

            // Unpinned archive stays below version 7.
            let unpinnedArchive = try #require(try storage.load())
            #expect(try (JSONSerialization.jsonObject(with: unpinnedArchive) as? [String: Any])?["version"] as? Int == 2)

            let access = RoomNotesAccess.remote(
                roomID: roomID,
                revision: { store.revision },
                supportsStatus: { true },
                supportsDates: { true },
                supportsPinning: { true },
                supportsSync: { mode != "full" },
                supportsCatalog: { mode == "catalog" }
            ) { request in
                try await store.handleRequest(request, senderID: "viewer")
            }

            // Pin n1 at t+10 -> moves to front; unpinned [n4, n3, n2] keep exact relative order.
            currentTime.withValue { $0 = $0.addingTimeInterval(10) }
            let afterPin1 = try await access.load(.setPinned(id: n1, pinned: true))
            #expect(afterPin1.notes.map(\.id) == [n1, n4, n3, n2])
            #expect(afterPin1.notes.first?.isPinned == true)

            // Pinned archive upgrades to version 7.
            let pinnedArchive = try #require(try storage.load())
            #expect(try (JSONSerialization.jsonObject(with: pinnedArchive) as? [String: Any])?["version"] as? Int == 7)

            // Repeat pin on n1 is an idempotent no-op (no revision bump, no pinnedAt or updatedAt change).
            let revBeforeNoOp = store.revision
            let n1BeforeNoOp = try #require(store.notes(for: scope).first { $0.id == n1 })
            currentTime.withValue { $0 = $0.addingTimeInterval(10) }
            let afterRepeatPin = try await access.load(.setPinned(id: n1, pinned: true))
            #expect(afterRepeatPin.notes.map(\.id) == [n1, n4, n3, n2])
            #expect(store.revision == revBeforeNoOp)
            #expect(store.notes(for: scope).first { $0.id == n1 }?.pinnedAt == n1BeforeNoOp.pinnedAt)
            #expect(store.notes(for: scope).first { $0.id == n1 }?.updatedAt == n1BeforeNoOp.updatedAt)

            // Pin n2 at t+30 -> n2 precedes n1 by pinnedAt descending; unpinned [n4, n3] preserved.
            currentTime.withValue { $0 = $0.addingTimeInterval(10) }
            let afterPin2 = try await access.load(.setPinned(id: n2, pinned: true))
            #expect(afterPin2.notes.map(\.id) == [n2, n1, n4, n3])

            // Editing reminder date on unpinned n3 does NOT disturb relative order of unpinned notes.
            let reminder = try #require(RoomNoteDate(year: 2_026, month: 12, day: 25))
            let afterReminder = try await access.load(.setReminderDate(id: n3, date: reminder, expectedDate: nil))
            #expect(afterReminder.notes.map(\.id) == [n2, n1, n4, n3])

            // Editing content of pinned n1 preserves pinnedAt and keeps [n2, n1] pinned order.
            currentTime.withValue { $0 = $0.addingTimeInterval(10) }
            let afterEditPinned = try await access.load(.save(id: n1, text: "One edited", expectedText: "One"))
            #expect(afterEditPinned.notes.map(\.id) == [n2, n1, n4, n3])
            #expect(afterEditPinned.notes[1].isPinned)
            #expect(store.notes(for: scope)[1].pinnedAt == n1BeforeNoOp.pinnedAt)

            // Transitioning pinned n1 to Pending Acceptance preserves pin and pinned order.
            let afterPending = try await access.load(.setStatus(id: n1, status: .pendingAcceptance))
            #expect(afterPending.notes.map(\.id) == [n2, n1, n4, n3])
            #expect(afterPending.notes[1].isPinned && afterPending.notes[1].status == .pendingAcceptance)

            // Creating a new note inserts it first among unpinned notes (below pinned [n2, n1]).
            let n5 = try #require(try store.save("Five", for: scope))
            #expect(store.notes(for: scope).map(\.id) == [n2, n1, n5, n4, n3])

            // Marking pinned n1 Done automatically clears pinnedAt; restoring to Active keeps it unpinned.
            let afterDone = try await access.load(.setStatus(id: n1, status: .done))
            let doneSummary = try #require(afterDone.notes.first { $0.id == n1 })
            #expect(doneSummary.isCompleted && !doneSummary.isPinned && doneSummary.pinnedAt == nil)
            #expect(afterDone.notes.filter { !$0.isCompleted }.map(\.id) == [n2, n5, n4, n3])

            // Pinning a Done note is rejected by Host store.
            await #expect(throws: Error.self) {
                _ = try await access.load(.setPinned(id: n1, pinned: true))
            }

            let afterRestore = try await access.load(.setStatus(id: n1, status: .active))
            let restored = try #require(afterRestore.notes.first { $0.id == n1 })
            #expect(!restored.isCompleted && !restored.isPinned && restored.pinnedAt == nil)
            #expect(afterRestore.notes.map(\.id) == [n2, n1, n5, n4, n3])

            // Reload from disk preserves exact pinned state and order.
            let reloaded = AgentNotesStore().notes(for: scope)
            #expect(reloaded == store.notes(for: scope))
            #expect(reloaded.first?.id == n2 && reloaded.first?.isPinned == true)

            // Unpinning last pinned note drops archive version back below 7.
            _ = try await access.load(.setPinned(id: n2, pinned: false))
            let unpinnedAgainArchive = try #require(try storage.load())
            #expect(try (JSONSerialization.jsonObject(with: unpinnedAgainArchive) as? [String: Any])?["version"] as? Int == 6)
        }
    }

    @Test("Pin-only toggle updates persistence fragment cache without invalidating note content digest cache")
    func pinOnlyToggleKeepsContentCacheWarmAndPersistsFragmentUpdate() async throws {
        let storage = RoomNotesStorageClient.inMemory()
        let currentTime = LockIsolated(Date(timeIntervalSince1970: 1_700_000_000))
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = storage
            $0.date = .init { currentTime.value }
        } operation: {
            let store = AgentNotesStore()
            let scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let image = RoomNoteImage(data: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), format: .png)
            let content = RoomNoteContent(blocks: [.text("Rich pinned note"), .image(image)])
            let id = UUID()
            _ = try await store.applyAsync(.saveContent(id: id, content: content, expectedContent: nil), for: scope)

            // Warm read cache summaries once.
            let access = store.access(for: scope)
            _ = try await access.load(.list)
            let diagBefore = await store.readCacheDiagnostics()

            // Toggle pin twice through async persistence (exercises NoteFragmentKey with pinnedAt).
            currentTime.withValue { $0 = $0.addingTimeInterval(5) }
            let pinnedSummaries = try await access.load(.setPinned(id: id, pinned: true))
            #expect(pinnedSummaries.notes.first?.isPinned == true)
            let diagAfterPin = await store.readCacheDiagnostics()
            #expect(diagAfterPin.identityDigestComputations == diagBefore.identityDigestComputations)

            // Reloading persisted archive must reflect pinnedAt (fragment cache did not serve stale unpinned JSON).
            let reloadedPinned = AgentNotesStore().notes(for: scope)
            #expect(reloadedPinned.first?.isPinned == true)

            currentTime.withValue { $0 = $0.addingTimeInterval(5) }
            let unpinnedSummaries = try await access.load(.setPinned(id: id, pinned: false))
            #expect(unpinnedSummaries.notes.first?.isPinned == false)
            let diagAfterUnpin = await store.readCacheDiagnostics()
            #expect(diagAfterUnpin.identityDigestComputations == diagBefore.identityDigestComputations)

            let reloadedUnpinned = AgentNotesStore().notes(for: scope)
            #expect(reloadedUnpinned.first?.isPinned == false)
        }
    }

    @Test("Older Host capability gate blocks pin mutations and pinned legacy imports before sending")
    func oldHostCapabilityBlocksPinning() async throws {
        var sent = false
        let access = RoomNotesAccess.remote(
            roomID: UUID(),
            revision: { UUID() },
            supportsStatus: { true },
            supportsDates: { true },
            supportsPinning: { false }
        ) { _ in
            sent = true
            return .acknowledged
        }
        let pinnedNote = RoomNote(
            id: UUID(),
            text: "Pinned locally",
            createdAt: .distantPast,
            updatedAt: .distantPast,
            pinnedAt: .distantPast
        )
        for operation in [ManageRoomNotes.Operation.setPinned(id: pinnedNote.id, pinned: true), .importLegacy([pinnedNote])] {
            do {
                _ = try await access.perform(operation)
                Issue.record("Older Host capability gate must block \(operation)")
            } catch let failure as RoomNotesWire.Failure {
                #expect(failure.message.localizedCaseInsensitiveContains("notes"))
                #expect(!failure.message.localizedCaseInsensitiveContains("room"))
            }
        }
        #expect(!sent)
    }

    // MARK: - AC1 (F01): Editor Done Return Policy

    @Test("Marking Done in editor returns to Active even when empty; viewing untouched Done stays in Done; save failure preserves draft")
    func editorDoneReturnPolicy() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore()
            let scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let activeID = try #require(try store.save("Only active note", for: scope))
            let doneID = try #require(try store.save("Already done note", for: scope))
            _ = try store.apply(.setStatus(id: doneID, status: .done), for: scope)

            var failNextSave = false
            let access = RoomNotesAccess(revision: { store.revision }) { operation in
                if failNextSave, case .save = operation {
                    throw RoomNotesWire.Failure("Simulated save failure")
                }
                return try store.apply(operation, for: scope)
            }

            let window = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 520),
                styleMask: .titled, backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RoomNotesView(
                access: access,
                title: "Return Fixture",
                newNote: false,
                close: { }
            ).transaction { $0.disablesAnimations = true })
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            // 1. Open untouched Done note from Done list -> Back stays on Done list.
            _ = try await waitFor("agent-note-open-\(activeID)", in: window)
            try await press("agent-notes-done-list", in: window)
            _ = try await waitFor("agent-note-open-\(doneID)", in: window)
            try await press("agent-note-open-\(doneID)", in: window)
            _ = try await waitFor("agent-note-editor", in: window)
            try await press("agent-note-back", in: window)
            _ = try await waitFor("agent-note-open-\(doneID)", in: window)
            #expect(element("agent-note-editor", in: window) == nil)

            // 2. Open Done note, restore to Active, then mark Done again -> Back lands on Active list!
            try await press("agent-note-open-\(doneID)", in: window)
            try await waitUntil { self.axValue(self.element("agent-note-editor-done", in: window)) == "Done" }
            try await press("agent-note-editor-done", in: window) // Done -> Active
            try await waitUntil {
                store.notes(for: scope).first { $0.id == doneID }?.status == .active
                    && self.axValue(self.element("agent-note-editor-done", in: window)) == "Active"
            }
            try await press("agent-note-editor-done", in: window) // Active -> Pending
            try await waitUntil {
                store.notes(for: scope).first { $0.id == doneID }?.status == .pendingAcceptance
                    && self.axValue(self.element("agent-note-editor-done", in: window)) == "Pending Acceptance"
            }
            try await press("agent-note-editor-done", in: window) // Pending -> Done
            try await waitUntil {
                store.notes(for: scope).first { $0.id == doneID }?.status == .done
                    && self.axValue(self.element("agent-note-editor-done", in: window)) == "Done"
            }
            try await press("agent-note-back", in: window)
            _ = try await waitFor("agent-note-open-\(activeID)", in: window)
            #expect(element("agent-note-open-\(doneID)", in: window) == nil)

            // 3. Open the last remaining Active note, mark Done, edit text, fail save -> stays in editor with draft!
            try await press("agent-note-open-\(activeID)", in: window)
            try await waitUntil { self.axValue(self.element("agent-note-editor-done", in: window)) == "Active" }
            try await press("agent-note-editor-done", in: window) // Active -> Pending
            try await waitUntil {
                store.notes(for: scope).first { $0.id == activeID }?.status == .pendingAcceptance
                    && self.axValue(self.element("agent-note-editor-done", in: window)) == "Pending Acceptance"
            }
            try await press("agent-note-editor-done", in: window) // Pending -> Done
            try await waitUntil {
                store.notes(for: scope).first { $0.id == activeID }?.status == .done
                    && self.axValue(self.element("agent-note-editor-done", in: window)) == "Done"
            }

            let editorView = try #require(findEditor(in: host))
            editorView.string = "Unsaved after done"
            editorView.didChangeText()
            try await Task.sleep(for: .milliseconds(30))
            failNextSave = true
            try await press("agent-note-back", in: window)
            try await Task.sleep(for: .milliseconds(80))
            #expect(element("agent-note-editor", in: window) != nil)
            #expect(editorView.string == "Unsaved after done")

            // 4. Allow save to succeed -> Back lands on Active empty state (0 active notes, NOT Done, NOT New Note).
            failNextSave = false
            try await press("agent-note-back", in: window)
            try await waitUntil { self.element("agent-note-editor", in: window) == nil }
            let activePill = try await waitFor("agent-notes-active-list", in: window)
            #expect(axValue(activePill) == "0 active notes")
            #expect(element("agent-note-open-\(activeID)", in: window) == nil)
            #expect(element("agent-note-open-\(doneID)", in: window) == nil)
        }
    }

    @Test("Discarding failed edits after status transitions follows unified Done/Active return filter policy (F01)")
    func discardAfterFailedSaveAppliesUnifiedReturnFilterPolicy() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore()
            let scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let activeID = try #require(try store.save("Active companion note", for: scope))
            let doneID = try #require(try store.save("Done note for discard", for: scope))
            _ = try store.apply(.setStatus(id: doneID, status: .done), for: scope)

            var failSave = false
            let access = RoomNotesAccess(revision: { store.revision }) { operation in
                if failSave, case .save = operation {
                    throw RoomNotesWire.Failure("Simulated save failure before discard")
                }
                return try store.apply(operation, for: scope)
            }

            let window = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 520),
                styleMask: .titled, backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RoomNotesView(
                access: access,
                title: "Discard Filter Fixture",
                newNote: false,
                close: { }
            ).transaction { $0.disablesAnimations = true })
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            // Path A: Done -> untouched edit fails -> Discard stays on Done list.
            _ = try await waitFor("agent-note-open-\(activeID)", in: window)
            try await press("agent-notes-done-list", in: window)
            _ = try await waitFor("agent-note-open-\(doneID)", in: window)
            try await press("agent-note-open-\(doneID)", in: window)
            _ = try await waitFor("agent-note-editor", in: window)
            let editorA = try #require(findEditor(in: host))
            editorA.string = "Untouched done failed edit"
            editorA.didChangeText()
            try await Task.sleep(for: .milliseconds(30))
            failSave = true
            try await press("agent-note-back", in: window)
            _ = try await waitFor("agent-note-editor-discard", in: window)
            try await press("agent-note-editor-discard", in: window)
            try await waitUntil { self.element("agent-note-editor", in: window) == nil }
            _ = try await waitFor("agent-note-open-\(doneID)", in: window)
            #expect(element("agent-note-open-\(activeID)", in: window) == nil)

            // Path B: Done -> Active -> Done -> edit fails -> Discard returns to Active list!
            failSave = false
            try await press("agent-note-open-\(doneID)", in: window)
            try await waitUntil { self.axValue(self.element("agent-note-editor-done", in: window)) == "Done" }
            try await press("agent-note-editor-done", in: window) // Done -> Active
            try await waitUntil {
                store.notes(for: scope).first { $0.id == doneID }?.status == .active
                    && self.axValue(self.element("agent-note-editor-done", in: window)) == "Active"
            }
            try await press("agent-note-editor-done", in: window) // Active -> Pending
            try await waitUntil {
                store.notes(for: scope).first { $0.id == doneID }?.status == .pendingAcceptance
                    && self.axValue(self.element("agent-note-editor-done", in: window)) == "Pending Acceptance"
            }
            try await press("agent-note-editor-done", in: window) // Pending -> Done
            try await waitUntil {
                store.notes(for: scope).first { $0.id == doneID }?.status == .done
                    && self.axValue(self.element("agent-note-editor-done", in: window)) == "Done"
            }
            let editorB = try #require(findEditor(in: host))
            editorB.string = "Failed edit after re-marking done"
            editorB.didChangeText()
            try await Task.sleep(for: .milliseconds(30))
            failSave = true
            try await press("agent-note-back", in: window)
            _ = try await waitFor("agent-note-editor-discard", in: window)
            try await press("agent-note-editor-discard", in: window)
            try await waitUntil { self.element("agent-note-editor", in: window) == nil }
            _ = try await waitFor("agent-note-open-\(activeID)", in: window)
            #expect(element("agent-note-open-\(doneID)", in: window) == nil)

            // Path C (sibling): Done -> Active -> edit fails -> Discard returns to Active list showing restored note!
            failSave = false
            try await press("agent-notes-done-list", in: window)
            _ = try await waitFor("agent-note-open-\(doneID)", in: window)
            try await press("agent-note-open-\(doneID)", in: window)
            try await waitUntil { self.axValue(self.element("agent-note-editor-done", in: window)) == "Done" }
            try await press("agent-note-editor-done", in: window) // Done -> Active
            try await waitUntil {
                store.notes(for: scope).first { $0.id == doneID }?.status == .active
                    && self.axValue(self.element("agent-note-editor-done", in: window)) == "Active"
            }
            let editorC = try #require(findEditor(in: host))
            editorC.string = "Failed edit after restoring active"
            editorC.didChangeText()
            try await Task.sleep(for: .milliseconds(30))
            failSave = true
            try await press("agent-note-back", in: window)
            _ = try await waitFor("agent-note-editor-discard", in: window)
            try await press("agent-note-editor-discard", in: window)
            try await waitUntil { self.element("agent-note-editor", in: window) == nil }
            _ = try await waitFor("agent-note-open-\(doneID)", in: window)
            _ = try await waitFor("agent-note-open-\(activeID)", in: window)
        }
    }

    @Test("iOS compact card pin and status 44pt touch targets are vertically disjoint at minimum height (F02)")
    func compactCardPinAndStatusTouchTargetsDoNotOverlap() {
        #expect(RoomNoteCompactCardMetrics.pinButtonSize >= 44)
        #expect(RoomNoteCompactCardMetrics.statusButtonSize >= 44)
        let pinRange = RoomNoteCompactCardMetrics.pinVerticalRange
        let statusRange = RoomNoteCompactCardMetrics.statusVerticalRange()
        #expect(pinRange.upperBound < statusRange.lowerBound)
        #expect(statusRange.lowerBound - pinRange.upperBound >= 4)
    }

    // MARK: - AC2 Mac UI: Card Pinning, Editor Pinning, Non-Overlap & Done Auto-Unpin

    @Test("Mac grid and editor expose non-overlapping pin controls, reorder pinned cards, block pin on save failure, and hide pin on Done")
    func macCardAndEditorPinInteractions() async throws {
        let currentTime = LockIsolated(Date(timeIntervalSince1970: 1_700_000_000))
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date = .init { currentTime.value }
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore()
            let scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let firstID = try #require(try store.save("First note", for: scope))
            let secondID = try #require(try store.save("Second note", for: scope))
            _ = try store.apply(.setStatus(id: firstID, status: .pendingAcceptance), for: scope)
            // Order is now [firstID (pendingAcceptance), secondID (active)].

            var failSave = false
            let access = RoomNotesAccess(revision: { store.revision }) { operation in
                if failSave, case .save = operation {
                    throw RoomNotesWire.Failure("Save failed before pin")
                }
                return try store.apply(operation, for: scope)
            }

            let window = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 520),
                styleMask: .titled, backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RoomNotesView(
                access: access,
                title: "Pin UI Fixture",
                newNote: false,
                close: { }
            ).transaction { $0.disablesAnimations = true })
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            // Pin secondID from card overlay button -> moves to front ahead of firstID.
            let secondPin = try await waitFor("agent-note-pin-\(secondID)", in: window)
            #expect(axValue(secondPin) == "Not pinned")
            let firstPin = try await waitFor("agent-note-pin-\(firstID)", in: window)
            let firstDone = try await waitFor("agent-note-done-\(firstID)", in: window)
            #expect(!axFrame(firstPin).intersects(axFrame(firstDone)))

            currentTime.withValue { $0 = $0.addingTimeInterval(10) }
            try await press("agent-note-pin-\(secondID)", in: window)
            try await waitUntil { store.notes(for: scope).first?.id == secondID && store.notes(for: scope).first?.isPinned == true }
            let secondPinAfter = try await waitFor("agent-note-pin-\(secondID)", in: window)
            #expect(axValue(secondPinAfter) == "Pinned")

            // Open firstID in editor -> failed draft save must NOT execute pin.
            try await press("agent-note-open-\(firstID)", in: window)
            _ = try await waitFor("agent-note-editor-pin", in: window)
            let editorView = try #require(findEditor(in: host))
            editorView.string = "Edited pending note"
            editorView.didChangeText()
            try await Task.sleep(for: .milliseconds(30))
            failSave = true
            try await press("agent-note-editor-pin", in: window)
            try await Task.sleep(for: .milliseconds(80))
            #expect(store.notes(for: scope).first { $0.id == firstID }?.isPinned == false)

            // Succeed draft save -> editor pin succeeds and places firstID ahead of secondID.
            failSave = false
            currentTime.withValue { $0 = $0.addingTimeInterval(10) }
            try await press("agent-note-editor-pin", in: window)
            try await waitUntil { store.notes(for: scope).first?.id == firstID && store.notes(for: scope).first?.isPinned == true }
            let editorPinAfter = try await waitFor("agent-note-editor-pin", in: window)
            #expect(axValue(editorPinAfter) == "Pinned")

            // Mark firstID Done -> editor pin button hides and Done card hides pin button.
            try await press("agent-note-editor-done", in: window)
            try await waitUntil { store.notes(for: scope).first { $0.id == firstID }?.isCompleted == true }
            #expect(store.notes(for: scope).first { $0.id == firstID }?.isPinned == false)
            try await waitUntil { self.element("agent-note-editor-pin", in: window) == nil }

            try await press("agent-note-back", in: window)
            _ = try await waitFor("agent-note-open-\(secondID)", in: window)
            try await press("agent-notes-done-list", in: window)
            _ = try await waitFor("agent-note-open-\(firstID)", in: window)
            #expect(element("agent-note-pin-\(firstID)", in: window) == nil)
        }
    }

    // MARK: - AC3 (F03): Explicit Notes List Entry Bypasses Auto-New on Empty Active

    @Test("Explicit list open bypasses auto-new on both cached and async loads when Active is empty", arguments: [true, false])
    func explicitListEntryShowsActiveEmptyList(cached: Bool) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore()
            let scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let doneID = try #require(try store.save("Completed note only", for: scope))
            _ = try store.apply(.setStatus(id: doneID, status: .done), for: scope)
            let summaries = store.notes(for: scope).map(RoomNoteSummary.init)

            let access = RoomNotesAccess(
                revision: { store.revision },
                cachedCatalog: { cached ? (summaries, store.revision) : nil }
            ) { operation in
                try store.apply(operation, for: scope)
            }

            // Presentation contract carries autoEnterNewWhenEmpty accurately.
            let listPresentation = RoomNotesSheetPresenter.Presentation(
                access: access,
                title: "Empty Active Room",
                newNote: false,
                autoEnterNewWhenEmpty: false
            )
            let newPresentation = RoomNotesSheetPresenter.Presentation(
                access: access,
                title: "Empty Active Room",
                newNote: true,
                autoEnterNewWhenEmpty: true
            )
            #expect(!listPresentation.newNote && !listPresentation.autoEnterNewWhenEmpty)
            #expect(newPresentation.newNote && newPresentation.autoEnterNewWhenEmpty)

            let window = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 520),
                styleMask: .titled, backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RoomNotesView(
                access: listPresentation.access,
                title: listPresentation.title,
                newNote: listPresentation.newNote,
                autoEnterNewWhenEmpty: listPresentation.autoEnterNewWhenEmpty,
                close: { }
            ).transaction { $0.disablesAnimations = true })
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            let activePill = try await waitFor("agent-notes-active-list", in: window)
            #expect(axValue(activePill) == "0 active notes")
            let donePill = try await waitFor("agent-notes-done-list", in: window)
            #expect(axValue(donePill) == "1 done notes")
            #expect(element("agent-note-editor", in: window) == nil)
            _ = try await waitFor("agent-notes-footer-new", in: window)
        }
    }

    // MARK: - Accessibility Helpers

    private func findEditor(in view: NSView) -> AgentNoteNativeTextView? {
        (view as? AgentNoteNativeTextView) ?? view.subviews.lazy.compactMap { findEditor(in: $0) }.first
    }

    private func element(_ id: String, in window: NSWindow) -> AnyObject? {
        var queue: [AnyObject] = [window]
        var seen: Set<ObjectIdentifier> = []
        let idSelector = NSSelectorFromString("accessibilityIdentifier")
        let childrenSelector = NSSelectorFromString("accessibilityChildren")
        while !queue.isEmpty {
            let current = queue.removeFirst()
            guard seen.insert(ObjectIdentifier(current)).inserted else { continue }
            if
                current.responds(to: idSelector),
                let value = current.perform(idSelector)?.takeUnretainedValue() as? String,
                value == id {
                return current
            }
            if
                current.responds(to: childrenSelector),
                let children = current.perform(childrenSelector)?.takeUnretainedValue() as? [AnyObject] {
                queue.append(contentsOf: children)
            }
        }
        return nil
    }

    private func waitFor(_ id: String, in window: NSWindow) async throws -> AnyObject {
        for _ in 0..<150 {
            if let found = element(id, in: window) {
                return found
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try #require(element(id, in: window), "Timed out waiting for \(id)")
    }

    private func press(_ id: String, in window: NSWindow) async throws {
        let enabledSelector = NSSelectorFromString("isAccessibilityEnabled")
        let pressSelector = NSSelectorFromString("accessibilityPerformPress")
        for _ in 0..<150 {
            if let target = element(id, in: window) {
                let enabled: Bool
                if let enabledMethod = target.method(for: enabledSelector) {
                    enabled = unsafeBitCast(enabledMethod, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(target, enabledSelector)
                } else {
                    enabled = true
                }
                if enabled, let method = target.method(for: pressSelector) {
                    let result = unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(target, pressSelector)
                    if result {
                        return
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out waiting for accessibilityPerformPress to succeed for \(id)")
    }

    private func axValue(_ node: AnyObject?) -> String? {
        node?.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String
    }

    private func axFrame(_ node: AnyObject) -> CGRect {
        let selector = NSSelectorFromString("accessibilityFrame")
        guard let method = node.method(for: selector) else { return .zero }
        return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(node, selector)
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(condition())
    }
}
