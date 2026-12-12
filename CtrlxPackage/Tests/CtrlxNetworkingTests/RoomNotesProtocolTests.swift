import Foundation
import Testing
@testable import CtrlxNetworking

struct RoomNotesProtocolTests {
    @Test("Image limits reject empty images and bound document size before encoding")
    func imageLimits() {
        #expect(throws: RoomNotesWire.Failure.self) { try RoomNoteContent().validate() }
        #expect(throws: RoomNotesWire.Failure.self) { try RoomNoteContent(blocks: [.image(.init(data: Data(), format: .png))]).validate() }
        let oversized = RoomNoteImage(data: Data(count: RoomNoteImage.maximumBytes + 1), format: .png)
        #expect(throws: RoomNotesWire.Failure.self) { try RoomNoteContent(blocks: [.image(oversized)]).validate() }
        let maximum = RoomNoteImage(data: Data(count: RoomNoteImage.maximumBytes), format: .png)
        #expect(throws: RoomNotesWire.Failure.self) { try RoomNoteContent(blocks: [.image(maximum), .image(maximum)]).validate() }
    }

    @Test("Room notes commands and snapshots round-trip over the existing wire")
    func roundTrip() throws {
        let room = UUID()
        let note = RoomNote(id: UUID(), text: "  A thought 👩🏽‍💻\n", createdAt: .distantPast, updatedAt: .distantFuture)
        let operations: [ManageRoomNotes.Operation] = [.list, .catalog(offset: 0, revision: nil), .content(id: note.id, contentID: note.content.contentID, offset: 0), .thumbnail(id: note.id, imageID: "image-hash"), .synchronize(knownContentIDs: [note.id: note.content.contentID]), .readChanges(offset: 10, revision: UUID(), snapshotID: UUID()), .savePatch(id: note.id, patch: .init(content: note.content, original: nil), expectedContentID: nil), .save(id: note.id, text: note.text, expectedText: nil), .setCompleted(id: note.id, completed: true), .setCompleted(id: note.id, completed: false), .setStatus(id: note.id, status: .pendingAcceptance), .setStatus(id: note.id, status: .done), .setStatus(id: note.id, status: .active), .delete(id: note.id), .importLegacy([note])]
        for operation in operations {
            let command = ManageRoomNotes(roomID: room, operation: operation).commandType
            #expect(command.usesFileRequestQueue)
            #expect(try JSONDecoder().decode(CommandType.self, from: JSONEncoder().encode(command)) == command)
        }
        let reply = RoomNotesReply.chunk(.init(revision: UUID(), offset: 0, total: 2, data: Data("[]".utf8)))
        let response = CommandResponseMessage(commandId: UUID(), success: true, roomNotes: reply)
        #expect(try JSONDecoder().decode(CommandResponseMessage.self, from: JSONEncoder().encode(response)).roomNotes == reply)
        let oldResponse = CommandResponseMessage.success(for: UUID())
        #expect(try JSONDecoder().decode(CommandResponseMessage.self, from: JSONEncoder().encode(oldResponse)).roomNotes == nil)
        let oldChunk = try JSONDecoder().decode(RoomNotesChunk.self, from: JSONEncoder().encode(RoomNotesChunk(revision: UUID(), offset: 0, total: 2, data: Data("[]".utf8))))
        #expect(oldChunk.snapshotID == nil)
    }

    @Test("Notes diagnostics contain operation and Room identity without payloads")
    func redactedDiagnostics() {
        let room = UUID()
        let note = RoomNote(id: UUID(), text: "SECRET_IMPORT", createdAt: .distantPast, updatedAt: .distantPast)
        let operations: [ManageRoomNotes.Operation] = [
            .list, .read(offset: 10, revision: UUID()),
            .catalog(offset: 0, revision: nil), .content(id: note.id, contentID: "SECRET_HASH", offset: 0), .thumbnail(id: note.id, imageID: "SECRET_HASH"),
            .save(id: UUID(), text: "SECRET_NEW", expectedText: "SECRET_OLD"),
            .delete(id: UUID()), .importLegacy([note]),
            .setStatus(id: note.id, status: .pendingAcceptance),
            .importChunk(transferID: UUID(), offset: 0, total: 12, data: Data("SECRET_CHUNK".utf8)),
            .synchronize(knownContentIDs: [note.id: "SECRET_HASH"]),
            .readChanges(offset: 10, revision: UUID(), snapshotID: UUID()),
            .savePatch(id: note.id, patch: .init(content: .init(text: "SECRET_NEW"), original: nil), expectedContentID: "SECRET_HASH"),
        ]
        let names = ["list", "read", "catalog", "content", "thumbnail", "save", "delete", "importLegacy", "setStatus", "importChunk", "synchronize", "readChanges", "savePatch"]
        for (operation, name) in zip(operations, names) {
            let summary = ManageRoomNotes(roomID: room, operation: operation).commandType.diagnosticDescription
            #expect(summary == "manageRoomNotes.\(name) roomID=\(room.uuidString)")
            for secret in ["SECRET_NEW", "SECRET_OLD", "SECRET_IMPORT", "SECRET_CHUNK", "SECRET_HASH"] {
                #expect(!summary.contains(secret))
            }
        }
        let paste = CommandType.pasteTerminalText(.init(text: "SECRET_PASTE"))
        #expect(paste.diagnosticDescription == "pasteTerminalText")
        let images = CommandType.sendDroppedFiles(.init(files: [.init(name: "SECRET_NOTE_IMAGE", data: Data("SECRET_NOTE_BYTES".utf8))]))
        #expect(images.diagnosticDescription == "sendDroppedFiles count=1")
        let ordinary = CommandType.markHandled(.init())
        #expect(ordinary.diagnosticDescription == String(describing: ordinary))
    }

    @Test("Old Hosts omit note capability; paired snapshots retain the revision")
    func stateCompatibility() throws {
        let revision = UUID()
        let old = SessionStateMessage(pairId: "old", paneStates: [:])
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(old)).roomNotesRevision == nil)
        #expect(old.supportsRoomNoteImages == nil)
        #expect(old.supportsRoomNoteCompletion == nil)
        #expect(old.supportsRoomNoteStatus == nil)
        #expect(old.supportsRoomNoteDates == nil)
        #expect(old.supportsRoomNoteSync == nil)
        #expect(old.supportsRoomNoteCatalog == nil)
        let state = SessionStateMessage(pairId: "host", paneStates: [:], roomNotesRevision: revision, supportsRoomNoteImages: true, supportsRoomNoteCompletion: true, supportsRoomNoteStatus: true, supportsRoomNoteDates: true, supportsRoomNoteSync: true, supportsRoomNoteCatalog: true)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state)).roomNotesRevision == revision)
        #expect(state.withPairId("viewer").roomNotesRevision == revision)
        #expect(state.withPairId("viewer").supportsRoomNoteImages == true)
        #expect(state.withPairId("viewer").supportsRoomNoteCompletion == true)
        #expect(state.withPairId("viewer").supportsRoomNoteStatus == true)
        #expect(state.withPairId("viewer").supportsRoomNoteDates == true)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state)).supportsRoomNoteDates == true)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state)).supportsRoomNoteStatus == true)
        #expect(state.withPairId("viewer").supportsRoomNoteSync == true)
        #expect(state.withPairId("viewer").supportsRoomNoteCatalog == true)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state)).supportsRoomNoteCatalog == true)
        let thumbnail = RoomNotesReply.thumbnail(imageID: "image-hash", image: .init(data: Data([1, 2, 3]), format: .jpeg))
        #expect(try JSONDecoder().decode(RoomNotesReply.self, from: JSONEncoder().encode(thumbnail)) == thumbnail)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state)).supportsRoomNoteSync == true)
    }
}
