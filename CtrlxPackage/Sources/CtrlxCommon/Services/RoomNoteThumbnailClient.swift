import CtrlxNetworking
import Dependencies
import DependenciesMacros
import Foundation
import ImageIO
import UniformTypeIdentifiers

@DependencyClient
struct RoomNoteThumbnailClient: Sendable {
    var render: @Sendable (RoomNoteImage) async -> Data? = { _ in nil }
}

extension RoomNoteThumbnailClient: DependencyKey {
    static let liveValue = Self(render: renderThumbnail)
    static let testValue = liveValue

    @concurrent
    private static func renderThumbnail(_ image: RoomNoteImage) async -> Data? {
        guard
            !Task.isCancelled,
            let source = CGImageSourceCreateWithData(image.data as CFData, nil),
            let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 400,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, preview, nil)
        guard CGImageDestinationFinalize(destination), !Task.isCancelled else { return nil }
        return data as Data
    }
}
