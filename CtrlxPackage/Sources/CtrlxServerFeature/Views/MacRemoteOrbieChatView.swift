import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxServerRuntime
import AppKit
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

@MainActor
public struct MacRemoteOrbieChatView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @State private var isWindowVisible = true
    private let remoteEndpointProvider: @MainActor (PairedHost, ViewerConnectionManager) -> OrbieChatEndpoint

    public init() {
        self.remoteEndpointProvider = { .remote($0, manager: $1) }
    }

    init(remoteEndpointProvider: @escaping @MainActor (PairedHost, ViewerConnectionManager) -> OrbieChatEndpoint) {
        self.remoteEndpointProvider = remoteEndpointProvider
    }

    public var body: some View {
        Group {
            if
                let target = coordinator.remoteOrbieChat,
                let host = coordinator.settings.pairedHosts.first(where: { $0.id == target.pairID }),
                let manager = coordinator.viewerConnectionManager {
                RemoteOrbieConversation(
                    host: host,
                    target: target,
                    manager: manager,
                    endpoint: remoteEndpointProvider(host, manager),
                    externalIsVisible: isWindowVisible
                )
                .id(target.id)
            } else {
                ContentUnavailableView(
                    "No Paired Host Selected",
                    symbol: .sparkles,
                    description: "Select a paired Host to open Remote Orbie."
                )
            }
        }
        .frame(minWidth: 560, minHeight: 480)
        .background(RemoteWindowVisibilityObserver(isVisible: $isWindowVisible))
        .macAgentReplyReadWindowGate()
    }
}

private struct RemoteWindowVisibilityObserver: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> Anchor {
        Anchor(onChange: { visible in
            if isVisible != visible {
                isVisible = visible
            }
        })
    }

    func updateNSView(_ view: Anchor, context: Context) {
        view.onChange = { visible in
            if isVisible != visible {
                isVisible = visible
            }
        }
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        NotificationCenter.default.removeObserver(view)
    }

    final class Anchor: NSView {
        var onChange: @MainActor (Bool) -> Void

        init(onChange: @escaping @MainActor (Bool) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) {
            nil
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else {
                onChange(false)
                return
            }
            updateVisibility(for: window)
            let names: [Notification.Name] = [
                NSWindow.didBecomeKeyNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
                NSWindow.willCloseNotification,
            ]
            for name in names {
                NotificationCenter.default.addObserver(self, selector: #selector(windowStateChanged), name: name, object: window)
            }
        }

        @objc
        private func windowStateChanged(_ notification: Notification) {
            guard let window else {
                onChange(false)
                return
            }
            if notification.name == NSWindow.willCloseNotification {
                onChange(false)
            } else {
                updateVisibility(for: window)
            }
        }

        private func updateVisibility(for window: NSWindow) {
            onChange(window.isVisible && !window.isMiniaturized)
        }
    }
}

@MainActor
struct RemoteOrbieConversation: View {
    let host: PairedHost
    let target: OrbieChatNavigation
    let manager: ViewerConnectionManager
    let endpoint: OrbieChatEndpoint
    private let fileAccess: @MainActor (OrbieChatFileSource) throws -> FileAccess
    private let hosts: [OrbieChatSidebar.HostItem]
    private let selectHost: ((String) -> Void)?
    private let externalIsVisible: Bool
    private let usesHiddenTitleBar: Bool
    private let onAttachmentInterrupted: ((String) -> Void)?
    private let onConversationSwitch: (() -> Void)?
    private let onRemoteEditingChange: ((Bool, UUID) -> Void)?
    private let onDismiss: (() -> Void)?
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.openWindow) private var openWindow
    @State private var editingToken = UUID()
    @State private var isEditingRemoteBot = false
    @State private var drafts = OrbieChatDrafts()
    @State private var conversation: String
    @State private var snapshot: OrbieChatSnapshot?
    @State private var pagination = ChatPaginationState()
    @State private var refreshRevision = 0
    @State private var working = false
    @State private var issue: String?
    @State private var botRoute: OrbiterManagerRoute?
    @State private var creation: NewAgentTabConfiguration?
    @State private var confirmsReset = false
    @State private var confirmsClear = false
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
        fileAccess: (@MainActor (OrbieChatFileSource) throws -> FileAccess)? = nil,
        hosts: [OrbieChatSidebar.HostItem] = [],
        selectHost: ((String) -> Void)? = nil,
        externalIsVisible: Bool = true,
        usesHiddenTitleBar: Bool = false,
        onAttachmentInterrupted: ((String) -> Void)? = nil,
        onConversationSwitch: (() -> Void)? = nil,
        onRemoteEditingChange: ((Bool, UUID) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.host = host
        self.target = target
        self.manager = manager
        self.endpoint = endpoint
        self.hosts = hosts
        self.selectHost = selectHost
        self.externalIsVisible = externalIsVisible
        self.usesHiddenTitleBar = usesHiddenTitleBar
        self.onAttachmentInterrupted = onAttachmentInterrupted
        self.onConversationSwitch = onConversationSwitch
        self.onRemoteEditingChange = onRemoteEditingChange
        self.onDismiss = onDismiss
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

    private var activeConversationEntry: OrbieChatConversation? {
        snapshot?.conversations.first(where: { $0.id == conversation })
    }

    private var conversations: [OrbieChatSidebar.Item] {
        (snapshot?.conversations ?? [.init(id: conversation, title: "Orbie")]).map {
            .init(id: $0.id, title: $0.title, icon: $0.icon, isDisabled: $0.isDisabled)
        }
    }

    private var showBots: ((OrbiterManagerRoute.Page) -> Void)? {
        guard snapshot?.botVersion == 1, canOperate else { return nil }
        return { botRoute = .init($0) }
    }

    private var isPresentingRemoteEditor: Bool {
        isEditingRemoteBot || creation != nil
    }

    private var remoteBotEditingHandler: (@MainActor (Bool) -> Void)? {
        guard onRemoteEditingChange != nil else { return nil }
        return { isEditingRemoteBot = $0 }
    }

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                let sidebarVisible = showsSidebar && geometry.size.width >= 840
                if sidebarVisible {
                    OrbieChatSidebar(
                        items: conversations,
                        selection: conversation,
                        select: select,
                        hosts: hosts,
                        selectedHostID: host.id,
                        selectHost: selectHost,
                        create: showBots != nil && snapshot?.enabled == true ? { botRoute = .init(.create) } : nil,
                        manage: showBots.map { show in { show(.directory) } },
                        topTitlebarClearance: usesHiddenTitleBar ? 28 : 0
                    )
                }
                content(sidebarAvailable: geometry.size.width >= 840, sidebarVisible: sidebarVisible)
            }
        }
        .tint(OrbieChatStyle.accent)
        .background(.background)
        .environment(\.agentModelSwitches, coordinator.agentModelSwitches)
        .environment(\.agentChatQuickPhrases, coordinator.settings.quickPhrases)
        .environment(\.agentChatVoiceCorrection, coordinator.settings.voiceCorrection)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-orbie-chat")
        .onExitCommand { onDismiss?() }
        .onChange(of: isPresentingRemoteEditor, initial: true) { _, editing in
            onRemoteEditingChange?(editing, editingToken)
        }
        .onDisappear {
            isEditingRemoteBot = false
            onRemoteEditingChange?(false, editingToken)
            operation?.cancel()
            fileTask?.cancel()
        }
        .sheet(item: $creation) {
            NewAgentTabPanel(
                configuration: $0,
                destinationDescription: "Choose the engine and Provider on \(host.displayName).",
                title: "Create Orbie"
            )
        }
        .sheet(item: $botRoute, onDismiss: {
            isEditingRemoteBot = false
            refreshRevision += 1
        }) { route in
            if let snapshot {
                OrbiterBotManager(
                    route: route,
                    hostID: snapshot.hostID,
                    endpoint: endpoint,
                    drafts: drafts,
                    draftHost: host.id,
                    currentConversationID: conversation,
                    directorySource: .remote(
                        hostID: host.id,
                        connection: manager.connection(for: host.id),
                        supportsBrowsing: coordinator.remoteRoomStore?.hostsSupportingDirectoryBrowsing.contains(host.id) == true,
                        supportsCreation: coordinator.remoteRoomStore?.hostsSupportingDirectoryCreation.contains(host.id) == true,
                        supportsWorktrees: false
                    ),
                    onEditingChange: remoteBotEditingHandler
                ) { id in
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
        .confirmationDialog("Set up Orbie again?", isPresented: $confirmsReset) {
            Button("Set Up Again", role: .destructive) { run(.reset) }
        } message: {
            Text("The existing Agent tab, messages and files will be kept on \(host.displayName).")
        }
        .confirmationDialog("Clear the unstarted request?", isPresented: $confirmsClear) {
            Button("Keep Draft and Clear Request") { run(.clearUnstarted) }
        } message: {
            Text("Only a request that has not started can be cleared. Your draft is kept.")
        }
    }

    private func content(sidebarAvailable: Bool, sidebarVisible: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if sidebarAvailable {
                    Button { showsSidebar.toggle() } label: { Label("Toggle conversations", symbol: .sidebarLeft) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                OrbieChatPicker(
                    items: conversations,
                    selection: conversation,
                    title: snapshot?.title ?? "Orbie",
                    subtitle: host.displayName,
                    icon: activeConversationEntry?.icon,
                    select: select,
                    hosts: hosts,
                    selectedHostID: host.id,
                    selectHost: selectHost,
                    showBots: showBots
                )
                .frame(maxWidth: 320, alignment: .leading)
                Spacer()
                if snapshot?.botRevision != nil {
                    Button { botRoute = .init(.settings(conversation)) } label: { Label("Orbiter Settings…", symbol: .gearshape) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .help("Orbiter Settings…")
                        .disabled(!canOperate)
                        .accessibilityIdentifier("remote-orbie-bot-settings")
                }
                Button { openAgentTab() } label: { Label("Open Agent Tab", symbol: .terminal) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Open Agent Tab").disabled(snapshot?.instance == nil)
                Menu {
                    if snapshot?.botRevision != nil {
                        Button("Orbiter Settings…") { botRoute = .init(.settings(conversation)) }.disabled(!canOperate)
                        Divider()
                    }
                    if snapshot?.botVersion == 1 {
                        Button("Create Orbiter…") { botRoute = .init(.create) }.disabled(!canOperate || snapshot?.enabled != true)
                        Button("Manage Orbiters…") { botRoute = .init(.directory) }.disabled(!canOperate)
                    } else if snapshot != nil {
                        Text("Update the Host Mac to manage Orbiters.")
                    }
                    Divider()
                    Button("Original Replies") { originalRequestID = UUID() }
                    Button("Refresh") { refreshRevision += 1 }.disabled(!endpoint.isConnected || working)
                    if conversation == OrbieChatWire.mainConversation, let snapshot {
                        Divider()
                        Toggle("Enabled on Host", isOn: Binding(get: { snapshot.enabled }, set: { run(.setEnabled($0)) })).disabled(!canOperate)
                        if snapshot.hasCreation {
                            Button("Set Up Again…") { confirmsReset = true }.disabled(!canOperate)
                        }
                        if snapshot.hasUnstartedRequest {
                            Button("Clear Unstarted Request…") { confirmsClear = true }.disabled(!canOperate)
                        }
                    }
                    if let onDismiss {
                        Divider()
                        Button("Close", action: onDismiss).keyboardShortcut(.cancelAction)
                    }
                } label: { Label("Conversation options", symbol: .ellipsis) }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
                    .macKeyboardShortcut(.orbieActions, settings: coordinator.settings.keyboardShortcuts)
                    .help(coordinator.settings.keyboardShortcuts.help("Conversation options", for: .orbieActions))
                    .accessibilityIdentifier("remote-orbie-actions")
            }
            .padding(.leading, usesHiddenTitleBar && !sidebarVisible ? 76 : 20)
            .padding(.trailing, 20)
            .padding(.vertical, 12)
            .background {
                FloatingPanelDragArea(allowsDoubleClickMaximize: true)
                    .accessibilityIdentifier("remote-orbie-titlebar-drag")
            }
            OrbieChatShell(
                endpoint: endpoint,
                conversationID: conversation,
                expectedHostID: target.hostID,
                title: snapshot?.title ?? "Orbie",
                drafts: drafts,
                modelSwitchHostID: host.id,
                pagination: $pagination,
                isVisible: externalIsVisible,
                isActive: true,
                autoFocus: true,
                focusEnabled: botRoute == nil && creation == nil && artifact == nil && files == nil && attachmentList == nil,
                draftAccessibilityID: "remote-orbie-draft",
                sendAccessibilityID: "remote-orbie-send",
                originalRequestID: originalRequestID,
                refreshRevision: refreshRevision,
                hasEmptyState: true,
                paneForInstance: { instance in
                    instance.flatMap { coordinator.remoteRoomStore?.paneState(for: $0.paneID, hostId: host.id) }
                },
                acknowledge: { completion in
                    guard let connection = manager.connection(for: host.id) else { return }
                    coordinator.remoteRoomStore?.acknowledgeChatReply(completion, connection: connection)
                },
                openTerminal: { openAgentTab() },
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
                onOpenWorkflow: { hostID, runID in
                    onDismiss?()
                    coordinator.openMainWorkflows(
                        path: [.host(host.id), .run(route: host.id, hostID: hostID, id: runID)],
                        source: .userSelection,
                        openWindow: openWindow
                    )
                },
                onAttachmentInterrupted: { message in
                    if let onAttachmentInterrupted {
                        onAttachmentInterrupted(message)
                    } else {
                        issue = message
                    }
                },
                onDismiss: { onDismiss?() },
                statusCard: { state in remoteStatusCard(state) },
                emptyState: { state in
                    ContentUnavailableView(
                        state.hasCreation || state.botRevision != nil ? "Start a conversation" : "Set up Orbie",
                        symbol: .sparkles,
                        description: state.availability ?? "Send a message to your Agent on \(host.displayName)."
                    )
                }
            )
            .id(conversation)
        }
    }

    @ViewBuilder
    private func remoteStatusCard(_ state: OrbieChatSnapshot?) -> some View {
        let isDisabledOrbiter = state?.botRevision != nil && activeConversationEntry?.isDisabled == true
        let isOrbieDisabled = conversation == OrbieChatWire.mainConversation && state?.enabled == false
        let needsSetup = conversation == OrbieChatWire.mainConversation && state?.enabled == true && state?.hasCreation == false
        let canRestore = state?.canRestore == true
        let issueText = issue ?? state?.issue
        let hasInlineForm = state?.chat?.form != nil || state?.chat?.questionForms?.isEmpty == false

        if isDisabledOrbiter || isOrbieDisabled || needsSetup || canRestore || (issueText != nil && !hasInlineForm) {
            VStack(alignment: .leading, spacing: 8) {
                if isDisabledOrbiter {
                    Label("This Orbiter is disabled", symbol: .sparkles)
                        .font(.subheadline.weight(.medium))
                    Text("Enable this Orbiter in Settings to send messages or resume its schedule.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Orbiter Settings…") { botRoute = .init(.settings(conversation)) }
                        .disabled(!canOperate)
                        .controlSize(.small)
                } else if isOrbieDisabled {
                    Label("Orbie is disabled on \(host.displayName)", symbol: .sparkles)
                        .font(.subheadline.weight(.medium))
                    Text("Orbie’s tab, messages and draft are kept.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Enable Orbie") { run(.setEnabled(true)) }
                        .disabled(!canOperate)
                        .controlSize(.small)
                } else if needsSetup, let state {
                    Label("Create Orbie on \(host.displayName)", symbol: .sparkles)
                        .font(.subheadline.weight(.medium))
                    Text("Choose the engine and Provider for Orbie.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Set Up Orbie…") { prepareCreation(state) }
                        .disabled(!canOperate)
                        .controlSize(.small)
                } else if canRestore, let state {
                    HStack(spacing: 8) {
                        Label(state.status, symbol: .sparkles)
                            .font(.subheadline.weight(.medium))
                        Spacer(minLength: 0)
                        Button(state.tabClosed ? "Restore" : "Resume") { run(.restore(conversationID: conversation)) }
                            .disabled(!canOperate)
                            .controlSize(.small)
                            .accessibilityIdentifier("Restore")
                    }
                    if let reason = state.availability {
                        Text(reason).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if let issueText {
                    Text(issueText)
                        .font(.caption)
                        .foregroundStyle(issue != nil ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
    }

    private func openAgentTab() {
        guard let instance = snapshot?.instance else { return }
        onDismiss?()
        coordinator.revealAgentTab(instance.agentID, pairID: host.id)
    }

    private func prepareCreation(_ captured: OrbieChatSnapshot) {
        let engines = (coordinator.remoteRoomStore?.launchAgents(for: host.id) ?? []).filter { OrbieChatWire.engineIDs.contains($0.id) }
        creation = NewAgentTabConfiguration(
            id: .init(hostID: host.id, sessionName: "Orbie"),
            initialDirectory: captured.directory,
            agents: engines,
            directorySource: .remote(hostID: host.id, connection: manager.connection(for: host.id), supportsBrowsing: false),
            unavailableReason: engines.isEmpty ? "No supported engines are available on \(host.displayName). Check Settings → Agents." : nil,
            allowsDirectorySelection: false
        ) { request in
            guard let plugin = request.pluginID else { throw AgentWorkflowError("Choose an engine for Orbie.") }
            if conversation == OrbieChatWire.mainConversation {
                pagination.invalidateRequests()
            }
            _ = try await endpoint.request(.create(pluginID: plugin, providerID: request.providerID), hostID: captured.hostID)
            creation = nil
            if conversation == OrbieChatWire.mainConversation {
                pagination.returnToLatest()
                refreshRevision += 1
            }
        }
    }

    private func select(_ id: String) {
        guard id != conversation else { return }
        onConversationSwitch?()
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
                onDismiss?()
                coordinator.revealAgentTab(target, pairID: host.id)
            } else if action.hasPrefix("orbiter:") {
                select(String(action.dropFirst("orbiter:".count)))
            } else if action.hasPrefix("workflow-run:"), let runID = UUID(uuidString: String(action.dropFirst("workflow-run:".count))) {
                onDismiss?()
                coordinator.openMainWorkflows(
                    path: [.host(host.id), .run(route: host.id, hostID: captured.hostID, id: runID)],
                    source: .userSelection,
                    openWindow: openWindow
                )
            } else if action.hasPrefix("workflow:"), let workflowID = UUID(uuidString: String(action.dropFirst("workflow:".count))) {
                onDismiss?()
                coordinator.openMainWorkflows(
                    path: [.host(host.id), .configuration(route: host.id, hostID: captured.hostID, id: workflowID)],
                    source: .userSelection,
                    openWindow: openWindow
                )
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
