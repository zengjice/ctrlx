import Foundation

/// Ordered plain text and inline images; no device-local file paths cross the wire.
public struct RoomNoteContent: Codable, Equatable, Sendable {
    public enum Block: Codable, Equatable, Sendable {
        case text(String)
        case image(RoomNoteImage)
    }

    public var blocks: [Block]

    public init(blocks: [Block]) {
        self.blocks = blocks
    }

    public init(text: String = "") {
        self.blocks = text.isEmpty ? [] : [.text(text)]
    }

    public var isEmpty: Bool {
        blocks.allSatisfy {
            if case let .text(text) = $0 {
                return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }
    }

    public var images: [RoomNoteImage] {
        blocks.compactMap {
            if case let .image(image) = $0 {
                return image
            }
            return nil
        }
    }

    /// A readable fallback for old Viewers and plain-text clipboard consumers.
    public var plainText: String {
        blocks.map {
            if case let .text(text) = $0 {
                return text
            }
            return "[Image]"
        }.joined()
    }

    public func validate() throws {
        guard !isEmpty else { throw RoomNotesWire.Failure("A note cannot be empty.") }
        let limit = 16 * 1_024 * 1_024
        var minimumBytes = 0
        var upperBoundBytes = 32
        for block in blocks {
            switch block {
            case let .text(text):
                let count = text.utf8.count
                minimumBytes += count
                guard minimumBytes <= limit else {
                    throw RoomNotesWire.Failure("This note is too large. Keep its images in separate notes; the draft has been kept.")
                }
                upperBoundBytes += count * 6 + 32
            case let .image(image):
                let base64 = (image.data.count + 2) / 3 * 4
                minimumBytes += base64
                guard minimumBytes <= limit else {
                    throw RoomNotesWire.Failure("This note is too large. Keep its images in separate notes; the draft has been kept.")
                }
                // Default JSONEncoder escapes "/" in Base64 as "\/" (up to 2 bytes per char).
                upperBoundBytes += base64 * 2 + 64
            }
        }
        for image in images {
            guard !image.data.isEmpty, image.data.count <= RoomNoteImage.maximumBytes else {
                throw RoomNotesWire.Failure("Each note image must be no larger than 8 MiB. The draft has been kept.")
            }
        }
        if upperBoundBytes > limit {
            guard try JSONEncoder().encode(self).count <= limit else {
                throw RoomNotesWire.Failure("This note is too large. Keep its images in separate notes; the draft has been kept.")
            }
        }
    }
}

public struct RoomNoteImage: Codable, Equatable, Sendable {
    public enum Format: String, Codable, Sendable { case png, jpeg }
    public static let maximumBytes = 8 * 1_024 * 1_024
    public let data: Data
    public let format: Format

    public init(data: Data, format: Format) {
        self.data = data
        self.format = format
    }
}
