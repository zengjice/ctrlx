import CoreGraphics
import CtrlxNetworking
import Dependencies
import DependenciesMacros
import Foundation
import ImageIO
import UniformTypeIdentifiers

@DependencyClient
package struct RoomNoteThumbnailClient: Sendable {
    package var render: @Sendable (RoomNoteImage) async -> Data? = { _ in nil }
    package var decodeImage: @Sendable (RoomNoteImage) async -> CGImage? = { _ in nil }
    package var preview: @Sendable (RoomNoteImage) async -> RoomNoteImage? = { _ in nil }
}

extension RoomNoteThumbnailClient: DependencyKey {
    package static let liveValue = Self(
        render: renderThumbnail,
        decodeImage: decodeThumbnailCGImage,
        preview: { await $0.makePreview() }
    )
    package static let testValue = liveValue

    @concurrent
    private static func decodeThumbnailCGImage(_ image: RoomNoteImage) async -> CGImage? {
        guard
            !Task.isCancelled,
            let source = CGImageSourceCreateWithData(image.data as CFData, nil),
            let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 400,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary),
            !Task.isCancelled else { return nil }
        return preview
    }

    @concurrent
    private static func renderThumbnail(_ image: RoomNoteImage) async -> Data? {
        guard let preview = await decodeThumbnailCGImage(image) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, preview, nil)
        guard CGImageDestinationFinalize(destination), !Task.isCancelled else { return nil }
        return data as Data
    }
}

public extension RoomNoteImage {
    /// The same bounded preview is used for Host reads and legacy Viewer caches.
    @concurrent
    func makePreview() async -> RoomNoteImage? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        for size in [400, 200] {
            guard
                let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: size,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                ] as CFDictionary) else { return nil }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, preview, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
            if CGImageDestinationFinalize(destination), data.length <= 96 * 1_024, !Task.isCancelled {
                return .init(data: data as Data, format: .jpeg)
            }
        }
        return nil
    }
}
