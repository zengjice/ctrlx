import CtrlxCommon
import CtrlxNetworking
import Foundation

/// Hashing, image decoding and JSON encoding must not block terminal input on the UI actor.
actor RoomNotesReadCache {
    private struct Entry {
        let key: String
        let content: RoomNoteContent?
        let data: Data
        var bytes: Int {
            data.count + (content?.images.reduce(0) { $0 + $1.data.count } ?? 0)
        }
    }

    private var entries: [Entry] = []

    func catalog(_ notes: [RoomNote], roomID: UUID, revision: UUID) throws -> Data {
        let key = "catalog:\(roomID):\(revision)"
        if let cached = cached(key) {
            return cached.data
        }
        let data = try encoder().encode(notes.map(RoomNoteSummary.init))
        store(.init(key: key, content: nil, data: data))
        return data
    }

    func content(_ content: RoomNoteContent, id: String) throws -> Data {
        let key = "content:\(id)"
        if let cached = cached(key), cached.content == content {
            return cached.data
        }
        guard content.contentID == id else { throw RoomNotesWire.Failure("This note changed. Reopen it from the notes list.") }
        let data = try encoder().encode(content)
        store(.init(key: key, content: content, data: data))
        return data
    }

    func thumbnail(_ image: RoomNoteImage, id: String) async throws -> RoomNoteImage? {
        let key = "thumbnail:\(id)"
        guard image.contentID == id else { throw RoomNotesWire.Failure("This note image changed. Refresh Notes to try again.") }
        if let cached = cached(key) {
            return cached.data.isEmpty ? nil : .init(data: cached.data, format: .jpeg)
        }
        let data = await image.makePreview()?.data ?? Data()
        try Task.checkCancellation()
        store(.init(key: key, content: nil, data: data))
        return data.isEmpty ? nil : .init(data: data, format: .jpeg)
    }

    private func cached(_ key: String) -> Entry? {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry
    }

    private func store(_ entry: Entry) {
        let budget = 64 * 1_024 * 1_024
        entries.removeAll { $0.key == entry.key }
        guard entry.bytes <= budget else { return }
        while !entries.isEmpty, entries.count >= 32 || entries.reduce(0, { $0 + $1.bytes }) + entry.bytes > budget {
            entries.removeFirst()
        }
        entries.append(entry)
    }

    private func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
