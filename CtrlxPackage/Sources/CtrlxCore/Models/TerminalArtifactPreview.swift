import CtrlxNetworking
import Foundation

/// A preview belongs to the clicked Host/pane, independently of the Files tab catalog.
@MainActor
public struct TerminalArtifactPreview: Identifiable {
    public let id = UUID()
    public let link: TerminalFileLinkRequest
    public let context: RepositoryFileContext
    public let path: String
    package let currentSource: @MainActor () throws -> FileBrowserSource
    private let connectionGeneration: @MainActor () -> UUID?

    package var connectionID: UUID? {
        connectionGeneration()
    }

    package struct ConnectionUnavailable: LocalizedError {
        package let message: String
        package init(message: String) {
            self.message = message
        }
        public var errorDescription: String? {
            message
        }
    }

    public init(link: TerminalFileLinkRequest, context: RepositoryFileContext, source: FileBrowserSource, path: String) {
        self.init(link: link, context: context, path: path) { source }
    }

    public init(
        link: TerminalFileLinkRequest,
        context: RepositoryFileContext,
        path: String,
        inputBinding: ViewerWorkspaceInputBinding,
        initialConnectionID: UUID?,
        connection: @escaping @MainActor () -> ViewerConnection?
    ) {
        self.init(link: link, context: context, path: path, connectionGeneration: {
            guard
                let current = connection(), current.id == link.hostID, current.isHostConnected,
                current.relayClient.hostSupportsFileBrowsing,
                current.relayClient.workspaceInputState.binding(paneID: link.paneID) != .unavailable else { return nil }
            return current.relayClient.fileTransferEpoch
        }) {
            guard let hostID = link.hostID, let connection = connection(), connection.isHostConnected else {
                throw ConnectionUnavailable(message: "Host is offline. Reconnect and refresh the preview.")
            }
            guard connection.id == hostID else {
                throw FileBrowserError.message("The preview belongs to a different Host.")
            }
            if case .legacy = inputBinding, connection.relayClient.fileTransferEpoch != initialConnectionID {
                throw FileBrowserError.message("The Host connection changed. Open the link again.")
            }
            // Recheck the original pane before adopting the current connection.
            // The repository requests then check its original Agent context on the Host.
            let currentBinding = connection.relayClient.workspaceInputState.binding(paneID: link.paneID)
            guard currentBinding != .unavailable else {
                throw ConnectionUnavailable(message: "The Host is reconnecting. Waiting for its workspace.")
            }
            _ = try inputBinding.expectedPane(current: currentBinding)
            return .remote(hostID: hostID, paneID: link.paneID, connection: connection)
        }
    }

    package init(
        link: TerminalFileLinkRequest,
        context: RepositoryFileContext,
        path: String,
        connectionGeneration: @escaping @MainActor () -> UUID? = { nil },
        currentSource: @escaping @MainActor () throws -> FileBrowserSource
    ) {
        self.link = link
        self.context = context
        self.path = path
        self.connectionGeneration = connectionGeneration
        self.currentSource = currentSource
    }

    public var filesLink: TerminalFileLinkRequest {
        .init(path: link.path, paneID: link.paneID, hostID: link.hostID, prefersPreview: false)
    }

    public var newFilesLink: TerminalFileLinkRequest {
        .init(path: link.path, paneID: link.paneID, hostID: link.hostID, prefersPreview: false, opensNewTab: true)
    }

    public func destination(for request: TerminalFileLinkRequest) async throws -> TerminalFileDestination {
        guard request.hostID == link.hostID, request.paneID == link.paneID else {
            throw FileBrowserError.message("The link belongs to another Host or terminal.")
        }
        return try await TerminalFileDestination.resolve(path: request.path, context: context, source: currentSource())
    }

    /// A document link keeps the source and original identity captured at the first click.
    public func replacingFile(with request: TerminalFileLinkRequest, resolvedPath: String) throws -> Self {
        guard request.hostID == link.hostID, request.paneID == link.paneID else {
            throw FileBrowserError.message("The link belongs to another Host or terminal.")
        }
        return .init(link: request, context: context, path: resolvedPath, connectionGeneration: connectionGeneration, currentSource: currentSource)
    }

    public static func supports(path: String?) -> Bool {
        guard let path else { return false }
        return isMermaid(path: path) || isMarkdown(path: path) || isImage(path: path) || isSVG(path: path)
    }

    public static func isImage(path: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp"]
            .contains((path as NSString).pathExtension.lowercased())
    }

    package static func isSVG(path: String) -> Bool {
        (path as NSString).pathExtension.lowercased() == "svg"
    }

    public static func isMarkdown(path: String) -> Bool {
        ["md", "markdown"].contains((path as NSString).pathExtension.lowercased())
    }

    public static func isMermaid(path: String) -> Bool {
        ["mmd", "mermaid"].contains((path as NSString).pathExtension.lowercased())
    }

    package nonisolated static func svgSource(_ data: Data) throws -> String {
        guard
            data.count <= FileBrowserLimits.maximumTextBytes,
            let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw FileBrowserError.message("SVG images must be UTF-8 and no larger than 512 KiB.")
        }
        return text
    }

    /// Resolve document-relative URLs lexically; the Host then checks the real workspace boundary.
    public func documentLink(_ reference: String) throws -> TerminalFileLinkRequest {
        let path = try Self.workspacePath(for: reference, documentPath: link.path)
        return .init(path: path, paneID: link.paneID, hostID: link.hostID)
    }

    public nonisolated static func workspacePath(for reference: String, documentPath: String = "", allowsBackslash: Bool = false) throws -> String {
        // Preserve existing escapes when a Markdown URL mixes Unicode and percent encoding.
        guard
            let encoded = reference.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed.union(CharacterSet(charactersIn: "%#"))),
            let url = URLComponents(string: encoded), url.scheme == nil, url.host == nil,
            !url.path.isEmpty, !url.path.hasPrefix("/"), allowsBackslash || !url.path.contains("\\") else {
            throw FileBrowserError.message("Only files inside this workspace can be previewed.")
        }
        var parts = documentPath.split(separator: "/").dropLast().map(String.init)
        for part in url.path.split(separator: "/") {
            if part == "." {
                continue
            }
            if part == ".." {
                guard !parts.isEmpty else { throw FileBrowserError.message("The link leaves this workspace.") }
                parts.removeLast()
            } else {
                parts.append(String(part))
            }
        }
        let path = parts.isEmpty ? "." : parts.joined(separator: "/")
        guard RepositoryFileLink.isValid(path: path) else { throw FileBrowserError.message("Invalid workspace-relative link.") }
        return path
    }
}
