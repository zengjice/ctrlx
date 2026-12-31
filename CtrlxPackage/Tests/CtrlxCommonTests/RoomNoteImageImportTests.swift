import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import CtrlxCommon
@testable import CtrlxCore

@MainActor
struct RoomNoteImageImportTests {
    private func png() throws -> Data {
        try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
    }

    @Test("Selected files reuse image preparation and preserve existing note blocks", arguments: ["file", "image", "tiff"], [false, true])
    func appendImages(source: String, empty: Bool) async throws {
        let png = try png()
        let imageSource = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let pixels = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        let data = NSMutableData()
        let type = source == "tiff" ? UTType.tiff : .jpeg
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, pixels, nil)
        try #require(CGImageDestinationFinalize(destination))
        let bytes = data as Data, id = UUID(), closed = LockIsolated(false)
        let url = URL(fileURLWithPath: "/fixtures/note-image.\(type.preferredFilenameExtension ?? "jpg")")
        let original = empty ? RoomNoteContent() : RoomNoteContent(blocks: [.text("Keep this draft"), .image(.init(data: png, format: .png)), .text(" and its images")])
        let result = try await withDependencies {
            $0[FileBrowserUploadReader.self] = .init(
                open: {
                    #expect($0 == url && source != "image")
                    return .init(id: id, name: url.lastPathComponent, size: bytes.count)
                }, read: { _ in bytes }, finish: { _ in "verified" }, close: { _ in closed.setValue(true) }
            )
        } operation: {
            let selected: AgentWorkflowImageSource = source == "image" ? .image(.init(data: bytes, format: .jpeg)) : .file(url)
            return try await RoomNoteImageImport(editorID: UUID(), sources: [.image(.init(data: png, format: .png)), selected]).adding(to: original)
        }
        #expect(result.plainText.hasPrefix(original.plainText))
        #expect(result.images.count == original.images.count + 2)
        #expect(result.images[original.images.count].data == png)
        let last = try #require(result.images.last)
        #expect(last.format == (source == "tiff" ? .png : .jpeg))
        if source != "tiff" {
            #expect(last.data == bytes)
        }
        #expect(try RoomNoteRichText.content(RoomNoteRichText.attributed(result)) == result)
        #expect(closed.value == (source != "image"))
        try result.validate()
    }

    @Test("A failed image rejects the batch without changing the note")
    func failedBatch() async throws {
        let original = RoomNoteContent(text: "Keep the draft")
        let request = try RoomNoteImageImport(editorID: UUID(), sources: [
            .image(.init(data: png(), format: .png)),
            .image(.init(data: Data("not an image".utf8), format: .png)),
        ])
        var draft = original
        do {
            draft = try await request.adding(to: draft)
            Issue.record("An invalid image must not insert a partial batch")
        } catch { #expect(error is AgentWorkflowError) }
        #expect(draft == original)
    }

    @Test("Imported images obey both note and image size limits", arguments: [false, true])
    func sizeLimits(oversizedImage: Bool) async throws {
        let image = RoomNoteImage(data: Data(repeating: 1, count: RoomNoteImage.maximumBytes + (oversizedImage ? 1 : 0)), format: .png)
        let original = oversizedImage ? RoomNoteContent(text: "Keep this text") : RoomNoteContent(blocks: [.image(image)])
        await #expect(throws: RoomNotesWire.Failure.self) {
            try await RoomNoteImageImport.appending(image, to: original)
        }
    }

    @Test("Cancelling an import prevents later image insertion")
    func cancelledBatch() async throws {
        let bytes = try png()
        let request = RoomNoteImageImport(editorID: UUID(), sources: [.image(.init(data: bytes, format: .png))])
        let task = Task { try await request.adding(to: .init(text: "Keep the draft")) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
