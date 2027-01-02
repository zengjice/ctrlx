#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    @MainActor
    struct IOSOrbieChatView: View {
        let host: PairedHost
        let expectedHostID: UUID?
        let openSession: (RoomNavigation) -> Void
        let openWorkflows: ([AgentWorkflowNavigation.Destination]?) -> Void
        @Environment(RoomStore.self) private var sessions
        @Environment(ViewerConnectionManager.self) private var connections
        @Environment(IOSFileBrowserWorkspaceStore.self) private var workspaces
        @Environment(IOSSettings.self) private var settings
        @Environment(\.dismiss) private var dismiss
        @State private var drafts = OrbieChatDrafts()
        @State private var conversation = OrbieChatWire.mainConversation
        @State private var snapshot: OrbieChatSnapshot?
        @State private var pagination = ChatPaginationState()
        @State private var refreshRevision = 0
        @State private var working = false
        @State private var presentationTask: Task<Void, Never>?
        @State private var error: String?
        @State private var creation: NewAgentTabConfiguration?
        @State private var confirmsReset = false
        @State private var confirmsClear = false
        @State private var isResourceExpanded = false
        @State private var artifact: TerminalArtifactPreview?
        @State private var pendingPreviewFiles: TerminalArtifactPreview?
        @State private var pendingPreviewLink: TerminalFileLinkRequest?
        @State private var files: FilesPresentation?
        @State private var attachmentList: [OrbieChatAttachment]?
        @State private var pendingAttachment: OrbieChatAttachment?
        @State private var botRoute: OrbiterManagerRoute?

        init(
            host: PairedHost,
            initialConversation: String = OrbieChatWire.mainConversation,
            expectedHostID: UUID? = nil,
            openSession: @escaping (RoomNavigation) -> Void,
            openWorkflows: @escaping ([AgentWorkflowNavigation.Destination]?) -> Void
        ) {
            self.host = host
            self.expectedHostID = expectedHostID
            self.openSession = openSession
            self.openWorkflows = openWorkflows
            _conversation = State(initialValue: initialConversation)
        }

        private struct FilesPresentation: Identifiable {
            let id = UUID()
            let tab: FileBrowserTab
            let source: FileBrowserSource
        }

        private var endpoint: OrbieChatEndpoint {
            .remote(host, manager: connections)
        }

        private var connection: ViewerConnection? {
            connections.connection(for: host.id)
        }

        private var canOperate: Bool {
            endpoint.isReady && endpoint.isSupported && !working && snapshot?.isBusy != true
        }

        private var activeConversationEntry: OrbieChatConversation? {
            snapshot?.conversations.first(where: { $0.id == conversation })
        }

        var body: some View {
            NavigationStack {
                OrbieChatShell(
                    endpoint: endpoint,
                    conversationID: conversation,
                    expectedHostID: expectedHostID,
                    title: snapshot?.title ?? "Orbie",
                    drafts: drafts,
                    modelSwitchHostID: host.id,
                    pagination: $pagination,
                    isVisible: true,
                    isActive: true,
                    autoFocus: false,
                    draftAccessibilityID: "orbie-composer",
                    sendAccessibilityID: "orbie-send",
                    refreshRevision: refreshRevision,
                    hasEmptyState: true,
                    paneForInstance: { instance in
                        instance.flatMap { sessions.paneState(for: $0.paneID, hostId: host.id) }
                    },
                    acknowledge: { completion in
                        guard let connection else { return }
                        sessions.acknowledgeChatReply(completion, connection: connection)
                    },
                    openTerminal: { openAgent() },
                    openFileReference: { id, path, state, negotiation in
                        openFile(id, path: path, captured: state, negotiated: negotiation.isNegotiated)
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
                        openWorkflows([.host(host.id), .run(route: host.id, hostID: hostID, id: runID)])
                        dismiss()
                    },
                    onAttachmentInterrupted: { error = $0 },
                    statusCard: { state in statusBar(state) },
                    emptyState: { state in
                        ContentUnavailableView(
                            state.hasCreation || state.botRevision != nil ? "Start a conversation" : "Set up Orbie",
                            symbol: .sparkles,
                            description: state.availability ?? "Send a message to your Agent on this Host."
                        )
                    }
                )
                .id(conversation)
                .tint(OrbieChatStyle.accent)
                .navigationTitle(snapshot?.title ?? "Orbie")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Close") { dismiss() }
                    }
                    ToolbarItem(placement: .principal) {
                        Menu {
                            ForEach(snapshot?.conversations ?? [.init(id: OrbieChatWire.mainConversation, title: "Orbie")]) { item in
                                Button { select(item.id) } label: {
                                    if item.id == conversation {
                                        Label(item.isDisabled ? "\(item.title) (Disabled)" : item.title, symbol: .checkmark)
                                    } else {
                                        Text(item.isDisabled ? "\(item.title) (Disabled)" : item.title)
                                    }
                                }
                            }
                            Divider()
                            botActions
                        } label: {
                            HStack(spacing: 4) {
                                OrbieChatIdentity(
                                    title: snapshot?.title ?? "Orbie",
                                    subtitle: host.displayName,
                                    isOrbiter: conversation != OrbieChatWire.mainConversation,
                                    icon: activeConversationEntry?.icon,
                                    compact: true
                                )
                                Symbols.chevronDown.image.font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel("Choose Orbie or Orbiter on \(host.displayName)")
                        .accessibilityIdentifier("orbie-conversation-picker")
                    }
                    ToolbarItem(placement: .topBarTrailing) { options }
                }
                .sheet(item: $creation) {
                    NewAgentTabPanel(configuration: $0, destinationDescription: "Choose the engine and Provider on \(host.displayName).", title: "Create Orbie")
                        .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .sheet(item: $artifact, onDismiss: {
                    if let preview = pendingPreviewFiles, let link = pendingPreviewLink {
                        pendingPreviewFiles = nil
                        pendingPreviewLink = nil
                        presentationTask?.cancel()
                        presentationTask = Task { await showFiles(preview: preview, request: link) }
                    }
                }) { preview in
                    TerminalArtifactPreviewSheet(preview: preview) { link in
                        pendingPreviewFiles = preview
                        pendingPreviewLink = link
                        artifact = nil
                    }
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .sheet(item: $files) { presentation in
                    NavigationStack {
                        WorkspaceFileBrowserView(tab: presentation.tab, source: presentation.source)
                            .navigationTitle("\(host.displayName) · Files")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { files = nil } } }
                    }
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .sheet(isPresented: Binding(get: { attachmentList != nil }, set: {
                    if !$0 {
                        attachmentList = nil
                    }
                }), onDismiss: {
                    if let attachment = pendingAttachment {
                        pendingAttachment = nil
                        showAttachment(attachment)
                    }
                }) {
                    NavigationStack {
                        List(attachmentList ?? []) { item in
                            Button(item.name) { openAttachment(item) }
                        }
                        .overlay {
                            if attachmentList?.isEmpty == true {
                                ContentUnavailableView("No saved attachments", symbol: .docTextFill)
                            }
                        }
                        .navigationTitle("Saved Attachments")
                        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { attachmentList = nil } } }
                    }
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .sheet(item: $botRoute, onDismiss: { refreshRevision += 1 }) { route in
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
                                connection: connection,
                                supportsBrowsing: sessions.hostsSupportingDirectoryBrowsing.contains(host.id),
                                supportsCreation: sessions.hostsSupportingDirectoryCreation.contains(host.id),
                                supportsWorktrees: false
                            )
                        ) { id in
                            select(id)
                            refreshRevision += 1
                        }
                        .preferredColorScheme(settings.appearanceMode.colorScheme)
                    }
                }
                .confirmationDialog("Set up Orbie again?", isPresented: $confirmsReset, titleVisibility: .visible) {
                    Button("Set Up Again", role: .destructive) { run(.reset) }
                } message: { Text("The existing Agent tab, messages and files will be kept on this Host.") }
                .confirmationDialog("Clear the unstarted request?", isPresented: $confirmsClear, titleVisibility: .visible) {
                    Button("Keep Draft and Clear Request") { run(.clearUnstarted) }
                } message: { Text("Only a request that has not started can be cleared. Your device draft is kept.") }
            }
            .onPreferenceChange(ChatResourcePresentationKey.self) { isResourceExpanded = $0 }
            .interactiveDismissDisabled(isResourceExpanded)
            .accessibilityIdentifier("ios-orbie-chat-\(host.id)")
            .onDisappear { presentationTask?.cancel() }
        }

        private func needsStatus(_ state: OrbieChatSnapshot?) -> Bool {
            let isOrbieDisabled = conversation == OrbieChatWire.mainConversation && state?.enabled == false
            let isDisabledOrbiter = state?.botRevision != nil && activeConversationEntry?.isDisabled == true
            return (endpoint.isConnected && !endpoint.isSupported) || error != nil || state?.issue != nil
                || isOrbieDisabled || isDisabledOrbiter
                || state?.canRestore == true || (state?.hasCreation == false && state?.botRevision == nil)
        }

        @ViewBuilder
        private func statusBar(_ state: OrbieChatSnapshot?) -> some View {
            if needsStatus(state) {
                let isOrbieDisabled = conversation == OrbieChatWire.mainConversation && state?.enabled == false
                let isDisabledOrbiter = state?.botRevision != nil && activeConversationEntry?.isDisabled == true
                VStack(alignment: .leading, spacing: 6) {
                    if endpoint.isConnected, !endpoint.isSupported {
                        Label("Update the Host Mac to use Orbie on iPhone.", symbol: .exclamationmarkTriangle).foregroundStyle(.secondary)
                    } else if isDisabledOrbiter {
                        HStack {
                            Label("This Orbiter is disabled", symbol: .sparkles).lineLimit(2)
                            Spacer()
                            Button("Orbiter Settings…") { botRoute = .init(.settings(conversation)) }.disabled(!canOperate)
                        }
                        Text("Enable this Orbiter in Settings to send messages or resume its schedule.")
                            .foregroundStyle(.secondary).lineLimit(3)
                    } else if isOrbieDisabled {
                        HStack {
                            Label("Orbie is disabled on \(host.displayName)", symbol: .sparkles).lineLimit(2)
                            Spacer()
                            Button("Enable Orbie") { run(.setEnabled(true)) }.disabled(!canOperate)
                        }
                        Text("Orbie’s tab, messages and draft are kept.")
                            .foregroundStyle(.secondary).lineLimit(3)
                    } else if let state, state.canRestore || !state.hasCreation {
                        HStack {
                            Label(state.status, symbol: .sparkles).lineLimit(2)
                            Spacer()
                            if state.canRestore {
                                Button(state.tabClosed ? "Restore" : "Resume") { run(.restore(conversationID: conversation)) }.disabled(!canOperate)
                            }
                            if conversation == OrbieChatWire.mainConversation, !state.hasCreation {
                                Button("Create Orbie") { prepareCreation(state) }.disabled(!canOperate)
                            }
                        }
                        if let reason = state.availability {
                            Text(reason).foregroundStyle(.secondary).lineLimit(3)
                        }
                    }
                    if let issue = error ?? state?.issue {
                        HStack(alignment: .top) {
                            Text(issue).textSelection(.enabled)
                            Spacer(minLength: 4)
                            Button("Refresh") { refreshRevision += 1 }.disabled(working || !endpoint.isConnected)
                        }.foregroundStyle(.red)
                    }
                }
                .font(.caption).padding(.horizontal, 16).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        private var options: some View {
            Menu {
                Button { refreshRevision += 1 } label: { Label("Refresh", symbol: .arrowClockwise) }
                Button { openAgent() } label: { Label("Open Agent Tab", symbol: .terminal) }.disabled(snapshot?.instance == nil || working)
                if snapshot?.botRevision != nil {
                    Button { botRoute = .init(.settings(conversation)) } label: { Label("Orbiter Settings…", symbol: .gearshape) }.disabled(!canOperate)
                }
                botActions
                if conversation == OrbieChatWire.mainConversation, let snapshot {
                    Toggle("Enabled on Host", isOn: Binding(get: { snapshot.enabled }, set: { run(.setEnabled($0)) })).disabled(!canOperate)
                    if snapshot.hasCreation {
                        Button("Set Up Again…", role: .destructive) { confirmsReset = true }.disabled(!canOperate)
                    }
                    if snapshot.hasUnstartedRequest {
                        Button("Clear Unstarted Request…") { confirmsClear = true }.disabled(!canOperate)
                    }
                }
                Button {
                    openWorkflows(nil)
                    dismiss()
                } label: { Label("Workflows", symbol: .flowchart) }
            } label: { Symbols.ellipsisCircle.image.frame(width: 32, height: 44) }
                .accessibilityLabel("Conversation options")
        }

        private func select(_ id: String) {
            guard id != conversation else { return }
            conversation = id
            snapshot = nil
            pagination = ChatPaginationState()
            error = nil
        }

        private func run(_ operation: ManageOrbieChat.Operation) {
            guard canOperate, let captured = snapshot else { return }
            let selected = conversation
            pagination.invalidateRequests()
            working = true
            Task {
                defer { working = false }
                do {
                    _ = try await endpoint.request(operation, hostID: captured.hostID, creationID: captured.creationID, instance: captured.instance)
                    guard conversation == selected || conversation == captured.conversationID else { return }
                    pagination.returnToLatest()
                    refreshRevision += 1
                    error = nil
                } catch {
                    if conversation == selected || conversation == captured.conversationID {
                        self.error = error.localizedDescription
                    }
                }
            }
        }

        private func handleRoleAction(_ id: UUID, _ action: String, _ captured: OrbieChatSnapshot) {
            switch action {
            case "save-bot",
                 "preview-bot": botRoute = .init(.reply(captured.conversationID, id))
            case "dismiss-bot": run(.dismissOrbiterSuggestion(messageID: id))
            case "give",
                 "attachments":
                presentationTask?.cancel()
                presentationTask = Task {
                    do {
                        let operation: ManageOrbieChat.Operation = action == "give" ? .report(conversationID: captured.conversationID, messageID: id) : .attachments(conversationID: captured.conversationID, messageID: id)
                        let response = try await endpoint.request(operation, hostID: captured.hostID)
                        try Task.checkCancellation()
                        if let report = response.report {
                            let previous = drafts.draft(host: host.id, conversation: OrbieChatWire.mainConversation).text
                            let combined = [previous, report].filter { !$0.isEmpty }.joined(separator: "\n\n")
                            guard combined.utf8.count <= OrbieChatWire.maximumInputBytes else {
                                throw AgentWorkflowError("The Orbie draft is full. Send or shorten it before adding a reply.")
                            }
                            drafts.setText(combined, host: host.id, conversation: OrbieChatWire.mainConversation)
                            select(OrbieChatWire.mainConversation)
                        } else if let attachments = response.attachments {
                            attachmentList = attachments
                        }
                    } catch is CancellationError { }
                    catch { self.error = error.localizedDescription }
                }
            default:
                if let target = OrbieChatEndpoint.delegatedAgent(action, hostID: captured.hostID) {
                    openAgent(target)
                } else if action.hasPrefix("orbiter:") {
                    select(String(action.dropFirst("orbiter:".count)))
                } else if action.hasPrefix("workflow-run:"), let runID = UUID(uuidString: String(action.dropFirst("workflow-run:".count))) {
                    openWorkflows([.host(host.id), .run(route: host.id, hostID: captured.hostID, id: runID)])
                    dismiss()
                } else if action.hasPrefix("workflow:"), let workflowID = UUID(uuidString: String(action.dropFirst("workflow:".count))) {
                    openWorkflows([.host(host.id), .configuration(route: host.id, hostID: captured.hostID, id: workflowID)])
                    dismiss()
                }
            }
        }

        private func prepareCreation(_ captured: OrbieChatSnapshot) {
            let engines = sessions.launchAgents(for: host.id).filter { OrbieChatWire.engineIDs.contains($0.id) }
            creation = .init(
                id: .init(hostID: host.id, sessionName: "Orbie"),
                initialDirectory: captured.directory,
                agents: engines,
                directorySource: .remote(hostID: host.id, connection: connection, supportsBrowsing: false),
                unavailableReason: engines.isEmpty ? "No supported engines are available on \(host.displayName). Check Settings → Agents." : nil,
                allowsDirectorySelection: false
            ) { request in
                guard let plugin = request.pluginID else { throw AgentWorkflowError("Choose an engine for Orbie.") }
                if conversation == OrbieChatWire.mainConversation {
                    pagination.invalidateRequests()
                }
                _ = try await endpoint.request(.create(pluginID: plugin, providerID: request.providerID), hostID: captured.hostID)
                if conversation == OrbieChatWire.mainConversation {
                    pagination.returnToLatest()
                    refreshRevision += 1
                }
            }
        }

        @ViewBuilder private var botActions: some View {
            if snapshot?.botVersion == 1 {
                Button("Create Orbiter…") { botRoute = .init(.create) }.disabled(!canOperate || snapshot?.enabled != true)
                Button("Manage Orbiters…") { botRoute = .init(.directory) }.disabled(!canOperate)
            } else if snapshot != nil {
                Text("Update the Host Mac to manage Orbiters.")
            }
        }

        private func openAgent(_ target: AgentID? = nil) {
            guard let agent = target ?? snapshot?.instance?.agentID else { return }
            working = true
            presentationTask?.cancel()
            presentationTask = Task {
                defer { working = false }
                do {
                    let available = try await AgentWorkflowEndpoint.remote(host, manager: connections).instances(hostID: agent.hostID)
                    try Task.checkCancellation()
                    guard
                        let current = agent.resolve(in: available, identity: { $0.agentID }).value, current.readiness != .unavailable,
                        let catalog = workspaces.catalogs[host.id], catalog.scope.hostID == current.hostID,
                        let reference = catalog.reference(paneID: current.paneID), let route = catalog.resolve(reference),
                        route.identity.isSamePane(as: current.workspacePane),
                        let window = sessions.windows(for: host.id).first(where: { $0.panes.contains(where: { $0.paneId == route.paneID }) }),
                        let workspace = workspaces.workspace(hostID: host.id, sessionName: route.sessionName) else {
                        throw AgentWorkflowError("Waiting for the Host’s current terminal layout. Try again.")
                    }
                    workspace.selectedID = nil
                    workspace.restoredWindowID = window.id
                    workspace.restoredPaneID = route.paneID
                    workspace.hasPendingTerminalSelection = false
                    workspaces.recordSelection(workspace: workspace, window: window, paneID: route.paneID)
                    workspaces.selectSession(reference.sessionReference)
                    openSession(.init(
                        sessionName: route.sessionName,
                        hostId: host.id,
                        reference: reference.sessionReference,
                        paneSelection: .init(paneID: route.paneID),
                        targetAgentID: current.agentID
                    ))
                    dismiss()
                } catch is CancellationError { }
                catch { self.error = error.localizedDescription }
            }
        }

        private func fileSource(_ messageID: UUID, captured: OrbieChatSnapshot, negotiated: Bool) async throws -> (OrbieChatFileSource, FileBrowserSource) {
            let response = try await endpoint.request(
                .fileSource(conversationID: captured.conversationID, messageID: messageID),
                hostID: captured.hostID,
                chatProtocol: negotiated ? AgentChatWire.version : nil
            )
            guard
                let file = response.fileSource, file.messageID == messageID, let connection, connection.isHostConnected,
                file.instance.hostID == captured.hostID else { throw AgentWorkflowError("The source Agent is unavailable.") }
            let binding = connection.relayClient.workspaceInputState.binding(paneID: file.instance.paneID)
            _ = try binding.expectedPane(current: .pane(pairID: host.id, hostID: captured.hostID, identity: file.instance.workspacePane))
            return (file, .remote(hostID: host.id, paneID: file.instance.paneID, connection: connection))
        }

        private func makePreview(_ file: OrbieChatFileSource, path: String, resolvedPath: String, source: FileBrowserSource) -> TerminalArtifactPreview {
            .init(
                link: .init(path: path, paneID: file.instance.paneID, hostID: host.id), context: file.context, path: resolvedPath,
                inputBinding: .pane(pairID: host.id, hostID: file.instance.hostID, identity: file.instance.workspacePane),
                initialConnectionID: source.connectionID
            ) { [connections, pairID = host.id] in
                connections.connection(for: pairID)
            }
        }

        private func loadArtifact(_ id: UUID, path: String, kind: ChatArtifactKind, captured: OrbieChatSnapshot, negotiated: Bool, reader: AgentChatArtifactReader) async throws -> Data {
            guard AgentChatArtifactReader.isSupported(path: path, kind: kind) else {
                throw AgentWorkflowError("This file type cannot be loaded in the conversation.")
            }
            let (file, source) = try await fileSource(id, captured: captured, negotiated: negotiated)
            return try await reader.load(path, messageID: id, instance: file.instance, context: file.context, source: source)
        }

        private func openFile(_ id: UUID, path: String, captured: OrbieChatSnapshot, negotiated: Bool) {
            presentationTask?.cancel()
            presentationTask = Task {
                do {
                    let (file, source) = try await fileSource(id, captured: captured, negotiated: negotiated)
                    let destination = try await TerminalFileDestination.resolve(path: path, context: file.context, source: source)
                    if let resolved = destination.file, TerminalArtifactPreview.supports(path: resolved) {
                        artifact = makePreview(file, path: path, resolvedPath: resolved, source: source)
                    } else {
                        let tab = FileBrowserTab(path: destination.directory, sourcePaneID: file.instance.paneID)
                        tab.selectedFile = destination.file
                        files = .init(tab: tab, source: source)
                    }
                } catch is CancellationError { }
                catch { self.error = error.localizedDescription }
            }
        }

        private func showFiles(preview: TerminalArtifactPreview, request: TerminalFileLinkRequest) async {
            do {
                guard
                    let connection, let catalog = workspaces.catalogs[host.id],
                    let reference = catalog.reference(paneID: preview.link.paneID), let route = catalog.resolve(reference),
                    let workspace = workspaces.workspace(hostID: host.id, sessionName: route.sessionName),
                    let expectedHost = snapshot?.hostID, catalog.scope.hostID == expectedHost else {
                    throw AgentWorkflowError("Waiting for the source terminal’s current layout. Try again.")
                }
                let destination = try await preview.destination(for: request)
                if request.prefersPreview, let path = destination.file, TerminalArtifactPreview.supports(path: path) {
                    artifact = try preview.replacingFile(with: request, resolvedPath: path)
                    return
                }
                let binding = connection.relayClient.workspaceInputState.binding(paneID: preview.link.paneID)
                let descriptor: HostFileTab
                if connection.relayClient.hostSupportsIndependentResources {
                    guard let session = connection.relayClient.resourceRooms.first(where: { $0.name == route.sessionName }) else {
                        throw AgentWorkflowError("Refresh the source room before opening Files.")
                    }
                    if !request.opensNewTab, let reusable = workspace.tabs.filter({ $0.hostTab?.resourceSessionID != nil }).max(by: { $0.lastSelectedAt < $1.lastSelectedAt })?.hostTab {
                        descriptor = reusable
                    } else {
                        let result = try await ResourceTabClient.request(.init(sessionID: session.id, operation: .open(kind: .files, location: destination.directory)), client: connection.relayClient)
                        guard let created = result.file else { throw AgentWorkflowError("The Host did not return a Files tab.") }
                        descriptor = created
                    }
                } else {
                    descriptor = try await HostFileTabClient.open(connection: connection, sessionName: route.sessionName, paneID: preview.link.paneID, new: request.opensNewTab, inputBinding: binding)
                }
                try Task.checkCancellation()
                _ = try binding.expectedPane(current: connection.relayClient.workspaceInputState.binding(paneID: preview.link.paneID))
                let tab = workspace.adopt(descriptor)
                tab.openTerminalFile(destination, paneID: preview.link.paneID)
                workspace.selectedID = tab.id
                workspace.resourceReturnPanes[.file(tab.id)] = route.identity
                workspace.save()
                workspaces.selectSession(reference.sessionReference)
                openSession(.init(sessionName: route.sessionName, hostId: host.id, reference: reference.sessionReference, restoresSelection: true))
                dismiss()
            } catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }

        private func openAttachment(_ attachment: OrbieChatAttachment) {
            pendingAttachment = attachment
            attachmentList = nil
        }

        private func showAttachment(_ attachment: OrbieChatAttachment) {
            guard let connection else { return }
            let tab = FileBrowserTab(path: (attachment.path as NSString).deletingLastPathComponent)
            tab.selectedFile = attachment.path
            files = .init(tab: tab, source: .remote(hostID: host.id, paneID: nil, connection: connection))
        }
    }
#endif
