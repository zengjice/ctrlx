import CtrlxNetworking
import Foundation

public extension TerminalArtifactPreview {
    /// Reuse bounded, revision-checked reads, then revalidate the source before presentation.
    func load() async throws -> Data {
        let source = try currentSource()
        let destination = try await TerminalFileDestination.resolve(path: link.path, context: context, source: source)
        guard destination.file == path else { throw FileBrowserError.message("The linked file changed. Open the link again.") }
        let tab = FileBrowserTab(path: destination.directory, sourcePaneID: link.paneID)
        tab.selectedFile = path
        await tab.loadPreview(source: source)
        try Task.checkCancellation()
        guard let data = tab.previewData, let info = tab.preview else {
            throw tab.previewFailure ?? FileBrowserError.message(tab.previewError ?? "This file cannot be previewed.")
        }
        guard
            case let .info(current) = try await source.request(.repositoryInfo(path: link.path, context: context)),
            current.path == path, current.revision == info.revision else {
            throw FileBrowserError.message("The linked file changed. Open the link again.")
        }
        try Task.checkCancellation()
        if Self.isMermaid(path: path) {
            guard data.count <= 64 * 1_024, let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
                throw FileBrowserError.message("Mermaid previews require a UTF-8 file no larger than 64 KiB.")
            }
        }
        if Self.isMarkdown(path: path) {
            guard
                data.count <= FileBrowserLimits.maximumTextBytes,
                let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
                throw FileBrowserError.message("Markdown previews require a UTF-8 file no larger than 512 KiB.")
            }
        }
        if Self.isSVG(path: path) {
            _ = try Self.svgSource(data)
        }
        return data
    }

    func loadDocumentImage(_ reference: String) async throws -> Data {
        let imageLink = try documentLink(reference)
        guard Self.isImage(path: imageLink.path) || Self.isSVG(path: imageLink.path) else {
            throw FileBrowserError.message("This image format is not supported.")
        }
        let connection = connectionID
        do {
            let source = try currentSource()
            let destination = try await TerminalFileDestination.resolve(path: imageLink.path, context: context, source: source)
            guard let path = destination.file else { throw FileBrowserError.message("The image link points to a folder.") }
            return try await Self(link: imageLink, context: context, source: source, path: path).load()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let transport = error as? ViewerRelayClientError {
                switch transport {
                case .notConnected,
                     .timeout,
                     .transportFailed:
                    throw ConnectionUnavailable(message: error.localizedDescription)
                case .commandFailed: break
                }
            }
            if connection != connectionID {
                throw ConnectionUnavailable(message: error.localizedDescription)
            }
            throw error
        }
    }
}
