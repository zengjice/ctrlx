import CtrlxServerCore
import CtrlxNetworking
import Darwin
import Dependencies
import DependenciesMacros
import Foundation
import ImageIO
import UniformTypeIdentifiers

@DependencyClient
package struct AgentChatAttachmentStore: Sendable {
    package var stage: @Sendable ([DroppedFile]) async throws -> [String]
    package var readPreview: @Sendable (String) async throws -> Data? = { _ in nil }
}

extension AgentChatAttachmentStore: DependencyKey {
    package static let maximumLocalPreviewSourceBytes = 8 * 1_024 * 1_024
    package static let maximumRasterPixelDimension = 20_000

    package static let liveValue = Self(
        stage: { files in
            try await Task.detached(priority: .userInitiated) {
                guard !files.isEmpty, files.count <= 16 else { throw AgentWorkflowError("Choose between 1 and 16 attachments.") }
                var total = 0
                let decoded = try files.map { file -> (String, Data) in
                    guard let data = file.data, data.count <= SendDroppedFiles.maxRawBytes - total else {
                        throw AgentWorkflowError("Attachments exceed the 512 KB transfer limit.")
                    }
                    total += data.count
                    let rawName = (file.name as NSString).lastPathComponent
                    guard ChatStagedAttachmentParser.isValidUploadFilename(rawName) else {
                        throw AgentWorkflowError("An attachment has an invalid name.")
                    }
                    // Keep staged chat paths unambiguous inside `<path>` wrappers (P2-6).
                    let name = rawName
                        .replacingOccurrences(of: "<", with: "_")
                        .replacingOccurrences(of: ">", with: "_")
                    return (name, data)
                }
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-drop-chat-\(UUID())", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                do {
                    return try decoded.enumerated().map { index, file in
                        try Task.checkCancellation()
                        let path = directory.appendingPathComponent("\(index + 1)-\(file.0)")
                        try file.1.write(to: path, options: [.atomic])
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
                        return path.path
                    }
                } catch {
                    do {
                        try FileManager.default.removeItem(at: directory)
                    } catch {
                        print("Could not remove unfinished chat attachments: \(error)")
                    }
                    throw error
                }
            }.value
        },
        readPreview: { path in
            try await readPreview(at: path)
        }
    )

    package static func readPreview(
        at path: String,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) async throws -> Data? {
        try await Task.detached(priority: .utility) {
            try Task.checkCancellation()
            guard
                let parts = ChatStagedAttachmentParser.components(for: path),
                ChatStagedAttachmentParser.isImageFilename(parts.filename),
                ChatStagedAttachmentParser.isAllowedStagedPath(path, temporaryDirectory: temporaryDirectory) else {
                return nil
            }
            let ext = (parts.filename as NSString).pathExtension.lowercased()
            let isSVG = ext == "svg"
            let maxReadBytes = isSVG ? SendDroppedFiles.maxRawBytes : maximumLocalPreviewSourceBytes

            guard
                let rawData = readRegularFileBounded(
                    temporaryDirectory: temporaryDirectory,
                    directoryName: parts.directoryName,
                    filename: parts.filename,
                    maxBytes: maxReadBytes
                ) else {
                return nil
            }
            try Task.checkCancellation()
            return validateAndPrepareImage(rawData, isSVG: isSVG)
        }.value
    }

    private nonisolated static func readRegularFileBounded(
        temporaryDirectory: URL,
        directoryName: String,
        filename: String,
        maxBytes: Int
    ) -> Data? {
        let canonicalTmp = temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        let tmpFD = open(canonicalTmp.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard tmpFD >= 0 else { return nil }
        defer { close(tmpFD) }

        let dirFD = openat(tmpFD, directoryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else { return nil }
        defer { close(dirFD) }

        let fileFD = openat(dirFD, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fileFD >= 0 else { return nil }
        defer { close(fileFD) }

        var info = stat()
        guard fstat(fileFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        guard info.st_size > 0, info.st_size <= Int64(maxBytes) else {
            return nil
        }

        var result = Data()
        result.reserveCapacity(Int(info.st_size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = buffer.withUnsafeMutableBytes { pointer -> ssize_t in
                guard let base = pointer.baseAddress else { return -1 }
                return read(fileFD, base, pointer.count)
            }
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                return nil
            }
            if count == 0 {
                break
            }
            if result.count + count > maxBytes {
                return nil
            }
            result.append(buffer, count: count)
        }
        return result.isEmpty ? nil : result
    }

    private nonisolated static func validateAndPrepareImage(_ data: Data, isSVG: Bool) -> Data? {
        if isSVG {
            guard
                data.count <= SendDroppedFiles.maxRawBytes,
                let text = String(data: data, encoding: .utf8),
                !text.contains("\0"),
                SVGXMLValidator.isValidSVGDocument(data, text: text) else {
                return nil
            }
            return data
        }

        guard
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetCount(source) >= 1,
            CGImageSourceGetStatus(source) == .statusComplete,
            let uti = CGImageSourceGetType(source) as String?,
            let utType = UTType(uti),
            utType.conforms(to: .image),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
            let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
            let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
            (1...maximumRasterPixelDimension).contains(width),
            (1...maximumRasterPixelDimension).contains(height) else {
            return nil
        }

        if data.count <= SendDroppedFiles.maxRawBytes {
            // Decode a bounded probe frame to reject corrupted payloads masquerading with valid headers.
            let probe = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: min(max(width, height), 64),
            ] as CFDictionary)
            guard probe != nil else { return nil }
            return data
        }

        // Large local terminal-drop images are downscaled to stay comfortably under the 512 KiB raw frame budget.
        let attempts: [(maxPixel: Int, quality: CGFloat)] = [
            (1_600, 0.85),
            (1_200, 0.78),
            (800, 0.72),
            (640, 0.65),
        ]
        for attempt in attempts {
            guard
                let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: attempt.maxPixel,
                ] as CFDictionary) else {
                return nil
            }
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(destination, thumbnail, [kCGImageDestinationLossyCompressionQuality: attempt.quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                return nil
            }
            if output.length > 0, output.length <= SendDroppedFiles.maxRawBytes {
                return output as Data
            }
        }
        return nil
    }
}

final private class SVGXMLValidator: NSObject, XMLParserDelegate {
    private var rootElementName: String?
    private var rejectedConstruct = false

    package static func isValidSVGDocument(_ data: Data, text: String) -> Bool {
        let lowered = text.lowercased()
        guard !lowered.contains("<!doctype"), !lowered.contains("<!entity") else {
            return false
        }
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        let validator = SVGXMLValidator()
        parser.delegate = validator
        guard parser.parse(), !validator.rejectedConstruct, let root = validator.rootElementName else {
            return false
        }
        let localName = root.split(separator: ":").last.map(String.init) ?? root
        return localName.lowercased() == "svg"
    }

    package func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI _: String?, qualifiedName _: String?, attributes _: [String: String] = [:]) {
        if rootElementName == nil {
            rootElementName = elementName
        }
    }

    package func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName _: String, publicID _: String?, systemID _: String?) {
        rejectedConstruct = true
        parser.abortParsing()
    }

    package func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName _: String, value _: String?) {
        rejectedConstruct = true
        parser.abortParsing()
    }

    package func parser(_ parser: XMLParser, foundUnparsedEntityDeclarationWithName _: String, publicID _: String?, systemID _: String?, notationName _: String?) {
        rejectedConstruct = true
        parser.abortParsing()
    }
}
