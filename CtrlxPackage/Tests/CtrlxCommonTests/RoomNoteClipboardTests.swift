import CtrlxNetworking
import Dependencies
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import CtrlxCommon

@MainActor
struct RoomNoteClipboardTests {
    private func samplePNG() throws -> Data {
        try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
    }

    @Test("Plain-text clipboard read skips custom, RTFD, and image reads when absent")
    func plainTextReadSkipsAbsentRichTypes() throws {
        let getDataTypes = LockIsolated<[String]>([])
        let getImageCalls = LockIsolated(0)
        var clipboard = ClipboardClient.previewValue
        clipboard.setString("PASTE-中文-123🙂")
        let baseGetData = clipboard.getData
        let baseGetImage = clipboard.getImage
        clipboard.getData = { type in
            getDataTypes.withValue { $0.append(type) }
            return baseGetData(type)
        }
        clipboard.getImage = {
            getImageCalls.withValue { $0 += 1 }
            return baseGetImage()
        }

        let client = withDependencies { $0[ClipboardClient.self] = clipboard } operation: {
            RoomNoteClipboardClient.liveValue
        }
        #expect(client.hasContent())
        let read = try client.read()
        #expect(read == RoomNoteContent(text: "PASTE-中文-123🙂"))
        #expect(getDataTypes.value.isEmpty)
        #expect(getImageCalls.value == 0)
    }

    @Test("Clipboard read preserves priority: custom > RTFD > image > plain text")
    func readPriorityPreserved() throws {
        let png = try samplePNG()
        let rich = RoomNoteContent(blocks: [
            .text("头👩🏽‍💻"),
            .image(RoomNoteImage(data: png, format: .png)),
            .text("尾"),
        ])

        // 1. Custom representation wins over RTFD/plain text
        let customClip = ClipboardClient.previewValue
        let customClient = withDependencies { $0[ClipboardClient.self] = customClip } operation: {
            RoomNoteClipboardClient.liveValue
        }
        try customClient.write(rich)
        #expect(try customClient.read() == rich)

        // 2. RTFD fallback when custom type is absent
        let reps = try RoomNoteClipboardClient.representations(rich)
        var rtfdOnlyReps = reps
        rtfdOnlyReps.removeValue(forKey: RoomNoteClipboardClient.contentType)
        let rtfdClip = ClipboardClient.previewValue
        try rtfdClip.setItems(rtfdOnlyReps)
        let rtfdClient = withDependencies { $0[ClipboardClient.self] = rtfdClip } operation: {
            RoomNoteClipboardClient.liveValue
        }
        let decodedRTFD = try #require(try rtfdClient.read())
        #expect(decodedRTFD.plainText == rich.plainText)
        #expect(decodedRTFD.images.count == 1)

        // 3. Raw image fallback when only image is present
        let rawImageClip = ClipboardClient(
            getString: { "ignored text" },
            setString: { _ in },
            clear: { },
            setRichText: { _, _ in },
            setFileURL: { _ in },
            hasImage: { true },
            getImage: { ClipboardImage(data: png, format: .png) },
            setImage: { _ in },
            hasDataTypes: { _ in false },
            getData: { _ in nil },
            setItems: { _ in }
        )
        let imageClient = withDependencies { $0[ClipboardClient.self] = rawImageClip } operation: {
            RoomNoteClipboardClient.liveValue
        }
        let decodedImg = try #require(try imageClient.read())
        #expect(decodedImg.images == [RoomNoteImage(data: png, format: .png)])

        // 4. public.plain-text without public.utf8-plain-text reports hasContent and reads string
        let plainOnlyClip = ClipboardClient(
            getString: { "Plain UTF16/Text" },
            setString: { _ in },
            clear: { },
            setRichText: { _, _ in },
            setFileURL: { _ in },
            hasImage: { false },
            getImage: { nil },
            setImage: { _ in },
            hasDataTypes: { $0.contains(UTType.plainText.identifier) },
            getData: { _ in nil },
            setItems: { _ in }
        )
        let plainClient = withDependencies { $0[ClipboardClient.self] = plainOnlyClip } operation: {
            RoomNoteClipboardClient.liveValue
        }
        #expect(plainClient.hasContent())
        #expect(try plainClient.read() == RoomNoteContent(text: "Plain UTF16/Text"))
    }
}
