import CtrlxCommon
import CtrlxNetworking
import Dependencies
import SwiftUI

@MainActor
public struct MacRemoteOrbieChatView: View {
    @Environment(AppCoordinator.self) private var coordinator

    public init() { }

    public var body: some View {
        Group {
            if
                let target = coordinator.remoteOrbieChat,
                let host = coordinator.settings.pairedHosts.first(where: { $0.id == target.pairID }),
                let manager = coordinator.viewerConnectionManager {
                RemoteOrbieConversation(host: host, target: target, manager: manager, endpoint: .remote(host, manager: manager)).id(target.id)
            } else {
                Text("This notification’s Host is no longer paired.").foregroundStyle(.secondary).padding()
            }
        }
        .frame(minWidth: 560, minHeight: 480)
    }
}

@MainActor
struct RemoteOrbieConversation: View {
    let host: PairedHost
    let target: OrbieChatNavigation
    let manager: ViewerConnectionManager
    let endpoint: OrbieChatEndpoint
    private let fileAccess: @MainActor (OrbieChatFileSource) throws -> FileAccess
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.openWindow) private var openWindow
    @Dependency(ClipboardClient.self) private var clipboard
    @State private var drafts = OrbieChatDrafts()
    @State private var conversation: String
    @State private var snapshot: OrbieChatSnapshot?
    @State private var cursor: UUID?
    @State private var forward = false
    @State private var refreshing = false
    @State private var working = false
    @State private var issue: String?
    @State private var operation: Task<Void, Never>?
    @State private var fileTask: Task<Void, Never>?
    @State private var artifact: TerminalArtifactPreview?
    @State private var files: FilesPresentation?
    @State private var stopMessage: UUID?
    @State private var previewFileLink: TerminalFileLinkRequest?
    @State private var previewFiles: TerminalArtifactPreview?
    @State private var attachmentList: AttachmentsPresentation?
    @State private var confirmsDiscardAttempt = false

    private struct FilesPresentation: Identifiable {
        let id = UUID()
        let tab: FileBrowserTab
        let source: FileBrowserSource
    }

    struct FileAccess {
        let source: FileBrowserSource
        let preview: @MainActor (_ relativePath: String, _ resolvedPath: String) -> TerminalArtifactPreview
    }

    private struct AttachmentsPresentation: Identifiable {
        let id = UUID()
        let messageID: UUID
        let items: [OrbieChatAttachment]
    }

    private struct RefreshKey: Equatable {
        let conversation: String
        let cursor: UUID?
        let forward: Bool
        let connected: Bool
    }

    init(
        host: PairedHost,
        target: OrbieChatNavigation,
        manager: ViewerConnectionManager,
        endpoint: OrbieChatEndpoint,
        fileAccess: (@MainActor (OrbieChatFileSource) throws -> FileAccess)? = nil
    ) {
        self.host = host
        self.target = target
        self.manager = manager
        self.endpoint = endpoint
        self.fileAccess = fileAccess ?? { file in
            guard let connection = manager.connection(for: host.id), connection.isHostConnected else { throw AgentWorkflowError("The source Agent is unavailable.") }
            let binding = connection.relayClient.workspaceInputState.binding(paneID: file.instance.paneID)
            _ = try binding.expectedPane(current: .pane(pairID: host.id, hostID: file.instance.hostID, identity: file.instance.workspacePane))
            let epoch = connection.relayClient.fileTransferEpoch
            return .init(source: .remote(hostID: host.id, paneID: file.instance.paneID, connection: connection), preview: { relative, resolved in
                .init(
                    link: .init(path: relative, paneID: file.instance.paneID, hostID: host.id),
                    context: file.context,
                    path: resolved,
                    inputBinding: binding,
                    initialConnectionID: epoch,
                    connection: { manager.connection(for: host.id) }
                )
            })
        }
        _conversation = State(initialValue: target.conversationID)
    }

    private var draft: OrbieChatDraft {
        drafts.draft(host: host.id, conversation: conversation)
    }

    private var canOperate: Bool {
        endpoint.isConnected && endpoint.isSupported && !working && snapshot?.isBusy == false
    }

    private var refreshKey: RefreshKey {
        .init(conversation: conversation, cursor: cursor, forward: forward, connected: endpoint.isConnected)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading) {
                    Text(snapshot?.title ?? "Orbie").font(.headline)
                    Text(host.displayName).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Conversation", selection: Binding(get: { conversation }, set: select)) {
                    ForEach(snapshot?.conversations ?? [.init(id: conversation, title: "Orbie")]) { Text($0.title).tag($0.id) }
                }.labelsHidden().frame(maxWidth: 200)
                Button("Open Agent Tab") {
                    if let instance = snapshot?.instance {
                        coordinator.revealAgentTab(instance.agentID, pairID: host.id)
                    }
                }.disabled(snapshot?.instance == nil)
            }.padding()
            HStack {
                Text(endpoint.isConnected ? snapshot?.status ?? "Loading…" : "Host is offline").font(.caption)
                Spacer()
                if snapshot?.canRestore == true {
                    Button("Restore") { run(.restore(conversationID: conversation)) }.disabled(!canOperate)
                }
                Button("Refresh") { Task { await refresh() } }.disabled(refreshing || !endpoint.isConnected)
            }.padding(.horizontal).padding(.bottom, 8)
            if let issue = issue ?? snapshot?.issue ?? snapshot?.availability {
                Text(issue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.bottom, 8)
            }
            HStack {
                Button("Earlier") { forward = false
                    cursor = snapshot?.olderPageEndID
                }.disabled(snapshot?.olderPageEndID == nil || refreshing)
                Spacer()
                if cursor != nil {
                    Button("Latest") { forward = false
                        cursor = nil
                    }
                    Button("Newer") { forward = true
                        cursor = snapshot?.newerPageStartID
                    }.disabled(snapshot?.newerPageStartID == nil || refreshing)
                }
            }.font(.caption).padding(.horizontal).padding(.bottom, 8)
            Divider()
            RichChatConversation(
                messages: snapshot?.messages ?? [],
                title: snapshot?.title ?? "Orbie",
                onAction: action,
                onReference: { id, path in openFile(id, path: path) },
                imageLoader: { id, path in try await loadArtifact(id, path: path, html: false) },
                htmlLoader: { id, path in try await loadArtifact(id, path: path, html: true) }
            )
            .id(conversation)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let attempt = draft.attempt {
                    HStack {
                        Text("Delivery is unconfirmed. Your draft is kept.").font(.caption)
                        Button("Check Delivery") { Task { await refresh() } }.disabled(refreshing || !canOperate)
                        Button("Retry") { submit(attempt) }.disabled(!canOperate)
                        Button("Discard Attempt") { confirmsDiscardAttempt = true }.disabled(working)
                    }
                }
                HStack(alignment: .bottom) {
                    TextEditor(text: Binding(get: { draft.text }, set: { drafts.setText($0, host: host.id, conversation: conversation) }))
                        .font(.body).frame(minHeight: 54, maxHeight: 110).accessibilityLabel("Message Orbie")
                    Button("Send") {
                        guard let snapshot else { return }
                        do { try submit(drafts.beginSend(host: host.id, snapshot: snapshot)) }
                        catch { issue = error.localizedDescription }
                    }.disabled(!canOperate || snapshot?.instance == nil || snapshot?.availability != nil || draft.attempt != nil || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.text.utf8.count > OrbieChatWire.maximumInputBytes)
                }
                Text("Draft kept on this Mac · Send manually when ready").font(.caption).foregroundStyle(.secondary)
            }.padding()
        }
        .accessibilityIdentifier("remote-orbie-chat")
        .confirmationDialog("Discard the unconfirmed send attempt?", isPresented: $confirmsDiscardAttempt) {
            Button("Discard Attempt", role: .destructive) { drafts.discardAttempt(host: host.id, conversation: conversation) }
        } message: { Text("The Host may already have accepted this message. Check delivery before starting a new send.") }
        .task(id: refreshKey) {
            await refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                await refresh()
            }
        }
        .onDisappear { operation?.cancel()
            fileTask?.cancel()
        }
        .confirmationDialog("Stop waiting for this reply?", isPresented: .init(get: { stopMessage != nil }, set: {
            if !$0 {
                stopMessage = nil
            }
        })) {
            Button("Stop Waiting", role: .destructive) {
                if let stopMessage {
                    run(.stop(conversationID: conversation, messageID: stopMessage))
                }
                stopMessage = nil
            }
        } message: { Text("This does not stop the Agent or resend the message.") }
        .sheet(item: $artifact, onDismiss: {
            if let link = previewFileLink, let preview = previewFiles {
                previewFileLink = nil
                previewFiles = nil
                showFiles(link, preview: preview)
            }
        }) { preview in
            TerminalArtifactPreviewSheet(preview: preview) { link in previewFiles = preview
                previewFileLink = link
                artifact = nil
            }
        }
        .sheet(item: $files) { presentation in
            VStack {
                HStack { Spacer()
                    Button("Close") { files = nil }
                }.padding()
                WorkspaceFileBrowserView(tab: presentation.tab, source: presentation.source)
            }.frame(minWidth: 700, minHeight: 500).accessibilityIdentifier("remote-orbie-files")
        }
        .sheet(item: $attachmentList) { presentation in
            VStack {
                HStack { Text("Attachments").font(.headline)
                    Spacer()
                    Button("Close") { attachmentList = nil }
                }.padding()
                List(presentation.items) { item in
                    Button(item.name) { attachmentList = nil
                        openFile(presentation.messageID, path: item.path)
                    }
                }
            }.frame(minWidth: 420, minHeight: 260)
        }
    }

    private func select(_ id: String) {
        guard id != conversation else { return }
        conversation = id
        snapshot = nil
        cursor = nil
        forward = false
        issue = nil
    }

    private func adopt(_ state: OrbieChatSnapshot, requested: String) throws {
        _ = try drafts.synchronize(host: host.id, snapshot: state, requested: requested)
        if conversation == requested {
            conversation = state.conversationID
            snapshot = state
        }
    }

    private func refresh() async {
        guard !refreshing, !working, endpoint.isConnected, endpoint.isSupported else { return }
        refreshing = true
        defer { refreshing = false }
        let selected = conversation, endingAt = cursor, readsForward = forward
        do {
            let request: ManageOrbieChat.Operation = if readsForward, let endingAt {
                .snapshotForward(conversationID: selected, startingAt: endingAt)
            } else {
                .snapshot(conversationID: selected, endingAt: endingAt)
            }
            let response = try await endpoint.request(request, hostID: snapshot?.hostID ?? target.hostID)
            try Task.checkCancellation()
            guard conversation == selected, cursor == endingAt, forward == readsForward, let state = response.snapshot else { return }
            try adopt(state, requested: selected)
            if let attempt = drafts.draft(host: host.id, conversation: state.conversationID).attempt {
                let receipt = try await endpoint.request(.receipt(conversationID: state.conversationID, id: attempt.id), hostID: attempt.hostID)
                acknowledge(receipt, conversation: state.conversationID)
            }
            issue = nil
        } catch is CancellationError { return }
        catch { issue = error.localizedDescription }
    }

    private func acknowledge(_ response: OrbieChatResponse, conversation: String) {
        if let id = response.acceptedMessageID, let failed = response.acceptedMessageFailed {
            drafts.acknowledge(id, failed: failed, host: host.id, conversation: conversation)
        }
    }

    private func submit(_ attempt: OrbieChatSendAttempt) {
        run(.send(conversationID: conversation, id: attempt.id, text: attempt.text), attempt: attempt)
    }

    private func run(_ request: ManageOrbieChat.Operation, attempt: OrbieChatSendAttempt? = nil) {
        guard canOperate, let captured = snapshot else { return }
        working = true
        operation = Task {
            defer { working = false }
            do {
                let response = try await endpoint.request(
                    request,
                    hostID: attempt?.hostID ?? captured.hostID,
                    creationID: attempt?.creationID ?? captured.creationID,
                    instance: attempt?.instance ?? captured.instance
                )
                try Task.checkCancellation()
                if let state = response.snapshot {
                    try adopt(state, requested: captured.conversationID)
                }
                acknowledge(response, conversation: response.snapshot?.conversationID ?? captured.conversationID)
                if conversation == response.snapshot?.conversationID {
                    cursor = nil
                    forward = false
                }
                issue = nil
            } catch is CancellationError { return }
            catch { issue = error.localizedDescription }
        }
    }

    private func action(_ id: UUID, _ action: String) {
        guard let captured = snapshot, let message = captured.messages.first(where: { $0.id == id }) else { return }
        switch action {
        case "copy": clipboard.setString(message.answer ?? "")
        case "stop": stopMessage = id
        case "give":
            fileTask = Task {
                do {
                    let response = try await endpoint.request(.report(conversationID: captured.conversationID, messageID: id), hostID: captured.hostID)
                    try Task.checkCancellation()
                    if let report = response.report {
                        let previous = drafts.draft(host: host.id, conversation: OrbieChatWire.mainConversation).text
                        drafts.setText(previous.isEmpty ? report : previous + "\n\n" + report, host: host.id, conversation: OrbieChatWire.mainConversation)
                        select(OrbieChatWire.mainConversation)
                    }
                } catch is CancellationError { return }
                catch { issue = error.localizedDescription }
            }
        case "attachments":
            fileTask = Task {
                do {
                    let response = try await endpoint.request(.attachments(conversationID: captured.conversationID, messageID: id), hostID: captured.hostID)
                    try Task.checkCancellation()
                    attachmentList = .init(messageID: id, items: response.attachments ?? [])
                } catch is CancellationError { return }
                catch { issue = error.localizedDescription }
            }
        default:
            if action.hasPrefix("orbiter:") {
                select(String(action.dropFirst("orbiter:".count)))
            } else if action.hasPrefix("workflow:"), let id = UUID(uuidString: String(action.dropFirst("workflow:".count))) {
                coordinator.workflowNavigation.path = [.host(host.id), .configuration(route: host.id, hostID: captured.hostID, id: id)]
                openWindow(id: "workflows")
            }
        }
    }

    private func fileSource(_ id: UUID) async throws -> (OrbieChatFileSource, FileAccess) {
        guard let captured = snapshot, captured.messages.contains(where: { $0.id == id }) else { throw AgentWorkflowError("The source reply is no longer in this view.") }
        let response = try await endpoint.request(.fileSource(conversationID: captured.conversationID, messageID: id), hostID: captured.hostID)
        guard
            let file = response.fileSource, file.messageID == id, file.instance.hostID == captured.hostID else { throw AgentWorkflowError("The source Agent is unavailable.") }
        return try (file, fileAccess(file))
    }

    private func preview(_ id: UUID, path: String) async throws -> TerminalArtifactPreview {
        let (file, access) = try await fileSource(id)
        let destination = try await TerminalFileDestination.resolve(path: path, context: file.context, source: access.source)
        guard let resolved = destination.file else { throw AgentWorkflowError("The link points to a folder.") }
        return access.preview(path, resolved)
    }

    private func loadArtifact(_ id: UUID, path: String, html: Bool) async throws -> Data {
        let ext = (path as NSString).pathExtension.lowercased()
        guard html ? (["html", "htm"].contains(ext) || RichChatHTMLResource.supports(path: path)) : (TerminalArtifactPreview.isImage(path: path) || ext == "svg") else {
            throw AgentWorkflowError("This file type cannot be loaded in the conversation.")
        }
        return try await preview(id, path: path).load()
    }

    private func openFile(_ id: UUID, path: String) {
        fileTask?.cancel()
        fileTask = Task {
            do {
                let (file, access) = try await fileSource(id)
                let destination = try await TerminalFileDestination.resolve(path: path, context: file.context, source: access.source)
                try Task.checkCancellation()
                if let resolved = destination.file, TerminalArtifactPreview.supports(path: resolved) {
                    artifact = access.preview(path, resolved)
                } else {
                    let tab = FileBrowserTab(path: destination.directory, sourcePaneID: file.instance.paneID)
                    tab.selectedFile = destination.file
                    files = .init(tab: tab, source: access.source)
                }
            } catch is CancellationError { return }
            catch { issue = error.localizedDescription }
        }
    }

    private func showFiles(_ link: TerminalFileLinkRequest, preview: TerminalArtifactPreview) {
        fileTask?.cancel()
        fileTask = Task {
            do {
                guard let connection = manager.connection(for: host.id), connection.isHostConnected else { throw AgentWorkflowError("The Host is offline.") }
                let source = FileBrowserSource.remote(hostID: host.id, paneID: link.paneID, connection: connection)
                let destination = try await preview.destination(for: link)
                try Task.checkCancellation()
                if link.opensNewTab {
                    guard
                        let pane = coordinator.remoteSessionStore?.paneState(for: link.paneID, hostId: host.id),
                        RepositoryFileContext(pane: pane) == preview.context, let identity = pane.workspaceIdentity,
                        let target = DetachedTerminalTarget(hostID: host.id, windowID: pane.stableWindowId) else { throw AgentWorkflowError("The source Agent changed. Open the link again.") }
                    coordinator.detachedWindows.request(.fileLink(link, context: preview.context, workspacePane: identity), from: target)
                    let owner = coordinator.detachedWindows.owner(hostID: host.id, windowID: pane.stableWindowId)
                    if !coordinator.detachedWindows.focusNativeWindow(workspaceID: owner) {
                        if let owner {
                            openWindow(id: "detached-terminal", value: owner)
                        } else {
                            openWindow(id: "panes")
                        }
                    }
                    return
                }
                let tab = FileBrowserTab(path: destination.directory, sourcePaneID: link.paneID)
                tab.selectedFile = destination.file
                files = .init(tab: tab, source: source)
            } catch is CancellationError { return }
            catch { issue = error.localizedDescription }
        }
    }
}
