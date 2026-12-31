import Foundation

/// Image encoding format for a `ClipboardImage`. Determines the file
/// extension when the image is wrapped as a synthetic `DroppedFile` for
/// the relay-forward image-paste flow.
public enum ImageFormat: String, Sendable, Equatable {
    case jpeg
    case png
    case tiff

    /// Filename extension to use when saving the clipboard image to disk.
    public var fileExtension: String {
        switch self {
        case .jpeg: "jpg"
        case .png: "png"
        case .tiff: "tiff"
        }
    }
}

/// Image bytes plus the format they're encoded in.
public struct ClipboardImage: Sendable, Equatable {
    public let data: Data
    public let format: ImageFormat

    public init(data: Data, format: ImageFormat) {
        self.data = data
        self.format = format
    }
}
