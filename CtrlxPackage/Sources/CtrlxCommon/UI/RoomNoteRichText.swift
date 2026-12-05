import CtrlxNetworking
import Dependencies
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
    import AppKit

    typealias RoomNoteNativeImage = NSImage
    typealias RoomNoteNativeFont = NSFont
#else
    import UIKit

    typealias RoomNoteNativeImage = UIImage
    typealias RoomNoteNativeFont = UIFont
#endif

@MainActor
enum RoomNoteRichText {
    private static let imageKey = NSAttributedString.Key("CtrlXRoomNoteImage")

    /// The editor displays a thumbnail while retaining the original encoded image.
    final private class ImageBox: NSObject {
        let image: RoomNoteImage
        init(_ image: RoomNoteImage) {
            self.image = image
        }
    }

    static func image(_ data: Data) throws -> RoomNoteImage {
        guard
            let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
            let type = CGImageSourceGetType(source) else { throw RoomNotesWire.Failure("The clipboard image could not be read.") }
        let image: RoomNoteImage
        switch type as String {
        case UTType.png.identifier: image = .init(data: data, format: .png)
        case UTType.jpeg.identifier: image = .init(data: data, format: .jpeg)
        default:
            guard let pixels = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw RoomNotesWire.Failure("The clipboard image could not be read.") }
            let png = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { throw RoomNotesWire.Failure("The clipboard image could not be converted.") }
            CGImageDestinationAddImage(destination, pixels, nil)
            guard CGImageDestinationFinalize(destination) else { throw RoomNotesWire.Failure("The clipboard image could not be converted.") }
            image = .init(data: png as Data, format: .png)
        }
        try RoomNoteContent(blocks: [.image(image)]).validate()
        return image
    }

    static func thumbnail(_ image: RoomNoteImage, pixels: Int = 1_200) -> RoomNoteNativeImage? {
        guard
            let source = CGImageSourceCreateWithData(image.data as CFData, nil),
            let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary) else { return nil }
        #if os(macOS)
            return NSImage(cgImage: preview, size: .init(width: preview.width, height: preview.height))
        #else
            return UIImage(cgImage: preview)
        #endif
    }

    static func attributed(_ content: RoomNoteContent, width: CGFloat = 600, forClipboard: Bool = false) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "")
        for block in content.blocks {
            switch block {
            case let .text(text): result.append(NSAttributedString(string: text, attributes: textAttributes))
            case let .image(image):
                let attachment = NSTextAttachment(data: image.data, ofType: image.format == .png ? UTType.png.identifier : UTType.jpeg.identifier)
                if !forClipboard {
                    attachment.image = thumbnail(image)
                }
                let value = NSMutableAttributedString(attributedString: NSAttributedString(attachment: attachment))
                if !forClipboard {
                    value.addAttribute(imageKey, value: ImageBox(image), range: .init(location: 0, length: value.length))
                }
                resize(attachment, width: width)
                result.append(value)
            }
        }
        return result
    }

    static var textAttributes: [NSAttributedString.Key: Any] {
        #if os(macOS)
            [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor]
        #else
            [.font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: UIColor.label]
        #endif
    }

    static func content(_ attributed: NSAttributedString) throws -> RoomNoteContent {
        var blocks: [RoomNoteContent.Block] = []
        var failure: (any Error)?
        attributed.enumerateAttribute(.attachment, in: .init(location: 0, length: attributed.length)) { value, range, stop in
            guard let attachment = value as? NSTextAttachment else {
                blocks.append(.text((attributed.string as NSString).substring(with: range)))
                return
            }
            do {
                let image: RoomNoteImage
                if let box = attributed.attribute(imageKey, at: range.location, effectiveRange: nil) as? ImageBox {
                    image = box.image
                } else if let bytes = attachment.contents ?? attachment.fileWrapper?.regularFileContents {
                    image = try self.image(bytes)
                } else {
                    #if os(macOS)
                        let data = attachment.image?.tiffRepresentation
                    #else
                        let data = attachment.image?.pngData()
                    #endif
                    guard let data else { throw RoomNotesWire.Failure("This attachment is not a supported image.") }
                    image = try self.image(data)
                }
                blocks.append(contentsOf: repeatElement(.image(image), count: range.length))
            } catch { failure = error
                stop.pointee = true
            }
        }
        if let failure {
            throw failure
        }
        return .init(blocks: blocks)
    }

    static func resizeAttachments(_ text: NSAttributedString, width: CGFloat) -> Bool {
        var changed = false
        text.enumerateAttribute(.attachment, in: .init(location: 0, length: text.length)) { value, _, _ in
            if let attachment = value as? NSTextAttachment {
                changed = resize(attachment, width: width) || changed
            }
        }
        return changed
    }

    @discardableResult
    private static func resize(_ attachment: NSTextAttachment, width: CGFloat) -> Bool {
        guard let image = attachment.image, image.size.width > 0 else { return false }
        let width = min(max(1, width), image.size.width)
        let bounds = CGRect(x: 0, y: 0, width: width, height: width * image.size.height / image.size.width)
        guard attachment.bounds != bounds else { return false }
        attachment.bounds = bounds
        return true
    }
}

@MainActor
struct RoomNoteThumbnail: View {
    let image: RoomNoteImage
    @Dependency(RoomNoteThumbnailClient.self) private var renderer
    @State private var preview: RoomNoteNativeImage?
    var body: some View {
        Group {
            if let preview {
                #if os(macOS)
                    Image(nsImage: preview).resizable().scaledToFit()
                #else
                    Image(uiImage: preview).resizable().scaledToFit()
                #endif
            } else {
                Symbols.photo.image.foregroundStyle(.secondary)
            }
        }
        .task(id: image) {
            let data = await renderer.render(image)
            guard !Task.isCancelled else { return }
            preview = data.flatMap { RoomNoteNativeImage(data: $0) }
        }
    }
}
