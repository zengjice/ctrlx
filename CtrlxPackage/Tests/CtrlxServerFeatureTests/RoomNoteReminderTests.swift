import AppKit
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxServerFeature

@MainActor
struct RoomNoteReminderTests {
    @Test("Reminder dates persist and synchronize without replacing note content or status", arguments: ["full", "incremental", "catalog"], [false, true])
    func persistenceAndSharing(mode: String, images: Bool) async throws {
        let preferences = PreferencesService.inMemory()
        let storage = RoomNotesStorageClient.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = storage
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore(), roomID = UUID(), noteID = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: roomID)
            var content = RoomNoteContent(text: "An existing note")
            if images {
                let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 3, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                try content.blocks.append(.image(.init(data: #require(bitmap.representation(using: .png, properties: [:])), format: .png)))
            }
            _ = try store.apply(.saveContent(id: noteID, content: content, expectedContent: nil), for: scope)
            _ = try store.apply(.setStatus(id: noteID, status: .pendingAcceptance), for: scope)
            try store.save("Neighbor", for: scope)
            let order = store.notes(for: scope).map(\.id)
            var bodyReads = 0
            let access = RoomNotesAccess.remote(roomID: roomID, revision: { store.revision }, supportsDates: { true }, supportsSync: { mode != "full" }, supportsCatalog: { mode == "catalog" }) { request in
                if case .content = request.operation {
                    bodyReads += 1
                }
                return try await store.handleRequest(request, senderID: "viewer")
            }
            let initialCatalog = try await access.load(.list)
            let initial = try #require(initialCatalog.notes.first { $0.id == noteID })
            #expect(try await access.content(initial).content == content)
            let readsBeforeChange = bodyReads
            let date = try #require(RoomNoteDate(year: 2_026, month: 12, day: 12))
            let catalog = try await access.load(.setReminderDate(id: noteID, date: date, expectedDate: nil))
            let summary = try #require(catalog.notes.first { $0.id == noteID })
            #expect(summary.reminderDate == date)
            let restored = try await access.content(summary)
            #expect(restored.reminderDate == date && restored.content == content && restored.status == .pendingAcceptance)
            #expect(bodyReads == readsBeforeChange)
            #expect(store.notes(for: scope).map(\.id) == order)
            #expect(AgentNotesStore().notes(for: scope) == store.notes(for: scope))
            let archive = try #require(try storage.load())
            #expect(preferences.data(AgentNotesStore.storageKey) == nil)
            #expect(try (JSONSerialization.jsonObject(with: archive) as? [String: Any])?["version"] as? Int == 6)
            let revision = store.revision
            _ = try store.apply(.setReminderDate(id: noteID, date: date, expectedDate: nil), for: scope)
            #expect(store.revision == revision)
            let cleared = try await access.load(.setReminderDate(id: noteID, date: nil, expectedDate: date))
            #expect(cleared.notes.first { $0.id == noteID }?.reminderDate == nil)
            #expect(store.notes(for: scope).first { $0.id == noteID }?.content == content)
        }
    }

    @Test("Concurrent date edits fail without overwriting another device; text/status edits preserve dates")
    func conflictsAndEdits() throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let savedID = try store.save("Draft", for: scope)
            let id = try #require(savedID)
            let first = try #require(RoomNoteDate(year: 2_026, month: 12, day: 12))
            let second = try #require(RoomNoteDate(year: 2_026, month: 12, day: 13))
            _ = try store.apply(.setReminderDate(id: id, date: first, expectedDate: nil), for: scope)
            #expect(throws: AgentNotesStore.NoteError.self) { try store.apply(.setReminderDate(id: id, date: second, expectedDate: nil), for: scope) }
            #expect(throws: AgentNotesStore.NoteError.self) { try store.apply(.setReminderDate(id: id, date: nil, expectedDate: second), for: scope) }
            _ = try store.apply(.save(id: id, text: "Edited", expectedText: "Draft"), for: scope)
            for status in [RoomNoteStatus.pendingAcceptance, .done, .active] {
                _ = try store.apply(.setStatus(id: id, status: status), for: scope)
                #expect(store.notes(for: scope).first?.reminderDate == first)
            }
            #expect(store.notes(for: scope).first?.text == "Edited")
            _ = try store.apply(.delete(id: id), for: scope)
            #expect(throws: AgentNotesStore.NoteError.self) { try store.apply(.setReminderDate(id: id, date: second, expectedDate: first), for: scope) }
        }
    }

    @Test("Old Hosts receive neither reminder writes nor imports containing reminder dates")
    func oldHostGating() async throws {
        let date = try #require(RoomNoteDate(year: 2_026, month: 12, day: 12))
        let note = RoomNote(id: UUID(), text: "Keep local metadata", createdAt: .now, updatedAt: .now, reminderDate: date)
        var sent = false
        let access = RoomNotesAccess.remote(roomID: UUID(), revision: { nil }) { _ in sent = true
            return .acknowledged
        }
        for operation in [ManageRoomNotes.Operation.setReminderDate(id: note.id, date: date, expectedDate: nil), .importLegacy([note])] {
            await #expect(throws: RoomNotesWire.Failure.self) { try await access.perform(operation) }
        }
        #expect(!sent && !access.supportsDates())
    }
}
