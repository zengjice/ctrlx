import CtrlxNetworking
import Foundation

/// Large image bodies stay off the UI actor during hashing and serialization.
package enum RoomNotesCoding {
    @concurrent
    package static func summaries(_ notes: [RoomNote]) async -> [RoomNoteSummary] {
        notes.map(RoomNoteSummary.init)
    }

    @concurrent
    package static func catalog(_ data: Data) async throws -> [RoomNoteSummary] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let summaries = try decoder.decode([RoomNoteSummary].self, from: data)
        guard Set(summaries.map(\.id)).count == summaries.count else { throw RoomNotesWire.Failure("The Host returned duplicate notes.") }
        return summaries
    }

    @concurrent
    package static func content(_ data: Data, summary: RoomNoteSummary) async throws -> RoomNote {
        let content = try JSONDecoder().decode(RoomNoteContent.self, from: data)
        guard content.contentID == summary.contentID else { throw RoomNotesWire.Failure("This note changed. Reopen it from the notes list.") }
        return summary.restoring(content)
    }

    @concurrent
    package static func synchronize(_ known: [RoomNote]) async -> ManageRoomNotes.Operation {
        .synchronize(knownContentIDs: Dictionary(known.prefix(RoomNotesWire.maximumKnownContentIDs).map { ($0.id, $0.content.contentID) }, uniquingKeysWith: { first, _ in first }))
    }

    @concurrent
    package static func encodeWrite(_ operation: ManageRoomNotes.Operation, incremental: Bool) async throws -> Data {
        guard case let .saveContent(id, content, original) = operation else { throw RoomNotesWire.Failure("Invalid note write.") }
        try content.validate()
        let write: ManageRoomNotes.Operation = incremental
            ? .savePatch(id: id, patch: .init(content: content, original: original), expectedContentID: original?.contentID)
            : operation
        return try JSONEncoder().encode(write)
    }

    @concurrent
    package static func encodeImport(_ notes: [RoomNote]) async throws -> Data {
        try RoomNotesWire.encode(notes)
    }

    @concurrent
    package static func candidates(after operation: ManageRoomNotes.Operation, known: [RoomNote]) async -> [RoomNote] {
        var notes = known
        let id: UUID, content: RoomNoteContent
        switch operation {
        case let .saveContent(noteID, body, _): id = noteID
            content = body
        case let .save(noteID, text, _): id = noteID
            content = .init(text: text)
        case let .importLegacy(imported):
            let existing = Set(known.map(\.id))
            return known + imported.filter { !existing.contains($0.id) }
        case let .delete(noteID): return known.filter { $0.id != noteID }
        default: return known
        }
        var note = notes.first { $0.id == id } ?? .init(id: id, text: "", createdAt: .distantPast, updatedAt: .distantPast)
        note.text = content.plainText
        note.richContent = content.images.isEmpty ? nil : content
        notes.removeAll { $0.id == id }
        notes.insert(note, at: 0)
        return notes
    }

    @concurrent
    package static func decode(_ data: Data, incremental: Bool, known: [RoomNote]) async throws -> [RoomNote] {
        guard incremental else {
            let notes = try RoomNotesWire.decode(data)
            guard Set(notes.map(\.id)).count == notes.count else { throw RoomNotesWire.Failure("The Host returned duplicate notes.") }
            return notes
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let changes = try decoder.decode([RoomNoteChange].self, from: data)
        guard Set(changes.map(\.note.id)).count == changes.count else { throw RoomNotesWire.Failure("The Host returned duplicate notes.") }
        let cached = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return try changes.map { try $0.restoringContent(from: cached[$0.note.id]) }
    }
}
