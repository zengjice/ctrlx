import CtrlxCommon
import CtrlxNetworking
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
    @State private var drafts = OrbieChatDrafts()
    @State private var conversation: String
    @State private var snapshot: OrbieChatSnapshot?
    @State private var pagination = ChatPaginationState()
    @State private var refreshRevision = 0
    @State private var working = false
    @State private var issue: String?
    @State private var botRoute: OrbiterManagerRoute?
    @State private var originalRequestID: UUID?
    @State private var operation: Task<Void, Never>?
    @State private var fileTask: Task<Void, Never>?
    @State private var artifact: TerminalArtifactPreview?
    @State private var files: FilesPresentation?
    @State private var previewFileLink: TerminalFileLinkRequest?
    @State private var previewFiles: TerminalArtifactPreview?
    @State private var attachmentList: AttachmentsPresentation?
    @State private var showsSidebar = true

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

    private var canOperate: Bool {
        endpoint.isReady && endpoint.isSupported && !working && snapshot?.isBusy == false
    }

    private var conversations: [OrbieChatSidebar.Item] {
        (snapshot?.conversations ?? [.init(id: conversation, title: "Orbie")]).map {
            .init(id: $0.id, title: $0.title, isDisabled: $0.isDisabled)
        }
    }

    private var olderCursor: UUID? {
        if snapshot?.historySource == .native {
            return snapshot?.chat?.olderPageBeforeID
        }
        return snapshot?.olderPageEndID
    }

    private var canPaginateSnapshot: Bool {
        guard endpoint.isReady, let snapshot, snapshot.conversationID == conversation else { return false }
        return pagination.canPaginate(snapshotSource: snapshot.historySource ?? .saved, conversationID: conversation)
    }

    private var showBots: ((OrbiterManagerRoute.Page) -> Void)? {
        guard snapshot?.botVersion == 1, canOperate else { return nil }
        return { botRoute = .init($0) }
    }

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                if showsSidebar, geometry.size.width >= 840 {
                    OrbieChatSidebar(items: conversations, selection: conversation, select: select, create: showBots.map { show in { show(.create) } }, manage: showBots.map { show in { show(.directory) } })
                }
                content(sidebarAvailable: geometry.size.width >= 840)
            }
        }
        .tint(OrbieChatStyle.accent)
        .background(.background)
        .environment(\.agentModelSwitches, coordinator.agentModelSwitches)
        .environment(\.agentChatQuickPhrases, coordinator.settings.quickPhrases)
        .environment(\.agentChatVoiceCorrection, coordinator.settings.voiceCorrection)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-orbie-chat")
        .onDisappear {
            operation?.cancel()
            fileTask?.cancel()
        }
        .sheet(item: $botRoute, onDismiss: { refreshRevision += 1 }) { route in
            if let snapshot {
                OrbiterBotManager(route: route, hostID: snapshot.hostID, endpoint: endpoint, drafts: drafts, draftHost: host.id) { id in
                    select(id)
                    refreshRevision += 1
                }
            }
        }
        .sheet(item: $artifact, onDismiss: {
            if let link = previewFileLink, let preview = previewFiles {
                previewFileLink = nil
                previewFiles = nil
                showFiles(link, preview: preview)
            }
        }) { preview in
            TerminalArtifactPreviewSheet(preview: preview) { link in
                previewFiles = preview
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
                    Button(item.name) {
                        attachmentList = nil
                        openFile(presentation.messageID, path: item.path, negotiated: false)
                    }
                }
            }.frame(minWidth: 420, minHeight: 260)
        }
    }

    private func content(sidebarAvailable: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if sidebarAvailable {
                    Button { showsSidebar.toggle() } label: { Label("Toggle conversations", symbol: .sidebarLeft) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                OrbieChatPicker(items: conversations, selection: conversation, title: snapshot?.title ?? "Orbie", subtitle: host.displayName, select: select, showBots: showBots)
                    .frame(maxWidth: 320, alignment: .leading)
                Spacer()
                Button {
                    if let instance = snapshot?.instance {
                        coordinator.revealAgentTab(instance.agentID, pairID: host.id)
                    }
                } label: { Label("Open Agent Tab", symbol: .terminal) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Open Agent Tab").disabled(snapshot?.instance == nil)
                Menu {
                    if snapshot?.botVersion == 1 {
                        Button("Create Orbiter…") { botRoute = .init(.create) }.disabled(!canOperate || snapshot?.enabled != true)
                        Button("Manage Orbiters…") { botRoute = .init(.directory) }.disabled(!canOperate)
                    } else {
                        Text("Update the Host Mac to manage Orbiters.")
                    }
                    Button("Original Replies") { originalRequestID = UUID() }
                    Button("Refresh") { refreshRevision += 1 }.disabled(!endpoint.isConnected || working)
                    Button("Earlier Messages") {
                        guard canPaginateSnapshot, let older = olderCursor else { return }
                        pagination.loadEarlier(cursor: older)
                    }.disabled(!canPaginateSnapshot || olderCursor == nil || working)
                    if pagination.isViewingEarlier {
                        Button("Latest Messages") {
                            pagination.returnToLatest(scrollToBottom: true)
                            refreshRevision += 1
                        }
                        Button("Newer Messages") {
                            guard canPaginateSnapshot else { return }
                            pagination.loadNewer(
                                savedNewerCursor: snapshot?.newerPageStartID,
                                isLegacyV1: snapshot?.sharedChatVersion != AgentChatWire.version,
                                scrollToBottomOnLatest: true
                            )
                        }.disabled(!canPaginateSnapshot || !(pagination.canGoNewer || snapshot?.newerPageStartID != nil) || working)
                    }
                } label: { Label("Conversation options", symbol: .ellipsis) }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
            }.padding(.horizontal, 20).padding(.vertical, 12)
            OrbieChatShell(
                endpoint: endpoint,
                conversationID: conversation,
                expectedHostID: target.hostID,
                title: snapshot?.title ?? "Orbie",
                drafts: drafts,
                modelSwitchHostID: host.id,
                pagination: $pagination,
                isVisible: true,
                isActive: true,
                autoFocus: true,
                draftAccessibilityID: "remote-orbie-draft",
                sendAccessibilityID: "remote-orbie-send",
                originalRequestID: originalRequestID,
                refreshRevision: refreshRevision,
                paneForInstance: { instance in
                    instance.flatMap { coordinator.remoteRoomStore?.paneState(for: $0.paneID, hostId: host.id) }
                },
                acknowledge: { completion in
                    guard let connection = manager.connection(for: host.id) else { return }
                    coordinator.remoteRoomStore?.acknowledgeChatReply(completion, connection: connection)
                },
                openTerminal: {
                    if let instance = snapshot?.instance {
                        coordinator.revealAgentTab(instance.agentID, pairID: host.id)
                    }
                },
                openFileReference: { id, path, _, negotiation in
                    openFile(id, path: path, negotiated: negotiation.isNegotiated)
                },
                loadArtifact: { id, path, kind, state, negotiation, reader in
                    try await loadArtifact(id, path: path, kind: kind, captured: state, negotiated: negotiation.isNegotiated, reader: reader)
                },
                onSnapshot: { state in
                    snapshot = state
                },
                onConversationRedirect: { canonical in
                    if conversation != canonical {
                        conversation = canonical
                    }
                },
                onRoleAction: handleRoleAction,
                statusCard: { state in
                    VStack(alignment: .leading, spacing: 6) {
                        if state?.canRestore == true {
                            Button("Restore") { run(.restore(conversationID: conversation)) }.disabled(!canOperate).padding(6)
                        }
                        if let issue = issue ?? state?.issue {
                            Text(issue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.bottom, 6)
                        }
                    }
                }
            )
            .id(conversation)
        }
    }

    private func select(_ id: String) {
        guard id != conversation else { return }
        conversation = id
        snapshot = nil
        pagination = ChatPaginationState()
        issue = nil
    }

    private func run(_ request: ManageOrbieChat.Operation) {
        guard canOperate, let captured = snapshot else { return }
        let selected = conversation
        pagination.invalidateRequests()
        working = true
        operation = Task {
            defer { working = false }
            do {
                _ = try await endpoint.request(
                    request,
                    hostID: captured.hostID,
                    creationID: captured.creationID,
                    instance: captured.instance
                )
                try Task.checkCancellation()
                guard conversation == selected || conversation == captured.conversationID else { return }
                pagination.returnToLatest()
                refreshRevision += 1
                issue = nil
            } catch is CancellationError { return }
            catch {
                if conversation == selected || conversation == captured.conversationID {
                    issue = error.localizedDescription
                }
            }
        }
    }

    private func handleRoleAction(_ id: UUID, _ action: String, _ captured: OrbieChatSnapshot) {
        switch action {
        case "save-bot",
             "preview-bot": botRoute = .init(.reply(captured.conversationID, id))
        case "dismiss-bot": run(.dismissOrbiterSuggestion(messageID: id))
        case "give":
            fileTask?.cancel()
            fileTask = Task {
                do {
                    let response = try await endpoint.request(.report(conversationID: captured.conversationID, messageID: id), hostID: captured.hostID)
                    try Task.checkCancellation()
                    if let report = response.report {
                        let previous = drafts.draft(host: host.id, conversation: OrbieChatWire.mainConversation).text
                        let combined = previous.isEmpty ? report : previous + "\n\n" + report
                        guard combined.utf8.count <= OrbieChatWire.maximumInputBytes else {
                            throw AgentWorkflowError("The Orbie draft is full. Send or shorten it before adding a reply.")
                        }
                        drafts.setText(combined, host: host.id, conversation: OrbieChatWire.mainConversation)
                        select(OrbieChatWire.mainConversation)
                    }
                } catch is CancellationError { return }
                catch { issue = error.localizedDescription }
            }
        case "attachments":
            fileTask?.cancel()
            fileTask = Task {
                do {
                    let response = try await endpoint.request(.attachments(conversationID: captured.conversationID, messageID: id), hostID: captured.hostID)
                    try Task.checkCancellation()
                    attachmentList = .init(messageID: id, items: response.attachments ?? [])
                } catch is CancellationError { return }
                catch { issue = error.localizedDescription }
            }
        default:
            if let target = OrbieChatEndpoint.delegatedAgent(action, hostID: captured.hostID) {
                coordinator.revealAgentTab(target, pairID: host.id)
            } else if action.hasPrefix("orbiter:") {
                select(String(action.dropFirst("orbiter:".count)))
            } else if action.hasPrefix("workflow-run:"), let runID = UUID(uuidString: String(action.dropFirst("workflow-run:".count))) {
                coordinator.workflowNavigation.path = [.host(host.id), .run(route: host.id, hostID: captured.hostID, id: runID)]
                openWindow(id: "workflows")
            } else if action.hasPrefix("workflow:"), let workflowID = UUID(uuidString: String(action.dropFirst("workflow:".count))) {
                coordinator.workflowNavigation.path = [.host(host.id), .configuration(route: host.id, hostID: captured.hostID, id: workflowID)]
                openWindow(id: "workflows")
            }
        }
    }

    private func fileSource(_ id: UUID, captured: OrbieChatSnapshot, negotiated: Bool) async throws -> (OrbieChatFileSource, FileAccess) {
        let response = try await endpoint.request(
            .fileSource(conversationID: captured.conversationID, messageID: id),
            hostID: captured.hostID,
            chatProtocol: negotiated ? AgentChatWire.version : nil
        )
        guard let file = response.fileSource, file.messageID == id, file.instance.hostID == captured.hostID else {
            throw AgentWorkflowError("The source Agent is unavailable.")
        }
        return try (file, fileAccess(file))
    }

    private func loadArtifact(_ id: UUID, path: String, kind: ChatArtifactKind, captured: OrbieChatSnapshot, negotiated: Bool, reader: AgentChatArtifactReader) async throws -> Data {
        guard AgentChatArtifactReader.isSupported(path: path, kind: kind) else {
            throw AgentWorkflowError("This file type cannot be loaded in the conversation.")
        }
        let (file, access) = try await fileSource(id, captured: captured, negotiated: negotiated)
        return try await reader.load(path, messageID: id, instance: file.instance, context: file.context, source: access.source)
    }

    private func openFile(_ id: UUID, path: String, negotiated: Bool) {
        guard let captured = snapshot else { return }
        fileTask?.cancel()
        fileTask = Task {
            do {
                let (file, access) = try await fileSource(id, captured: captured, negotiated: negotiated)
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
                        let pane = coordinator.remoteRoomStore?.paneState(for: link.paneID, hostId: host.id),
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
