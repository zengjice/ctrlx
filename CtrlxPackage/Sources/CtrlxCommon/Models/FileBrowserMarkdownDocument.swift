import CtrlxNetworking
import Foundation

/// Files images use Host-provided canonical paths, never the Viewer's filesystem.
@MainActor
struct FileBrowserMarkdownDocument {
    let info: FileBrowserEntry
    let source: FileBrowserSource

    func image(_ reference: String) async throws -> Data {
        guard
            let root = info.markdownImageRoot, root.hasPrefix("/"),
            let document = info.canonicalPath, Self.contains(document, in: root) else {
            throw FileBrowserError.message("The Host could not verify this document's image directory. Update or reconnect the Host and refresh.")
        }
        let prefix = root == "/" ? root : root + "/"
        let relative = String(document.dropFirst(prefix.count))
        let path = try TerminalArtifactPreview.workspacePath(for: reference, documentPath: relative)
        guard TerminalArtifactPreview.isImage(path: path) || TerminalArtifactPreview.isSVG(path: path) else {
            throw FileBrowserError.message("This image format is not supported.")
        }
        let requested = prefix + path
        guard
            case let .info(before) = try await source.request(.info(path: requested)),
            let canonical = before.canonicalPath, Self.contains(canonical, in: root) else {
            throw FileBrowserError.message("The image is outside this document's workspace.")
        }
        let tab = FileBrowserTab(path: (canonical as NSString).deletingLastPathComponent)
        tab.selectedFile = canonical
        await tab.loadPreview(source: source)
        try Task.checkCancellation()
        guard let data = tab.previewData, tab.preview?.revision == before.revision else {
            throw tab.previewFailure ?? FileBrowserError.message(tab.previewError ?? "The image changed. Refresh its preview.")
        }
        guard
            case let .info(after) = try await source.request(.info(path: requested)),
            after.canonicalPath == canonical, after.revision == before.revision else {
            throw FileBrowserError.message("The image changed. Refresh its preview.")
        }
        return data
    }

    static func link(_ reference: String, documentPath: String) throws -> URL {
        // Encode raw Unicode before URL parsing, preserving already escaped path bytes.
        let allowed = CharacterSet.urlFragmentAllowed.union(CharacterSet(charactersIn: "#%[]"))
        guard
            let encoded = reference.addingPercentEncoding(withAllowedCharacters: allowed),
            let url = URL(string: encoded, relativeTo: URL(fileURLWithPath: documentPath))?.absoluteURL else {
            throw FileBrowserError.message("This document link is invalid.")
        }
        return url
    }

    private static func contains(_ path: String, in root: String) -> Bool {
        path.hasPrefix(root == "/" ? root : root + "/")
    }
}
