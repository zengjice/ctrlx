import CtrlxServerRuntime
import AppKit
import CtrlxCommon
import CtrlxNetworking
import Observation
import SwiftUI

/// Shared local-Mac file preview, reveal, and artifact loading helper for
/// `MacOrbiePanelView` and `MacOrbitersView`.
@MainActor @Observable
final class MacOrbieFilePresenter {
    struct FileRequest: Equatable {
        let id = UUID()
        let conversationID: String
        let hostID: UUID
        let messageID: UUID
        let path: String
        let negotiated: Bool
        var prefersPreview = true
        var opensNewTab = false
    }

    var files: AgentMaterialFiles?
    var artifact: TerminalArtifactPreview?
    var request: FileRequest?
    var requestAfterPreview: FileRequest?

    func fileSource(
        endpoint: OrbieChatEndpoint,
        coordinator: AppCoordinator,
        conversationID: String,
        hostID: UUID,
        messageID: UUID,
        negotiated: Bool
    ) async throws -> (OrbieChatFileSource, FileBrowserSource, PaneState) {
        let response = try await endpoint.request(
            .fileSource(conversationID: conversationID, messageID: messageID),
            hostID: hostID,
            chatProtocol: negotiated ? AgentChatWire.version : nil
        )
        guard let file = response.fileSource, file.messageID == messageID, file.instance.hostID == hostID else {
            throw AgentWorkflowError("The source Agent is unavailable.")
        }
        if coordinator.windowManager.paneStates[file.instance.paneID] == nil {
            coordinator.windowManager.updatePaneStates(from: await coordinator.tmuxService.refreshPanes())
        }
        guard let pane = coordinator.windowManager.paneStates[file.instance.paneID] else {
            throw AgentWorkflowError("The source terminal is unavailable.")
        }
        let source = FileBrowserSource.local(
            paneID: file.instance.paneID,
            tmux: coordinator.tmuxService,
            windows: coordinator.windowManager,
            expectedWorkspacePane: file.instance.workspacePane
        )
        return (file, source, pane)
    }

    func loadArtifact(
        endpoint: OrbieChatEndpoint,
        coordinator: AppCoordinator,
        messageID: UUID,
        path: String,
        kind: ChatArtifactKind,
        snapshot: OrbieChatSnapshot,
        negotiation: OrbieChatNegotiation,
        reader: AgentChatArtifactReader
    ) async throws -> Data {
        guard AgentChatArtifactReader.isSupported(path: path, kind: kind) else {
            throw AgentWorkflowError("Only supported files inside this Agent’s workspace can be loaded.")
        }
        let (file, source, _) = try await fileSource(
            endpoint: endpoint,
            coordinator: coordinator,
            conversationID: snapshot.conversationID,
            hostID: snapshot.hostID,
            messageID: messageID,
            negotiated: negotiation.isNegotiated
        )
        return try await reader.load(path, messageID: messageID, instance: file.instance, context: file.context, source: source)
    }

    func open(
        _ request: FileRequest,
        endpoint: OrbieChatEndpoint,
        coordinator: AppCoordinator,
        openWindow: OpenWindowAction
    ) async throws {
        let (file, source, pane) = try await fileSource(
            endpoint: endpoint,
            coordinator: coordinator,
            conversationID: request.conversationID,
            hostID: request.hostID,
            messageID: request.messageID,
            negotiated: request.negotiated
        )
        let paneID = pane.paneId
        let destination = try await TerminalFileDestination.resolve(path: request.path, context: file.context, source: source)
        try Task.checkCancellation()
        if request.opensNewTab {
            let link = TerminalFileLinkRequest(path: request.path, paneID: paneID, hostID: nil, prefersPreview: false, opensNewTab: true)
            let owner = try coordinator.queueOrbieFileTab(link, context: file.context, pane: pane)
            if !coordinator.detachedWindows.focusNativeWindow(workspaceID: owner) {
                if let owner {
                    openWindow(id: "detached-terminal", value: owner)
                } else {
                    openWindow(id: "panes")
                }
            }
        } else if let path = destination.file, request.prefersPreview, TerminalArtifactPreview.supports(path: path) {
            artifact = .init(link: .init(path: request.path, paneID: paneID, hostID: nil), context: file.context, source: source, path: path)
        } else {
            files = .init(directory: destination.directory, reveal: destination.file)
        }
    }

    func scheduleAfterPreview(_ link: TerminalFileLinkRequest) {
        if let active = request {
            requestAfterPreview = FileRequest(
                conversationID: active.conversationID,
                hostID: active.hostID,
                messageID: active.messageID,
                path: link.path,
                negotiated: active.negotiated,
                prefersPreview: link.prefersPreview,
                opensNewTab: link.opensNewTab
            )
        }
        artifact = nil
    }

    func handlePreviewDismissed() {
        if let next = requestAfterPreview {
            requestAfterPreview = nil
            request = next
        }
    }

    static func revealAttachments(
        endpoint: OrbieChatEndpoint,
        conversationID: String,
        hostID: UUID,
        messageID: UUID
    ) async throws {
        let response = try await endpoint.request(.attachments(conversationID: conversationID, messageID: messageID), hostID: hostID)
        try Task.checkCancellation()
        let urls = (response.attachments ?? []).map { URL(fileURLWithPath: $0.path) }
        if !urls.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }
}
