import CtrlxNetworking
import Foundation

public enum ChatArtifactKind: String, Sendable {
    case image
    case html
    case markdown
    case mermaid
}

/// HTML, Markdown, and the surrounding reply can request the same image simultaneously.
/// Share only the bytes in flight. Each reference still verifies its own workspace
/// and revision before and after the transfer.
@MainActor
final public class AgentChatArtifactReader {
    public init() { }

    public static func isSupported(path: String, kind: ChatArtifactKind) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        switch kind {
        case .image:
            return TerminalArtifactPreview.isImage(path: path) || ext == "svg"
        case .html:
            return ["html", "htm"].contains(ext) || RichChatHTMLResource.supports(path: path)
        case .markdown:
            return TerminalArtifactPreview.isMarkdown(path: path)
        case .mermaid:
            return TerminalArtifactPreview.isMermaid(path: path)
        }
    }

    public static func isSupported(path: String, html: Bool) -> Bool {
        isSupported(path: path, kind: html ? .html : .image)
    }

    private struct Key: Equatable {
        package let messageID: UUID
        package let instance: AgentWorkflowInstance
        package let context: RepositoryFileContext
        package let sourceID: String
        package let connectionID: UUID?
        package let entry: FileBrowserEntry
    }

    private var readers: [UUID: (key: Key, task: Task<Data, Error>)] = [:]

    public func load(_ path: String, messageID: UUID, instance: AgentWorkflowInstance, context: RepositoryFileContext, source: FileBrowserSource) async throws -> Data {
        let entry = try await TerminalFileDestination.repositoryEntry(path: path, context: context, source: source)
        let allowedKinds: Set<FileBrowserKind> = if TerminalArtifactPreview.isImage(path: path) {
            [.image]
        } else if TerminalArtifactPreview.isMarkdown(path: path) {
            [.markdown, .text]
        } else {
            [.text]
        }
        guard allowedKinds.contains(entry.kind) else { throw FileBrowserError.message("This file cannot be previewed in Chat.") }

        let data: Data
        if source.localPreview != nil || entry.size <= FileBrowserLimits.chunkBytes {
            data = try await source.previewBytes(for: entry)
        } else {
            let key = Key(messageID: messageID, instance: instance, context: context, sourceID: source.id, connectionID: source.connectionID, entry: entry)
            data = try await sharedBytes(for: key, source: source)
        }
        try Task.checkCancellation()
        let current = try await TerminalFileDestination.repositoryEntry(path: path, context: context, source: source)
        guard entry == current else { throw FileBrowserError.message("The linked file changed. Open the link again.") }
        return data
    }

    private func sharedBytes(for key: Key, source: FileBrowserSource) async throws -> Data {
        let reader = UUID()
        let task = readers.values.first { $0.key == key }?.task ?? Task {
            try await source.previewBytes(for: key.entry, parallelReads: true)
        }
        readers[reader] = (key, task)
        defer { readers[reader] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { @MainActor in
                if self.readers.removeValue(forKey: reader) != nil, !self.readers.values.contains(where: { $0.task == task }) {
                    task.cancel()
                }
            }
        }
    }
}
