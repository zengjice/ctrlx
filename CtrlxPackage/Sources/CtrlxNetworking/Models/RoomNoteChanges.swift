import Crypto
import Foundation

public extension RoomNoteImage {
    var contentID: String {
        var hash = SHA256()
        RoomNoteDigest.append(Data(format.rawValue.utf8), tag: 0, to: &hash)
        RoomNoteDigest.append(data, tag: 1, to: &hash)
        return RoomNoteDigest.finish(hash)
    }
}

public extension RoomNoteContent {
    /// Computes the content digest and optional first-image digest in a single
    /// pass so catalog generation never hashes the same image twice.
    func summaryIdentity() -> (contentID: String, imageID: String?) {
        var hash = SHA256()
        var firstImageID: String?
        for block in blocks {
            switch block {
            case let .text(text): RoomNoteDigest.append(Data(text.utf8), tag: 0, to: &hash)
            case let .image(image):
                let id = image.contentID
                if firstImageID == nil {
                    firstImageID = id
                }
                RoomNoteDigest.append(Data(id.utf8), tag: 1, to: &hash)
            }
        }
        return (RoomNoteDigest.finish(hash), firstImageID)
    }

    var contentID: String {
        summaryIdentity().contentID
    }
}

private enum RoomNoteDigest {
    static func append(_ data: Data, tag: UInt8, to hash: inout SHA256) {
        hash.update(data: Data([tag]))
        var length = UInt64(data.count).bigEndian
        withUnsafeBytes(of: &length) { hash.update(data: Data($0)) }
        hash.update(data: data)
    }

    static func finish(_ hash: SHA256) -> String {
        hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// A complete ordered catalog, omitting only bodies the requesting Viewer has.
public struct RoomNoteChange: Codable, Equatable, Sendable {
    public let note: RoomNote
    public let unchangedContentID: String?

    public init(note: RoomNote, knownContentID: String?) {
        if let knownContentID, knownContentID == note.content.contentID {
            var metadata = note
            metadata.text = ""
            metadata.richContent = nil
            self.note = metadata
            self.unchangedContentID = knownContentID
        } else {
            self.note = note
            self.unchangedContentID = nil
        }
    }

    public func restoringContent(from cached: RoomNote?) throws -> RoomNote {
        guard let unchangedContentID else { return note }
        guard
            note.text.isEmpty, note.richContent == nil,
            let cached, cached.id == note.id, cached.content.contentID == unchangedContentID else {
            throw RoomNotesWire.Failure("The cached note changed. Refresh Notes to load its current content.")
        }
        var result = note
        result.text = cached.text
        result.richContent = cached.richContent
        return result
    }
}

/// References are confined to images already present in this same note.
public struct RoomNoteContentPatch: Codable, Equatable, Sendable {
    public enum Block: Codable, Equatable, Sendable {
        case text(String)
        case image(RoomNoteImage)
        case storedImage(String)
    }

    public let blocks: [Block]

    public init(content: RoomNoteContent, original: RoomNoteContent?) {
        let stored = Set(original?.images.map(\.contentID) ?? [])
        self.blocks = content.blocks.map { block in
            switch block {
            case let .text(text): return .text(text)
            case let .image(image):
                let id = image.contentID
                return stored.contains(id) ? .storedImage(id) : .image(image)
            }
        }
    }

    public func materialize(from original: RoomNoteContent?) throws -> RoomNoteContent {
        let images = Dictionary((original?.images ?? []).map { ($0.contentID, $0) }, uniquingKeysWith: { first, _ in first })
        return try RoomNoteContent(blocks: blocks.map {
            switch $0 {
            case let .text(text): .text(text)
            case let .image(image): .image(image)
            case let .storedImage(id):
                if let image = images[id] {
                    .image(image)
                } else {
                    throw RoomNotesWire.Failure("A note image changed on another device. Reopen the note before editing.")
                }
            }
        })
    }
}
