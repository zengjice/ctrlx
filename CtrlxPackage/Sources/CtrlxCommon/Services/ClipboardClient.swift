import Dependencies
import DependenciesMacros
import Foundation
import os.log

#if os(macOS)
    import AppKit
#elseif os(iOS)
    import UIKit
    import UniformTypeIdentifiers
#endif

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

/// A dependency for reading and writing the system clipboard.
///
/// The live implementation uses NSPasteboard (macOS) or UIPasteboard (iOS).
/// In E2E tests, use `fileBacked(path:)` to isolate each app instance's
/// clipboard to a file — the E2E runner reads the same file to verify.
@DependencyClient
public struct ClipboardClient: Sendable {
    public var copyRequests: ClipboardCopyRequests = .init()

    /// Returns the current string on the clipboard, or nil if empty.
    public var getString: @Sendable () -> String? = { nil }

    /// Sets a string value on the clipboard.
    public var setString: @Sendable (_ value: String) -> Void

    /// Clears the clipboard.
    public var clear: @Sendable () -> Void

    /// Sets rich text (RTF data + plain text fallback) on the clipboard (macOS only).
    public var setRichText: @Sendable (_ rtfData: Data, _ plainText: String) -> Void

    /// Copies a file URL to the clipboard for Finder paste (macOS only).
    public var setFileURL: @Sendable (_ url: URL) -> Void

    /// Returns true if the clipboard contains image data.
    public var hasImage: @Sendable () -> Bool = { false }

    /// Returns the current image on the clipboard, or nil if there is none.
    /// Prefers an existing efficient representation before decoding pixels.
    public var getImage: @Sendable () -> ClipboardImage? = { nil }

    public var setImage: @Sendable (_ image: ClipboardImage) -> Void

    public var hasDataTypes: @Sendable (_ types: [String]) -> Bool = { _ in false }
    public var getData: @Sendable (_ type: String) -> Data? = { _ in nil }
    public var setItems: @Sendable (_ items: [String: Data]) throws -> Void
}

// MARK: - File-Backed Implementation (E2E)

public extension ClipboardClient {
    /// Creates a `ClipboardClient` backed by a file on disk.
    ///
    /// Each app instance gets its own file path (derived from instance number),
    /// so two instances on the same machine have isolated clipboards. The E2E
    /// runner reads from the same file to verify clipboard contents.
    static func fileBacked(path: String) -> ClipboardClient {
        let store = FileBackedClipboard(path: path)
        return ClipboardClient(
            getString: { store.read() },
            setString: { value in store.write(value) },
            clear: { store.clear() },
            setRichText: { _, plainText in store.write(plainText) },
            setFileURL: { _ in },
            hasImage: { store.readImage() != nil },
            getImage: { store.readImage() },
            setImage: { store.writeImage($0) },
            hasDataTypes: { types in let items = store.readItems()
                return types.contains { items[$0] != nil || $0 == "public.utf8-plain-text" && store.read() != nil }
            },
            getData: { store.readItems()[$0] },
            setItems: { try store.writeItems($0) }
        )
    }
}

final private class FileBackedClipboard: Sendable {
    private static let logger = Logger(
        subsystem: "com.jicezeng.ctrlx",
        category: "FileBackedClipboard"
    )

    private let lock = OSAllocatedUnfairLock()
    let path: String

    init(path: String) {
        self.path = path
    }

    /// Path used to persist binary image bytes. Sibling to the text file so
    /// the E2E runner and tests can read and write images via a deterministic
    /// path without having to pry into the binary clipboard format.
    private var imagePath: String {
        path + ".image"
    }

    /// Path used to persist the image format alongside the bytes.
    private var imageFormatPath: String {
        path + ".image.format"
    }

    func read() -> String? {
        lock.withLock {
            guard let data = FileManager.default.contents(atPath: path) else { return nil }
            let value = String(data: data, encoding: .utf8)
            return value?.isEmpty == true ? nil : value
        }
    }

    func write(_ value: String) {
        lock.withLock {
            do {
                try value.write(toFile: path, atomically: true, encoding: .utf8)
                try? FileManager.default.removeItem(atPath: imagePath)
                try? FileManager.default.removeItem(atPath: imageFormatPath)
                try? FileManager.default.removeItem(atPath: path + ".items")
            } catch {
                Self.logger.error("Failed to write clipboard file at \(self.path): \(error)")
            }
        }
    }

    func clear() {
        lock.withLock {
            do {
                try "".write(toFile: path, atomically: true, encoding: .utf8)
                try? FileManager.default.removeItem(atPath: imagePath)
                try? FileManager.default.removeItem(atPath: imageFormatPath)
                try? FileManager.default.removeItem(atPath: path + ".items")
            } catch {
                Self.logger.error("Failed to clear clipboard file at \(self.path): \(error)")
            }
        }
    }

    func readImage() -> ClipboardImage? {
        lock.withLock {
            guard let data = FileManager.default.contents(atPath: imagePath), !data.isEmpty else {
                return nil
            }
            let formatData = FileManager.default.contents(atPath: imageFormatPath) ?? Data()
            let formatString = String(data: formatData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let format = ImageFormat(rawValue: formatString) ?? .png
            return ClipboardImage(data: data, format: format)
        }
    }

    func writeImage(_ image: ClipboardImage) {
        lock.withLock {
            do {
                try Data().write(to: URL(fileURLWithPath: path))
                try image.data.write(to: URL(fileURLWithPath: imagePath))
                try image.format.rawValue.write(toFile: imageFormatPath, atomically: true, encoding: .utf8)
                try? FileManager.default.removeItem(atPath: path + ".items")
            } catch {
                Self.logger.error("Failed to write clipboard image: \(error)")
            }
        }
    }

    func readItems() -> [String: Data] {
        lock.withLock {
            guard let data = FileManager.default.contents(atPath: path + ".items") else { return [:] }
            do { return try JSONDecoder().decode([String: Data].self, from: data) }
            catch { Self.logger.error("Failed to read clipboard representations: \(error)")
                return [:]
            }
        }
    }

    func writeItems(_ items: [String: Data]) throws {
        try lock.withLock {
            try (items["public.utf8-plain-text"] ?? Data()).write(to: URL(fileURLWithPath: path), options: .atomic)
            if let png = items["public.png"] ?? items["public.jpeg"] {
                try png.write(to: URL(fileURLWithPath: imagePath), options: .atomic)
                try (items["public.png"] == nil ? "jpeg" : "png").write(toFile: imageFormatPath, atomically: true, encoding: .utf8)
            } else {
                try? FileManager.default.removeItem(atPath: imagePath)
                try? FileManager.default.removeItem(atPath: imageFormatPath)
            }
            try JSONEncoder().encode(items).write(to: URL(fileURLWithPath: path + ".items"), options: .atomic)
        }
    }
}

// MARK: - DependencyKey

extension ClipboardClient: DependencyKey {
    public static var previewValue: ClipboardClient {
        let store = InMemoryClipboard()
        return ClipboardClient(
            getString: { store.value },
            setString: { value in store.value = value },
            clear: { store.value = nil },
            setRichText: { _, plainText in store.value = plainText },
            setFileURL: { _ in },
            hasImage: { false },
            getImage: { nil },
            setImage: { _ in },
            hasDataTypes: { types in types.contains { store.items[$0] != nil || $0 == "public.utf8-plain-text" && store.value != nil } },
            getData: { store.items[$0] },
            setItems: { store.items = $0 }
        )
    }

    public static var liveValue: ClipboardClient {
        #if os(macOS)
            ClipboardClient(
                copyRequests: .system,
                getString: {
                    NSPasteboard.general.string(forType: .string)
                },
                setString: { value in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                },
                clear: {
                    NSPasteboard.general.clearContents()
                },
                setRichText: { rtfData, plainText in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setData(rtfData, forType: .rtf)
                    NSPasteboard.general.setString(plainText, forType: .string)
                },
                setFileURL: { url in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([url as NSURL])
                },
                hasImage: {
                    NSPasteboard.general.availableType(from: [.png, .init("public.jpeg"), .tiff]) != nil
                },
                getImage: {
                    Self.readImage(from: .general)
                },
                setImage: { image in
                    NSPasteboard.general.clearContents()
                    let type: NSPasteboard.PasteboardType = switch image.format {
                    case .png: .png
                    case .jpeg: .init("public.jpeg")
                    case .tiff: .tiff
                    }
                    NSPasteboard.general.setData(image.data, forType: type)
                },
                hasDataTypes: { types in NSPasteboard.general.availableType(from: types.map { NSPasteboard.PasteboardType($0) }) != nil },
                getData: { NSPasteboard.general.data(forType: .init($0)) },
                setItems: { items in
                    NSPasteboard.general.clearContents()
                    for (type, data) in items {
                        guard NSPasteboard.general.setData(data, forType: .init(type)) else { throw CocoaError(.fileWriteUnknown) }
                    }
                }
            )
        #elseif os(iOS)
            ClipboardClient(
                copyRequests: .system,
                getString: {
                    UIPasteboard.general.string
                },
                setString: { value in
                    UIPasteboard.general.string = value
                },
                clear: {
                    UIPasteboard.general.string = ""
                },
                setRichText: { _, _ in },
                setFileURL: { _ in },
                hasImage: {
                    UIPasteboard.general.hasImages
                },
                getImage: {
                    let pasteboard = UIPasteboard.general
                    if let png = pasteboard.data(forPasteboardType: UTType.png.identifier) {
                        return ClipboardImage(data: png, format: .png)
                    }
                    if let jpeg = pasteboard.data(forPasteboardType: UTType.jpeg.identifier) {
                        return ClipboardImage(data: jpeg, format: .jpeg)
                    }
                    if let image = pasteboard.image, let png = image.pngData() {
                        return ClipboardImage(data: png, format: .png)
                    }
                    return nil
                },
                setImage: { image in
                    let type = switch image.format {
                    case .png: UTType.png.identifier
                    case .jpeg: UTType.jpeg.identifier
                    case .tiff: UTType.tiff.identifier
                    }
                    UIPasteboard.general.setItems([[type: image.data]])
                },
                hasDataTypes: { UIPasteboard.general.contains(pasteboardTypes: $0) },
                getData: { UIPasteboard.general.data(forPasteboardType: $0) },
                setItems: { UIPasteboard.general.setItems([$0]) }
            )
        #endif
    }
}

/// Copy intents follow the clipboard rather than a particular chat pane.
@MainActor
final public class ClipboardCopyRequests {
    nonisolated static let system = ClipboardCopyRequests()
    private var latest: UUID?

    public nonisolated init() { }

    public func begin() -> UUID {
        let id = UUID()
        latest = id
        return id
    }

    public func isCurrent(_ id: UUID) -> Bool {
        latest == id
    }
}

#if os(macOS)
    extension ClipboardClient {
        static func readImage(from pasteboard: NSPasteboard) -> ClipboardImage? {
            if let png = pasteboard.data(forType: .png) {
                return ClipboardImage(data: png, format: .png)
            }
            if let jpeg = pasteboard.data(forType: .init("public.jpeg")) {
                return ClipboardImage(data: jpeg, format: .jpeg)
            }
            if let tiff = pasteboard.data(forType: .tiff) {
                return ClipboardImage(data: tiff, format: .tiff)
            }
            return nil
        }
    }
#endif

final private class InMemoryClipboard: Sendable {
    private struct State { var value: String?
        var items: [String: Data] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var value: String? {
        get { lock.withLock { $0.value } }
        set { lock.withLock { $0.items.removeAll()
            $0.value = newValue
        } }
    }

    var items: [String: Data] {
        get { lock.withLock { $0.items } }
        set {
            lock.withLock {
                $0.items = newValue
                $0.value = newValue["public.utf8-plain-text"].flatMap { String(data: $0, encoding: .utf8) }
            }
        }
    }
}
