import CtrlxNetworking
import Dependencies
import DependenciesMacros
import Foundation
import UniformTypeIdentifiers
#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

@DependencyClient
struct RoomNoteClipboardClient: Sendable {
    var hasContent: @MainActor @Sendable () -> Bool = { false }
    var read: @MainActor @Sendable () throws -> RoomNoteContent? = { nil }
    var write: @MainActor @Sendable (_ content: RoomNoteContent) throws -> Void
}

public extension ClipboardClient {
    /// Rich note copies deliberately retain their text fallback. Read attachments
    /// before that fallback when pasting into a task or terminal composer.
    @MainActor
    func imageNoteContent() throws -> RoomNoteContent? {
        guard
            let content = try RoomNoteClipboardClient.decode(
                custom: getData(RoomNoteClipboardClient.contentType),
                rtfd: getData(UTType.flatRTFD.identifier), image: { nil }
            ), !content.images.isEmpty else { return nil }
        return content
    }
}

extension RoomNoteClipboardClient: DependencyKey {
    static let testValue = RoomNoteClipboardClient()
    static let contentType = "com.gravtice.ctrlx.room-note-content"

    static var liveValue: Self {
        @Dependency(ClipboardClient.self) var clipboard
        let source = clipboard
        return Self(
            hasContent: {
                source.hasImage() || source.hasDataTypes([contentType, UTType.flatRTFD.identifier, UTType.utf8PlainText.identifier, UTType.plainText.identifier])
            },
            read: {
                let custom = source.hasDataTypes([contentType]) ? source.getData(contentType) : nil
                let rtfd = custom == nil && source.hasDataTypes([UTType.flatRTFD.identifier]) ? source.getData(UTType.flatRTFD.identifier) : nil
                return try decode(
                    custom: custom,
                    rtfd: rtfd,
                    image: { source.hasImage() ? source.getImage()?.data : nil }
                ) ?? source.getString().map { RoomNoteContent(text: $0) }
            },
            write: { content in
                try source.setItems(representations(content))
            }
        )
    }

    @MainActor
    static func decode(custom: Data?, rtfd: Data?, image: () -> Data?) throws -> RoomNoteContent? {
        if let custom {
            let content = try JSONDecoder().decode(RoomNoteContent.self, from: custom)
            if !content.images.isEmpty {
                try content.validate()
            }
            return content
        }
        if let rtfd {
            let attributed = try NSAttributedString(data: rtfd, options: [.documentType: NSAttributedString.DocumentType.rtfd], documentAttributes: nil)
            let content = try RoomNoteRichText.content(attributed)
            if !content.images.isEmpty {
                try content.validate()
            }
            return content
        }
        if let data = image() {
            return try .init(blocks: [.image(RoomNoteRichText.image(data))])
        }
        return nil
    }

    @MainActor
    static func representations(_ content: RoomNoteContent) throws -> [String: Data] {
        guard !content.images.isEmpty else { return [UTType.utf8PlainText.identifier: Data(content.plainText.utf8)] }
        try content.validate()
        let attributed = RoomNoteRichText.attributed(content, forClipboard: true)
        var result = try [
            contentType: JSONEncoder().encode(content),
            UTType.utf8PlainText.identifier: Data(content.plainText.utf8),
            UTType.flatRTFD.identifier: attributed.data(from: .init(location: 0, length: attributed.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]),
        ]
        if content.blocks.count == 1, case let .image(image) = content.blocks[0] {
            result[image.format == .png ? UTType.png.identifier : UTType.jpeg.identifier] = image.data
        }
        return result
    }
}
