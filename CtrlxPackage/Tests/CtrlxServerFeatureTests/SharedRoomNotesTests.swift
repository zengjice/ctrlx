import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct SharedRoomNotesTests {
    @Test("Host Room notes are shared by stable identity and survive reloads")
    func sharedCRUD() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore()
            let scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let a = host.access(for: scope)
            let b = host.access(for: scope)
            let id = UUID()
            let revision = host.revision
            let created = try await a.perform(.save(id: id, text: "From iOS 👩🏽‍💻", expectedText: nil))
            #expect(host.revision != revision)
            #expect(try await b.perform(.list) == created)
            #expect(AgentNotesStore().notes(for: scope) == created)
            #expect(try await b.perform(.save(id: id, text: "From Mac", expectedText: created[0].text)).first?.text == "From Mac")
            #expect(try await a.perform(.delete(id: id)).isEmpty)
            #expect(AgentNotesStore().notes(for: scope).isEmpty)
            #expect(try await b.perform(.list).isEmpty)
        }
    }

    @Test("Retries are idempotent and stale editors cannot resurrect or overwrite notes")
    func retriesAndConflicts() throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore()
            let scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let id = UUID()
            let save = ManageRoomNotes.Operation.save(id: id, text: "First", expectedText: nil)
            let first = try store.apply(save, for: scope)
            let revision = store.revision
            #expect(try store.apply(save, for: scope) == first)
            #expect(store.revision == revision)
            _ = try store.apply(.save(id: id, text: "Second", expectedText: "First"), for: scope)
            #expect(throws: AgentNotesStore.NoteError.self) { try store.apply(.save(id: id, text: "Stale", expectedText: "First"), for: scope) }
            #expect(store.notes(for: scope).first?.text == "Second")
            _ = try store.apply(.delete(id: id), for: scope)
            #expect(throws: AgentNotesStore.NoteError.self) { try store.apply(.save(id: id, text: "Stale", expectedText: "Second"), for: scope) }
        }
    }

    @Test("Viewer migration preserves IDs and cannot restore a deleted note on retry")
    func legacyMigration() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore()
            let local = RoomNoteScope(hostID: nil, roomID: UUID())
            let viewer = RoomNoteScope(hostID: "pair", roomID: local.roomID)
            let id = try #require(try host.save("Viewer note", for: viewer))
            let old = host.notes(for: viewer)
            #expect(try host.apply(.importLegacy(old), for: local) == old)
            #expect(try host.apply(.importLegacy(old), for: local) == old)
            try host.removeImported(old, for: viewer)
            #expect(host.notes(for: viewer).isEmpty)
            let restored = AgentNotesStore()
            #expect(restored.notes(for: local) == old)
            try restored.delete(id, for: local)
            #expect(try AgentNotesStore().apply(.importLegacy(old), for: local).isEmpty)
            #expect(AgentNotesStore().notes(for: local).isEmpty)
            host.reconcile(hostID: nil, livePanes: [])
            await host.flushPersistence()
            #expect(AgentNotesStore().notes(for: local).isEmpty)
        }
    }

    @Test("Migration only removes the exact confirmed Viewer copies")
    func importConfirmation() throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore()
            let scope = RoomNoteScope(hostID: "remote", roomID: UUID())
            let id = try #require(try store.save("Before send", for: scope))
            let sent = store.notes(for: scope)
            _ = try store.save("Edited during transfer", id: id, for: scope)
            try store.removeImported(sent, for: scope)
            #expect(store.notes(for: scope).first?.text == "Edited during transfer")
        }
    }
}
