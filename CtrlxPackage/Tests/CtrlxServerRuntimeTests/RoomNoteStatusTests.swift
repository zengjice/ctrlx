import AppKit
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import Testing
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
struct RoomNoteStatusTests {
    @Test("Pending acceptance survives edits, reloads and chunked sharing without changing note identity", arguments: [false, true])
    func persistenceAndSharing(images: Bool) async throws {
        let preferences = PreferencesService.inMemory()
        let storage = RoomNotesStorageClient.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = storage
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore(), roomID = UUID(), noteID = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: roomID)
            var content = RoomNoteContent(text: "Ready for acceptance")
            if images {
                let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 3, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                try content.blocks.append(.image(.init(data: #require(bitmap.representation(using: .png, properties: [:])), format: .png)))
            }
            _ = try store.apply(.saveContent(id: noteID, content: content, expectedContent: nil), for: scope)
            let neighborID = try #require(try store.save("Neighbor", for: scope))
            #expect(store.notes(for: scope).map(\.id) == [neighborID, noteID])
            let access = RoomNotesAccess.remote(roomID: roomID, revision: { store.revision }, supportsStatus: { true }) {
                try store.handle($0, senderID: "viewer")
            }
            let pending = try await access.perform(.setStatus(id: noteID, status: .pendingAcceptance))
            #expect(pending.map(\.id) == [noteID, neighborID])
            let note = try #require(pending.first { $0.id == noteID })
            #expect(note.status == .pendingAcceptance && !note.isCompleted && note.content == content)
            #expect(note.pendingAcceptanceAt != nil && note.completedAt == nil)
            #expect(AgentNotesStore().notes(for: scope) == pending)
            let archive = try #require(try storage.load())
            #expect(preferences.data(AgentNotesStore.storageKey) == nil)
            #expect(try (JSONSerialization.jsonObject(with: archive) as? [String: Any])?["version"] as? Int == 5)
            let revision = store.revision
            #expect(try await access.perform(.setStatus(id: noteID, status: .pendingAcceptance)) == pending)
            #expect(store.revision == revision)
            // Idempotent write on a non-first note must not move it or change revision.
            #expect(try await access.perform(.setStatus(id: neighborID, status: .active)) == pending)
            #expect(store.revision == revision)

            let edited = images ? RoomNoteContent(blocks: content.blocks + [.text(" verified")]) : RoomNoteContent(text: content.plainText + " verified")
            let saved = try await access.perform(.saveContent(id: noteID, content: edited, expectedContent: content))
            #expect(saved.first { $0.id == noteID }?.status == .pendingAcceptance)
            #expect(saved.first { $0.id == noteID }?.pendingAcceptanceAt == note.pendingAcceptanceAt)
            let importedScope = RoomNoteScope(hostID: nil, roomID: UUID())
            let imported = try store.apply(.importLegacy(saved), for: importedScope)
            #expect(imported.first { $0.id == noteID }?.status == .pendingAcceptance)

            let done = try await access.perform(.setStatus(id: noteID, status: .done))
            #expect(done.first { $0.id == noteID }?.status == .done)
            #expect(done.first { $0.id == noteID }?.pendingAcceptanceAt == nil)
            #expect(done.first { $0.id == noteID }?.content == edited)
            let restored = try await access.perform(.setCompleted(id: noteID, completed: false))
            let active = try #require(restored.first { $0.id == noteID })
            #expect(active.status == .active && active.content == edited && active.createdAt == note.createdAt)
            #expect(active.pendingAcceptanceAt == nil && active.completedAt == nil)
            #expect(AgentNotesStore().notes(for: scope) == restored)
        }
    }

    @Test("Old notes retain active/Done status and unsupported Hosts receive no new-state writes")
    func compatibility() async throws {
        for completedAt in [nil, Date.distantPast] as [Date?] {
            let old = RoomNote(id: UUID(), text: "Existing note", createdAt: .distantPast, updatedAt: .distantPast, completedAt: completedAt)
            let decoded = try JSONDecoder().decode(RoomNote.self, from: JSONEncoder().encode(old))
            #expect(decoded.pendingAcceptanceAt == nil)
            #expect(decoded.status == (completedAt == nil ? .active : .done))
        }
        var sent = false
        let access = RoomNotesAccess.remote(roomID: UUID(), revision: { nil }) { _ in
            sent = true
            return .acknowledged
        }
        let pending = RoomNote(id: UUID(), text: "Keep locally", createdAt: .distantPast, updatedAt: .distantPast, pendingAcceptanceAt: .distantPast)
        for operation in [ManageRoomNotes.Operation.setStatus(id: pending.id, status: .pendingAcceptance), .importLegacy([pending])] {
            await #expect(throws: RoomNotesWire.Failure.self) { try await access.perform(operation) }
        }
        #expect(!sent)
        #expect(RoomNoteStatus.active.next == .pendingAcceptance)
        #expect(RoomNoteStatus.pendingAcceptance.next == .done)
        #expect(RoomNoteStatus.done.next == .active)
        #expect(RoomNoteStatus.active.previous == nil)
        #expect(RoomNoteStatus.pendingAcceptance.previous == .active)
        #expect(RoomNoteStatus.done.previous == nil)
    }

    @Test("Status transitions move notes to the front across local, remote sync, reload, and CLI while preserving relative order and reminder stability", arguments: ["full", "incremental", "catalog"])
    func statusOrderingAndSync(mode: String) async throws {
        let preferences = PreferencesService.inMemory()
        let storage = RoomNotesStorageClient.inMemory()
        let currentTime = LockIsolated(Date(timeIntervalSince1970: 1_700_000_000))
        try await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = storage
            $0.date = .init { currentTime.value }
        } operation: {
            let store = AgentNotesStore(), roomID = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: roomID)
            let n1 = try #require(try store.save("One", for: scope))
            let n2 = try #require(try store.save("Two", for: scope))
            let n3 = try #require(try store.save("Three", for: scope))
            let n4 = try #require(try store.save("Four", for: scope))
            #expect(store.notes(for: scope).map(\.id) == [n4, n3, n2, n1])

            let access = RoomNotesAccess.remote(
                roomID: roomID,
                revision: { store.revision },
                supportsStatus: { true },
                supportsDates: { true },
                supportsSync: { mode != "full" },
                supportsCatalog: { mode == "catalog" }
            ) { request in
                try await store.handleRequest(request, senderID: "viewer")
            }

            // Advance n1 (Active -> Pending Acceptance) moves n1 to the front of Active.
            let afterAdvance = try await access.load(.setStatus(id: n1, status: .pendingAcceptance))
            #expect(afterAdvance.notes.map(\.id) == [n1, n4, n3, n2])
            #expect(afterAdvance.notes.first?.status == .pendingAcceptance)

            // Same-status write on non-first note n3 is a no-op (no move, no revision bump, no timestamp change).
            let revBeforeNoOp = store.revision
            let updatedAtBefore = try #require(store.notes(for: scope).first { $0.id == n3 }?.updatedAt)
            currentTime.withValue { $0 = $0.addingTimeInterval(60) }
            let afterNoOp = try await access.load(.setStatus(id: n3, status: .active))
            #expect(afterNoOp.notes.map(\.id) == [n1, n4, n3, n2])
            #expect(store.revision == revBeforeNoOp)
            #expect(store.notes(for: scope).first { $0.id == n3 }?.updatedAt == updatedAtBefore)

            // Reminder-only edit keeps original order.
            let date = try #require(RoomNoteDate(year: 2_026, month: 12, day: 25))
            let afterReminder = try await access.load(.setReminderDate(id: n2, date: date, expectedDate: nil))
            #expect(afterReminder.notes.map(\.id) == [n1, n4, n3, n2])

            // Save n5 above n1, then revert n1 (Pending Acceptance -> Active) moves n1 back to front.
            let n5 = try #require(try store.save("Five", for: scope))
            #expect(store.notes(for: scope).map(\.id) == [n5, n1, n4, n3, n2])
            let afterRevert = try await access.load(.setStatus(id: n1, status: .active))
            #expect(afterRevert.notes.map(\.id) == [n1, n5, n4, n3, n2])
            #expect(afterRevert.notes.first?.status == .active)

            // Completing n2 then n3 places n3 first in Done, then n2.
            _ = try await access.load(.setStatus(id: n2, status: .pendingAcceptance))
            _ = try await access.load(.setStatus(id: n2, status: .done))
            _ = try await access.load(.setStatus(id: n3, status: .pendingAcceptance))
            let afterDone = try await access.load(.setStatus(id: n3, status: .done))
            #expect(afterDone.notes.filter(\.isCompleted).map(\.id) == [n3, n2])
            #expect(afterDone.notes.filter { !$0.isCompleted }.map(\.id) == [n1, n5, n4])

            // Restoring n2 (Done -> Active) moves n2 to the front of Active; n3 remains in Done.
            let afterRestore = try await access.load(.setStatus(id: n2, status: .active))
            #expect(afterRestore.notes.filter { !$0.isCompleted }.map(\.id) == [n2, n1, n5, n4])
            #expect(afterRestore.notes.filter(\.isCompleted).map(\.id) == [n3])

            // CLI notes.setStatus shares the exact same move-to-front ordering.
            let cli = RoomNotesCLIService(
                store: store,
                rooms: { [.init(id: roomID, name: "Room", directory: "/fixture")] },
                roomForPane: { _ in nil }
            )
            let cliResp = await cli.handle(.init(
                id: "cli-1",
                method: "notes.setStatus",
                params: [
                    "room": .string(roomID.uuidString),
                    "id": .string(n4.uuidString),
                    "revision": .string(store.revision.uuidString),
                    "status": .string("pendingAcceptance"),
                ]
            ))
            #expect(cliResp.error == nil)
            #expect(store.notes(for: scope).filter { !$0.isCompleted }.map(\.id) == [n4, n2, n1, n5])

            // Persistence reload retains exact order and reminder date.
            let reloaded = AgentNotesStore().notes(for: scope)
            #expect(reloaded == store.notes(for: scope))
            #expect(reloaded.first { $0.id == n2 }?.reminderDate == date)
        }
    }
}
