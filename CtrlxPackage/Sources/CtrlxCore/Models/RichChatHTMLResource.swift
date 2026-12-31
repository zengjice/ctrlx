import Foundation

public enum RichChatHTMLResource {
    public static func supports(path: String) -> Bool {
        mimeType(path: path) != nil
    }

    package static func path(for reference: String, relativeTo document: String, kind: String) throws -> String {
        let path = try TerminalArtifactPreview.workspacePath(for: reference, documentPath: document, allowsBackslash: true)
        let ext = (path as NSString).pathExtension.lowercased()
        let supported = switch kind {
        case "style": ext == "css"
        case "script": ext == "js"
        case "asset": mimeType(path: path)?.hasPrefix("image/") == true
        default: false
        }
        guard supported else { throw FileBrowserError.message("This HTML resource type is not supported: \(reference)") }
        return path
    }

    @concurrent
    package static func prepare(_ data: Data, path: String) async throws -> (mime: String, base64: String) {
        try Task.checkCancellation()
        return try (validate(data, path: path), data.base64EncodedString())
    }

    package static func validate(_ data: Data, path: String) throws -> String {
        guard let mime = mimeType(path: path) else { throw FileBrowserError.message("Unsupported HTML resource.") }
        if mime == "image/svg+xml" {
            _ = try TerminalArtifactPreview.svgSource(data)
            return mime
        }
        let text = mime.hasPrefix("text/")
        guard data.count <= (text ? 512 * 1_024 : 8 * 1_024 * 1_024) else {
            throw FileBrowserError.message("The HTML resource exceeds the preview size limit: \(path)")
        }
        if text {
            guard let value = String(data: data, encoding: .utf8), !value.contains("\0") else {
                throw FileBrowserError.message("HTML styles and scripts must be UTF-8: \(path)")
            }
        }
        return mime
    }

    private static func mimeType(path: String) -> String? {
        switch (path as NSString).pathExtension.lowercased() {
        case "css": "text/css"
        case "js": "text/javascript"
        case "png": "image/png"
        case "jpg",
             "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "svg": "image/svg+xml"
        default: nil
        }
    }
}
