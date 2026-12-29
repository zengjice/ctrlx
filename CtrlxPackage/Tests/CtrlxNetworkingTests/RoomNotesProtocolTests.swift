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

    @Test("Document size validation accounts for default JSON slash escaping in Base64 images")
    func imageSlashEscapingRespectsDefaultJSONLimit() throws {
        // Uniform pseudo-random bytes matching two ~6.23 MiB PNGs + newline: raw Base64
        // fits under 16 MiB, while default JSONEncoder's "\/" escaping exceeds 16 MiB.
        var state: UInt32 = 0x12345678
        var bytes = Data(count: 6_228_827)
        bytes.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for index in 0..<raw.count {
                state = 1_664_525 &* state &+ 1_013_904_223
                ptr[index] = UInt8(truncatingIfNeeded: state >> 24)
            }
        }
        let randomImage = RoomNoteImage(data: bytes, format: .png)
        let oversized = RoomNoteContent(blocks: [.image(randomImage), .text("\n"), .image(randomImage)])
        #expect(try JSONEncoder().encode(oversized).count > 16 * 1_024 * 1_024)
        #expect(throws: RoomNotesWire.Failure.self) { try oversized.validate() }

        // Slightly smaller images still trip the conservative upper bound (> 16 MiB)
        // and fall back to exact encoding, which succeeds when within 16 MiB.
        let legalImage = RoomNoteImage(data: bytes.prefix(6_050_000), format: .png)
        let legal = RoomNoteContent(blocks: [.image(legalImage), .text("\n"), .image(legalImage)])
        let legalEncodedCount = try JSONEncoder().encode(legal).count
        #expect(legalEncodedCount <= 16 * 1_024 * 1_024)
        #expect(legalEncodedCount > 15 * 1_024 * 1_024)
        try legal.validate()
    }

    @Test("Room notes commands and snapshots round-trip over the existing wire")
    func roundTrip() throws {
        let room = UUID()
        let note = RoomNote(id: UUID(), text: "  A thought 👩🏽‍💻\n", createdAt: .distantPast, updatedAt: .distantFuture)
        let operations: [ManageRoomNotes.Operation] = [.list, .catalog(offset: 0, revision: nil), .content(id: note.id, contentID: note.content.contentID, offset: 0), .thumbnail(id: note.id, imageID: "image-hash"), .synchronize(knownContentIDs: [note.id: note.content.contentID]), .readChanges(offset: 10, revision: UUID(), snapshotID: UUID()), .savePatch(id: note.id, patch: .init(content: note.content, original: nil), expectedContentID: nil), .save(id: note.id, text: note.text, expectedText: nil), .setCompleted(id: note.id, completed: true), .setCompleted(id: note.id, completed: false), .setStatus(id: note.id, status: .pendingAcceptance), .setStatus(id: note.id, status: .done), .setStatus(id: note.id, status: .active), .setPinned(id: note.id, pinned: true), .setPinned(id: note.id, pinned: false), .delete(id: note.id), .importLegacy([note])]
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
            .setPinned(id: note.id, pinned: true),
            .importChunk(transferID: UUID(), offset: 0, total: 12, data: Data("SECRET_CHUNK".utf8)),
            .synchronize(knownContentIDs: [note.id: "SECRET_HASH"]),
            .readChanges(offset: 10, revision: UUID(), snapshotID: UUID()),
            .savePatch(id: note.id, patch: .init(content: .init(text: "SECRET_NEW"), original: nil), expectedContentID: "SECRET_HASH"),
        ]
        let names = ["list", "read", "catalog", "content", "thumbnail", "save", "delete", "importLegacy", "setStatus", "setPinned", "importChunk", "synchronize", "readChanges", "savePatch"]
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
        #expect(old.supportsRoomNotePinning == nil)
        #expect(old.supportsRoomNoteSync == nil)
        #expect(old.supportsRoomNoteCatalog == nil)
        let state = SessionStateMessage(pairId: "host", paneStates: [:], roomNotesRevision: revision, supportsRoomNoteImages: true, supportsRoomNoteCompletion: true, supportsRoomNoteStatus: true, supportsRoomNoteDates: true, supportsRoomNotePinning: true, supportsRoomNoteSync: true, supportsRoomNoteCatalog: true)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state)).roomNotesRevision == revision)
        #expect(state.withPairId("viewer").roomNotesRevision == revision)
        #expect(state.withPairId("viewer").supportsRoomNoteImages == true)
        #expect(state.withPairId("viewer").supportsRoomNoteCompletion == true)
        #expect(state.withPairId("viewer").supportsRoomNoteStatus == true)
        #expect(state.withPairId("viewer").supportsRoomNoteDates == true)
        #expect(state.withPairId("viewer").supportsRoomNotePinning == true)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state)).supportsRoomNoteDates == true)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state)).supportsRoomNotePinning == true)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state)).supportsRoomNoteStatus == true)
        #expect(state.withPairId("viewer").supportsRoomNoteSync == true)
        #expect(state.withPairId("viewer").supportsRoomNoteCatalog == true)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state)).supportsRoomNoteCatalog == true)
        let thumbnail = RoomNotesReply.thumbnail(imageID: "image-hash", image: .init(data: Data([1, 2, 3]), format: .jpeg))
        #expect(try JSONDecoder().decode(RoomNotesReply.self, from: JSONEncoder().encode(thumbnail)) == thumbnail)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state)).supportsRoomNoteSync == true)
    }

    @Test("Room note reads use parallel disposable transport keys while thumbnails stay background")
    func transportSchedulingAndWireCompatibility() throws {
        let roomA = UUID(), roomB = UUID(), noteID = UUID()
        let catalog = CommandMessage(paneId: "", command: ManageRoomNotes(roomID: roomA, operation: .catalog(offset: 0, revision: nil)).commandType)
        let content = CommandMessage(paneId: "", command: ManageRoomNotes(roomID: roomA, operation: .content(id: noteID, contentID: "hash", offset: 0)).commandType)
        let thumbnail = CommandMessage(paneId: "", command: ManageRoomNotes(roomID: roomA, operation: .thumbnail(id: noteID, imageID: "img")).commandType)
        let statusA = CommandMessage(paneId: "", command: ManageRoomNotes(roomID: roomA, operation: .setStatus(id: noteID, status: .done), returnCatalog: true).commandType)
        let statusB = CommandMessage(paneId: "", command: ManageRoomNotes(roomID: roomB, operation: .setStatus(id: noteID, status: .done), returnCatalog: true).commandType)

        #expect(catalog.isDisposableRead)
        #expect(content.isDisposableRead)
        #expect(thumbnail.isDisposableRead)
        #expect(!statusA.isDisposableRead)

        #expect(WebSocketMessage.command(catalog).trafficClass == .interactive)
        #expect(WebSocketMessage.command(content).trafficClass == .interactive)
        #expect(WebSocketMessage.command(thumbnail).trafficClass == .background)
        #expect(WebSocketMessage.command(statusA).trafficClass == .interactive)

        let thumbReply = CommandResponseMessage(commandId: thumbnail.id, success: true, roomNotes: .thumbnail(imageID: "img", image: nil))
        let chunkReply = CommandResponseMessage(commandId: catalog.id, success: true, roomNotes: .chunk(.init(revision: UUID(), offset: 0, total: 2, data: Data("[]".utf8))))
        #expect(WebSocketMessage.commandResponse(thumbReply).trafficClass == .background)
        #expect(WebSocketMessage.commandResponse(chunkReply).trafficClass == .interactive)

        #expect(WebSocketMessage.command(catalog).transportOrderingKey == "read:\(catalog.id.uuidString)")
        #expect(WebSocketMessage.command(content).transportOrderingKey == "read:\(content.id.uuidString)")
        #expect(WebSocketMessage.command(thumbnail).transportOrderingKey == "read:\(thumbnail.id.uuidString)")
        #expect(WebSocketMessage.command(statusA).transportOrderingKey == "notes:\(roomA.uuidString)")
        #expect(WebSocketMessage.command(statusB).transportOrderingKey == "notes:\(roomB.uuidString)")
        #expect(WebSocketMessage.command(statusA).transportOrderingKey != WebSocketMessage.command(statusB).transportOrderingKey)

        // Omitting `returnCatalog` keeps legacy payloads untouched; explicit `true` round-trips.
        let legacyEncoded = try JSONEncoder().encode(ManageRoomNotes(roomID: roomA, operation: .setStatus(id: noteID, status: .done)))
        #expect(!String(decoding: legacyEncoded, as: UTF8.self).contains("returnCatalog"))
        let inlineRequest = ManageRoomNotes(roomID: roomA, operation: .setStatus(id: noteID, status: .done), returnCatalog: true)
        let decodedInline = try JSONDecoder().decode(ManageRoomNotes.self, from: JSONEncoder().encode(inlineRequest))
        #expect(decodedInline == inlineRequest)

        // Single-pass summaryIdentity matches separate contentID / first-image digest.
        let img1 = RoomNoteImage(data: Data([1, 2, 3, 4]), format: .png)
        let img2 = RoomNoteImage(data: Data([5, 6, 7, 8]), format: .jpeg)
        let multi = RoomNoteContent(blocks: [.text("hello"), .image(img1), .image(img2)])
        let identity = multi.summaryIdentity()
        #expect(identity.contentID == multi.contentID)
        #expect(identity.imageID == img1.contentID)
        let textOnly = RoomNoteContent(text: "plain")
        #expect(textOnly.summaryIdentity().imageID == nil)

        // Fast-path validate allows normal chunks and still rejects oversized save commands.
        try RoomNotesWire.validate(ManageRoomNotes(roomID: roomA, operation: .writeChunk(transferID: UUID(), offset: 0, total: RoomNotesWire.chunkBytes, data: Data(repeating: 0x41, count: RoomNotesWire.chunkBytes))))
        #expect(throws: RoomNotesWire.Failure.self) {
            try RoomNotesWire.validate(ManageRoomNotes(roomID: roomA, operation: .save(id: noteID, text: String(repeating: "a", count: RoomNotesWire.maximumMessageBytes), expectedText: nil)))
        }
    }
}
