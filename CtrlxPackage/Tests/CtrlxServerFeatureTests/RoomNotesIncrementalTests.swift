import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxServerFeature

@MainActor
struct RoomNotesIncrementalTests {
    @Test("Metadata restores only matching note content, retaining the Host's status and order")
    func metadataAndDigests() throws {
        let image = RoomNoteImage(data: Data([1, 2, 3]), format: .png)
        let content = RoomNoteContent(blocks: [.text("Before"), .image(image)])
        let cached = RoomNote(id: UUID(), text: content.plainText, createdAt: .distantPast, updatedAt: .distantPast, richContent: content)
        var current = cached
        current.pendingAcceptanceAt = .distantFuture
        current.updatedAt = .distantFuture
        let change = RoomNoteChange(note: current, knownContentID: content.contentID)
        #expect(change.note.text.isEmpty && change.note.richContent == nil)
        #expect(try change.restoringContent(from: cached) == current)
        #expect(throws: RoomNotesWire.Failure.self) { try change.restoringContent(from: nil) }
        var wrong = cached
        wrong.text = "Changed"
        wrong.richContent = nil
        #expect(throws: RoomNotesWire.Failure.self) { try change.restoringContent(from: wrong) }
        #expect(RoomNoteContent(blocks: [.text("a\0"), .text("b")]).contentID != RoomNoteContent(blocks: [.text("a"), .text("\0b")]).contentID)
        #expect(content.contentID != RoomNoteContent(blocks: [.image(image), .text("Before")]).contentID)
    }

    @Test("Image references preserve concurrent status, remain idempotent and reject stale text or missing images")
    func patchConcurrency() throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = .distantPast
        } operation: {
            let host = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID()), id = UUID()
            let image = RoomNoteImage(data: Data([1, 2, 3]), format: .png)
            let original = RoomNoteContent(blocks: [.text("Original"), .image(image), .image(image)])
            _ = try host.apply(.saveContent(id: id, content: original, expectedContent: nil), for: scope)
            let edited = RoomNoteContent(blocks: [.image(image), .text("Edited")])
            let write = ManageRoomNotes.Operation.savePatch(id: id, patch: .init(content: edited, original: original), expectedContentID: original.contentID)
            _ = try host.apply(.setStatus(id: id, status: .done), for: scope)
            let saved = try host.apply(write, for: scope)
            #expect(saved.first?.content == edited && saved.first?.isCompleted == true)
            let revision = host.revision
            #expect(try host.apply(write, for: scope) == saved && host.revision == revision)
            let other = RoomNoteContent(blocks: [.text("From another Viewer"), .image(image)])
            _ = try host.apply(.saveContent(id: id, content: other, expectedContent: edited), for: scope)
            #expect(throws: AgentNotesStore.NoteError.self) { try host.apply(write, for: scope) }
            let otherID = UUID()
            #expect(throws: RoomNotesWire.Failure.self) { try host.apply(.savePatch(id: otherID, patch: .init(content: edited, original: original), expectedContentID: nil), for: scope) }
            #expect(host.notes(for: scope).first?.content == other)
            #expect(AgentNotesStore().notes(for: scope) == host.notes(for: scope))
        }
    }

    @Test("Concurrent incremental readers have sender- and Room-bound snapshots")
    func snapshots() throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = .distantPast
        } operation: {
            let host = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
            for index in 0..<20 {
                try host.save(String(repeating: "\(index)", count: 32_768), for: scope)
            }
            let notes = host.notes(for: scope)
            let knownA = Array(notes.prefix(5)), knownB = Array(notes.suffix(5))
            @MainActor
            func begin(_ known: [RoomNote], sender: String) throws -> RoomNotesChunk {
                let ids = Dictionary(uniqueKeysWithValues: known.map { ($0.id, $0.content.contentID) })
                guard case let .chunk(chunk) = try host.handle(.init(roomID: scope.roomID, operation: .synchronize(knownContentIDs: ids)), senderID: sender) else { throw RoomNotesWire.Failure("Missing snapshot") }
                return chunk
            }
            let a = try begin(knownA, sender: "A"), b = try begin(knownB, sender: "B")
            #expect(a.snapshotID != b.snapshotID && a.total > a.data.count && b.total > b.data.count)
            let token = try #require(a.snapshotID)
            let read = ManageRoomNotes.Operation.readChanges(offset: a.data.count, revision: a.revision, snapshotID: token)
            #expect(throws: AgentNotesStore.NoteError.self) { try host.handle(.init(roomID: scope.roomID, operation: read), senderID: "B") }
            #expect(throws: AgentNotesStore.NoteError.self) { try host.handle(.init(roomID: UUID(), operation: read), senderID: "A") }
            @MainActor
            func finish(_ first: RoomNotesChunk, sender: String, known: [RoomNote]) throws -> [RoomNote] {
                var data = first.data
                while data.count < first.total {
                    guard case let .chunk(next) = try host.handle(.init(roomID: scope.roomID, operation: .readChanges(offset: data.count, revision: first.revision, snapshotID: #require(first.snapshotID))), senderID: sender) else { throw RoomNotesWire.Failure("Missing page") }
                    #expect(next.data.count <= RoomNotesWire.chunkBytes)
                    data.append(next.data)
                }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                return try decoder.decode([RoomNoteChange].self, from: data).map { change in try change.restoringContent(from: known.first { $0.id == change.note.id }) }
            }
            #expect(try finish(a, sender: "A", known: knownA) == notes)
            #expect(try finish(b, sender: "B", known: knownB) == notes)
            let stale = try begin([], sender: "A")
            try host.save("New revision", for: scope)
            #expect(throws: AgentNotesStore.NoteError.self) { try host.handle(.init(roomID: scope.roomID, operation: .readChanges(offset: stale.data.count, revision: stale.revision, snapshotID: #require(stale.snapshotID))), senderID: "A") }
        }
    }

    @Test("A capability loss while preparing a patch sends no unsupported payload")
    func capabilityLoss() async throws {
        var checks = 0, requests = 0
        let access = RoomNotesAccess.remote(roomID: UUID(), revision: { nil }, supportsSync: { checks += 1
            return checks == 1
        }) { _ in
            requests += 1
            return .acknowledged
        }
        await #expect(throws: RoomNotesWire.Failure.self) {
            try await access.update(.saveContent(id: UUID(), content: .init(text: "Keep draft"), expectedContent: nil), [])
        }
        #expect(requests == 0)
    }
}
