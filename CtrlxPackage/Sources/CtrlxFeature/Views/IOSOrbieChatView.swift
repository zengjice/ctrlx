#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import Dependencies
    import SwiftUI

    @MainActor
    struct IOSOrbieChatView: View {
        let host: PairedHost
        let expectedHostID: UUID?
        let openSession: (SessionNavigation) -> Void
        let openWorkflows: () -> Void
        @Environment(SessionStore.self) private var sessions
        @Environment(ViewerConnectionManager.self) private var connections
        @Environment(IOSFileBrowserWorkspaceStore.self) private var workspaces
        @Environment(\.agentWorkflowNavigation) private var workflowNavigation
        @Environment(\.dismiss) private var dismiss
        @Environment(\.scenePhase) private var scenePhase
        @Dependency(ClipboardClient.self) private var clipboard
        @State private var drafts = OrbieChatDrafts()
        @State private var conversation = OrbieChatWire.mainConversation
        @State private var snapshot: OrbieChatSnapshot?
        @State private var history = IOSOrbieChatHistory()
        @State private var refreshing = false
        @State private var working = false
        @State private var presentationTask: Task<Void, Never>?
        @State private var error: String?
        @State private var originalRequestID: UUID?
        @State private var creation: NewAgentTabConfiguration?
        @State private var confirmsReset = false
        @State private var confirmsClear = false
        @State private var confirmsDiscardAttempt = false
        @State private var artifact: TerminalArtifactPreview?
        @State private var pendingPreviewFiles: TerminalArtifactPreview?
        @State private var pendingPreviewLink: TerminalFileLinkRequest?
        @State private var files: FilesPresentation?
        @State private var attachmentList: [OrbieChatAttachment]?
        @State private var pendingAttachment: OrbieChatAttachment?
        @State private var models: AgentModelSnapshot?
        @State private var modelTarget: OrbieChatSnapshot?
        @State private var showsModels = false
        @State private var modelsRevision = 0
        @State private var orbiterOptions: AgentWorkflowAgentCreation?
        @State private var orbiterTarget: OrbieChatSnapshot?
        @State private var showsOrbiters = false
        @FocusState private var composing: Bool

        init(
            host: PairedHost,
            initialConversation: String = OrbieChatWire.mainConversation,
            expectedHostID: UUID? = nil,
            openSession: @escaping (SessionNavigation) -> Void,
            openWorkflows: @escaping () -> Void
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

        private var localDraft: OrbieChatDraft {
            drafts.draft(host: host.id, conversation: conversation)
        }

        private var canOperate: Bool {
            endpoint.isConnected && endpoint.isSupported && !working && snapshot?.isBusy != true
        }

        private var canSend: Bool {
            canOperate && snapshot?.availability == nil && snapshot?.instance != nil && localDraft.attempt == nil
                && !localDraft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && localDraft.text.utf8.count <= OrbieChatWire.maximumInputBytes
        }

        var body: some View {
            NavigationStack {
                VStack(spacing: 0) {
                    statusBar
                    if let snapshot, snapshot.conversationID == conversation {
                        historyBar(snapshot)
                        if snapshot.messages.isEmpty {
                            ContentUnavailableView(
                                snapshot.hasCreation ? "Start a conversation" : "Set up Orbie",
                                systemImage: Symbols.sparkles.rawValue,
                                description: Text(snapshot.availability ?? "Send a message to your Agent on this Host.")
                            )
                        } else {
                            RichChatConversation(
                                messages: snapshot.messages,
                                title: snapshot.title,
                                onAction: action,
                                onReference: { id, path in openFile(id, path: path) },
                                imageLoader: { id, path in try await loadArtifact(id, path: path, html: false) },
                                htmlLoader: { id, path in try await loadArtifact(id, path: path, html: true) },
                                onLoadEarlier: { await refresh(earlier: true) },
                                originalRequestID: originalRequestID,
                                pendingStatus: .init(isConnected: endpoint.isConnected, instance: snapshot.instance)
                            )
                        }
                    } else {
                        Spacer()
                        if refreshing {
                            ProgressView("Loading conversation…")
                        }
                        Spacer()
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { composer }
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
                                Button(item.title) { select(item.id) }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                OrbieChatIdentity(title: snapshot?.title ?? "Orbie", subtitle: host.displayName, isOrbiter: conversation != OrbieChatWire.mainConversation)
                                Symbols.chevronDown.image.font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel("Choose Orbie or Orbiter on \(host.displayName)")
                        .accessibilityIdentifier("orbie-conversation-picker")
                    }
                    ToolbarItem(placement: .topBarTrailing) { options }
                }
                .task(id: refreshKey) {
                    guard scenePhase == .active else { return }
                    await refresh()
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(3)) } catch { return }
                        await refresh()
                    }
                }
                .sheet(item: $creation) { NewAgentTabPanel(configuration: $0, destinationDescription: "Choose the engine and Provider on \(host.displayName).", title: "Create Orbie") }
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
                }
                .sheet(item: $files) { presentation in
                    NavigationStack {
                        WorkspaceFileBrowserView(tab: presentation.tab, source: presentation.source)
                            .navigationTitle("\(host.displayName) · Files")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { files = nil } } }
                    }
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
                }
                .sheet(isPresented: $showsModels) {
                    modelSheet
                }
                .sheet(isPresented: $showsOrbiters) {
                    if let state = orbiterTarget, let options = orbiterOptions {
                        IOSOrbieOrbitersView(host: host, endpoint: endpoint, workflowEndpoint: .remote(host, manager: connections), snapshot: state, options: options) { response, text in
                            if let id = response.createdConversationID {
                                if let text {
                                    drafts.setText(text, host: host.id, conversation: id)
                                }
                                select(id)
                                snapshot = response.snapshot
                            }
                            showsOrbiters = false
                        }
                    }
                }
                .confirmationDialog("Set up Orbie again?", isPresented: $confirmsReset, titleVisibility: .visible) {
                    Button("Set Up Again", role: .destructive) { run(.reset) }
                } message: { Text("The existing Agent tab, messages and files will be kept on this Host.") }
                .confirmationDialog("Clear the unstarted request?", isPresented: $confirmsClear, titleVisibility: .visible) {
                    Button("Keep Draft and Clear Request") { run(.clearUnstarted) }
                } message: { Text("Only a request that has not started can be cleared. Your device draft is kept.") }
                .confirmationDialog("Discard the unconfirmed send?", isPresented: $confirmsDiscardAttempt, titleVisibility: .visible) {
                    Button("Keep Draft and Discard Retry", role: .destructive) { drafts.discardAttempt(host: host.id, conversation: conversation) }
                } message: { Text("The Host may already have received this message. Check its history before sending it as a new message.") }
            }
            .accessibilityIdentifier("ios-orbie-chat-\(host.id)")
            .onDisappear { presentationTask?.cancel() }
        }

        private var refreshKey: String {
            "\(conversation)/\(endpoint.isConnected)/\(endpoint.isSupported)/\(scenePhase == .active)"
        }

        private var needsStatus: Bool {
            !endpoint.isConnected || !endpoint.isSupported || error != nil || snapshot?.issue != nil
                || snapshot?.canRestore == true || snapshot?.hasCreation == false
                || (snapshot?.availability != nil && (snapshot?.messages.contains(where: \.pending) != true || snapshot?.instance?.readiness == .awaitingHuman))
        }

        @ViewBuilder
        private var statusBar: some View {
            if needsStatus {
                VStack(alignment: .leading, spacing: 6) {
                    if !endpoint.isConnected {
                        Label("Host offline · Draft kept on this device", symbol: .exclamationmarkTriangle).foregroundStyle(.secondary)
                    } else if !endpoint.isSupported {
                        Label("Update the Host Mac to use Orbie on iPhone.", symbol: .exclamationmarkTriangle).foregroundStyle(.secondary)
                    } else if let snapshot {
                        if snapshot.canRestore || !snapshot.hasCreation || snapshot.availability != nil {
                            HStack {
                                Label(snapshot.status, symbol: .sparkles).lineLimit(2)
                                Spacer()
                                if snapshot.canRestore {
                                    Button(snapshot.tabClosed ? "Restore" : "Resume") { run(.restore(conversationID: conversation)) }.disabled(!canOperate)
                                }
                                if conversation == OrbieChatWire.mainConversation, !snapshot.hasCreation {
                                    Button("Create Orbie") { prepareCreation(snapshot) }.disabled(!canOperate)
                                }
                            }
                            if let reason = snapshot.availability {
                                Text(reason).foregroundStyle(.secondary).lineLimit(3)
                            }
                        }
                    }
                    if let issue = error ?? snapshot?.issue {
                        HStack(alignment: .top) {
                            Text(issue).textSelection(.enabled)
                            Spacer(minLength: 4)
                            Button("Refresh") { Task { await refresh() } }.disabled(refreshing || !endpoint.isConnected)
                        }.foregroundStyle(.red)
                    }
                }
                .font(.caption).padding(.horizontal, 16).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        @ViewBuilder
        private func historyBar(_ state: OrbieChatSnapshot) -> some View {
            if history.endingAt != nil {
                HStack {
                    Text("Earlier messages").foregroundStyle(.secondary)
                    Spacer()
                    Button("Latest") { Task { await refresh(latest: true) } }
                        .disabled(refreshing || working || !endpoint.isConnected)
                }.font(.caption).padding(.horizontal, 16).padding(.vertical, 6)
            }
        }

        private var composer: some View {
            VStack(alignment: .leading, spacing: 8) {
                if let attempt = localDraft.attempt {
                    HStack {
                        Text("Previous send is unconfirmed. Refresh to check it, or retry the same message.")
                        Spacer(minLength: 4)
                        Button("Retry") { submit(attempt) }.disabled(!canOperate)
                        Button("Discard…") { confirmsDiscardAttempt = true }.disabled(working)
                    }.font(.caption).foregroundStyle(.secondary)
                }
                HStack(alignment: .bottom, spacing: 4) {
                    if snapshot?.instance != nil {
                        Button { loadModels() } label: {
                            Label("Model and reasoning", symbol: .sliderHorizontal3).labelStyle(.iconOnly)
                                .frame(width: 44, height: 44)
                        }.buttonStyle(.plain).foregroundStyle(.secondary).disabled(!canOperate)
                    }
                    TextField("Message \(snapshot?.title ?? "Orbie")…", text: Binding(
                        get: { localDraft.text }, set: { drafts.setText($0, host: host.id, conversation: conversation) }
                    ), axis: .vertical)
                        .lineLimit(1...6).textFieldStyle(.plain).focused($composing)
                        .padding(.leading, 8).padding(.vertical, 6).frame(minHeight: 44)
                        .accessibilityIdentifier("orbie-composer")
                    OrbieSendButton(enabled: canSend) {
                        guard let snapshot else { return }
                        do { try submit(drafts.beginSend(host: host.id, snapshot: snapshot)) }
                        catch { self.error = error.localizedDescription }
                    }
                    .accessibilityIdentifier("orbie-send")
                }.orbieComposerSurface()
                if localDraft.text.utf8.count > OrbieChatWire.maximumInputBytes {
                    Text("Message exceeds 32 KB.").font(.caption).foregroundStyle(.red)
                }
                if !localDraft.text.isEmpty, !canSend {
                    Text("Draft kept on this device · Send manually when ready").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 10).background(.background)
        }

        private var options: some View {
            Menu {
                Button("Original Replies") { originalRequestID = UUID() }
                Button { Task { await refresh() } } label: { Label("Refresh", symbol: .arrowClockwise) }
                Button("Earlier Messages") { Task { await refresh(earlier: true) } }
                    .disabled(snapshot?.olderPageEndID == nil || refreshing || working || !endpoint.isConnected)
                Button { openAgent() } label: { Label("Open Agent Tab", symbol: .terminal) }.disabled(snapshot?.instance == nil || working)
                Button("Model and Reasoning…") { loadModels() }.disabled(!canOperate || snapshot?.instance == nil)
                Button("New Orbiter / Add Existing…") { prepareOrbiters() }.disabled(!canOperate || snapshot?.enabled != true)
                if conversation == OrbieChatWire.mainConversation, let snapshot {
                    Toggle("Enabled on Host", isOn: Binding(get: { snapshot.enabled }, set: { run(.setEnabled($0)) })).disabled(!canOperate)
                    if snapshot.hasCreation {
                        Button("Set Up Again…", role: .destructive) { confirmsReset = true }.disabled(!canOperate)
                    }
                    if snapshot.hasUnstartedRequest {
                        Button("Clear Unstarted Request…") { confirmsClear = true }.disabled(!canOperate)
                    }
                }
                Button { dismiss()
                    openWorkflows()
                } label: { Label("Workflows", symbol: .flowchart) }
            } label: { Symbols.ellipsisCircle.image.frame(width: 32, height: 44) }
                .accessibilityLabel("Conversation options")
        }

        private func select(_ id: String) {
            guard id != conversation else { return }
            conversation = id
            snapshot = nil
            history = .init()
            error = nil
            composing = false
        }

        private func refresh(earlier: Bool = false, latest: Bool = false) async {
            guard !refreshing, !working, endpoint.isConnected, endpoint.isSupported else { return }
            var requestedHistory = history
            if latest {
                requestedHistory.returnToLatest()
            }
            if earlier {
                guard let snapshot, requestedHistory.loadEarlier(than: snapshot) else { return }
            }
            refreshing = true
            let selected = conversation
            defer { refreshing = false }
            do {
                let operation = ManageOrbieChat.Operation.snapshot(conversationID: selected, endingAt: requestedHistory.endingAt)
                let response = try await endpoint.request(operation, hostID: snapshot?.hostID ?? expectedHostID)
                try Task.checkCancellation()
                guard
                    conversation == selected, let state = response.snapshot,
                    let merged = history.merging(state, for: requestedHistory) else { return }
                let current = try adopt(merged, requested: selected, history: requestedHistory)
                error = nil
                if let attempt = drafts.draft(host: host.id, conversation: current).attempt {
                    let receipt = try await endpoint.request(.receipt(conversationID: current, id: attempt.id), hostID: attempt.hostID)
                    acknowledge(receipt, conversation: current)
                }
            } catch is CancellationError { }
            catch {
                if conversation == selected, history.isCurrent(requestedHistory) {
                    self.error = error.localizedDescription
                }
            }
        }

        @discardableResult
        private func adopt(_ state: OrbieChatSnapshot, requested: String, history: IOSOrbieChatHistory = .init()) throws -> String {
            let current = try drafts.synchronize(host: host.id, snapshot: state, requested: requested)
            if conversation == requested {
                conversation = state.conversationID
                self.history = history
                snapshot = state
            }
            return current
        }

        private func run(_ operation: ManageOrbieChat.Operation) {
            guard canOperate, let captured = snapshot else { return }
            history.invalidateRequests()
            working = true
            Task {
                defer { working = false }
                do {
                    let response = try await endpoint.request(operation, hostID: captured.hostID, creationID: captured.creationID, instance: captured.instance)
                    if let state = response.snapshot {
                        _ = try adopt(state, requested: captured.conversationID)
                    }
                    error = nil
                } catch { self.error = error.localizedDescription }
            }
        }

        private func submit(_ attempt: OrbieChatSendAttempt) {
            guard canOperate else { return }
            history.invalidateRequests()
            let selected = conversation
            working = true
            composing = false
            Task {
                defer { working = false }
                do {
                    let response = try await endpoint.request(
                        .send(conversationID: selected, id: attempt.id, text: attempt.text),
                        hostID: attempt.hostID,
                        creationID: attempt.creationID,
                        instance: attempt.instance
                    )
                    let current = try response.snapshot.map { try adopt($0, requested: selected) } ?? selected
                    acknowledge(response, conversation: current)
                    error = nil
                } catch { self.error = error.localizedDescription }
            }
        }

        private func acknowledge(_ response: OrbieChatResponse, conversation: String) {
            if let id = response.acceptedMessageID, let failed = response.acceptedMessageFailed {
                drafts.acknowledge(id, failed: failed, host: host.id, conversation: conversation)
            }
        }

        private func action(_ id: UUID, _ action: String) {
            guard let captured = snapshot, let message = captured.messages.first(where: { $0.id == id }) else { return }
            switch action {
            case "copy": clipboard.setString(message.answer ?? "")
            case "stop": run(.stop(conversationID: conversation, messageID: id))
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
                            drafts.setText([previous, report].filter { !$0.isEmpty }.joined(separator: "\n\n"), host: host.id, conversation: OrbieChatWire.mainConversation)
                            select(OrbieChatWire.mainConversation)
                        } else if let attachments = response.attachments {
                            attachmentList = attachments
                        }
                    } catch is CancellationError { }
                    catch { self.error = error.localizedDescription }
                }
            default:
                if action.hasPrefix("orbiter:") {
                    select(String(action.dropFirst("orbiter:".count)))
                } else if action.hasPrefix("workflow:"), let id = UUID(uuidString: String(action.dropFirst("workflow:".count))) {
                    workflowNavigation?.path = [.host(host.id), .configuration(route: host.id, hostID: captured.hostID, id: id)]
                    dismiss()
                    openWorkflows()
                }
            }
        }

        private func prepareCreation(_ captured: OrbieChatSnapshot) {
            let engines = sessions.launchAgents(for: host.id).filter { ["codex", "claude-code", "traex"].contains($0.id) }
            creation = .init(
                id: .init(hostID: host.id, sessionName: "Orbie"),
                initialDirectory: captured.directory,
                agents: engines,
                directorySource: .remote(hostID: host.id, connection: connection, supportsBrowsing: false),
                unavailableReason: nil,
                allowsDirectorySelection: false
            ) { request in
                guard let plugin = request.pluginID else { throw AgentWorkflowError("Choose an engine for Orbie.") }
                if conversation == OrbieChatWire.mainConversation {
                    history.invalidateRequests()
                }
                let response = try await endpoint.request(.create(pluginID: plugin, providerID: request.providerID), hostID: captured.hostID)
                if conversation == OrbieChatWire.mainConversation {
                    snapshot = response.snapshot
                    history = .init()
                }
            }
        }

        private func prepareOrbiters() {
            guard let snapshot else { return }
            do {
                orbiterOptions = try .remote(hostID: snapshot.hostID, pairID: host.id, connection: connection, store: sessions)
                orbiterTarget = snapshot
                showsOrbiters = true
            } catch { self.error = error.localizedDescription }
        }

        private func openAgent() {
            guard let instance = snapshot?.instance else { return }
            working = true
            presentationTask?.cancel()
            presentationTask = Task {
                defer { working = false }
                do {
                    let current = try await AgentWorkflowEndpoint.remote(host, manager: connections).currentInstance(instance)
                    try Task.checkCancellation()
                    guard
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
                    openSession(.init(sessionName: route.sessionName, hostId: host.id, reference: reference.sessionReference))
                    dismiss()
                } catch is CancellationError { }
                catch { self.error = error.localizedDescription }
            }
        }

        private func fileSource(_ messageID: UUID, captured: OrbieChatSnapshot) async throws -> (OrbieChatFileSource, FileBrowserSource) {
            let response = try await endpoint.request(.fileSource(conversationID: captured.conversationID, messageID: messageID), hostID: captured.hostID)
            guard
                let file = response.fileSource, file.messageID == messageID, let connection, connection.isHostConnected,
                file.instance.hostID == captured.hostID else { throw AgentWorkflowError("The source Agent is unavailable.") }
            let binding = connection.relayClient.workspaceInputState.binding(paneID: file.instance.paneID)
            _ = try binding.expectedPane(current: .pane(pairID: host.id, hostID: captured.hostID, identity: file.instance.workspacePane))
            return (file, .remote(hostID: host.id, paneID: file.instance.paneID, connection: connection))
        }

        private func preview(_ id: UUID, path: String, captured: OrbieChatSnapshot) async throws -> TerminalArtifactPreview {
            let (file, source) = try await fileSource(id, captured: captured)
            let destination = try await TerminalFileDestination.resolve(path: path, context: file.context, source: source)
            guard let resolved = destination.file else { throw AgentWorkflowError("The link points to a folder.") }
            return .init(link: .init(path: path, paneID: file.instance.paneID, hostID: host.id), context: file.context, source: source, path: resolved)
        }

        private func loadArtifact(_ id: UUID, path: String, html: Bool) async throws -> Data {
            guard let captured = snapshot, captured.messages.contains(where: { $0.id == id }) else { throw AgentWorkflowError("The source reply is no longer in this view.") }
            let ext = (path as NSString).pathExtension.lowercased()
            guard html ? (["html", "htm"].contains(ext) || RichChatHTMLResource.supports(path: path)) : (TerminalArtifactPreview.isImage(path: path) || ext == "svg") else {
                throw AgentWorkflowError("This file type cannot be loaded in the conversation.")
            }
            return try await preview(id, path: path, captured: captured).load()
        }

        private func openFile(_ id: UUID, path: String) {
            guard let captured = snapshot else { return }
            presentationTask?.cancel()
            presentationTask = Task {
                do {
                    let (file, source) = try await fileSource(id, captured: captured)
                    let destination = try await TerminalFileDestination.resolve(path: path, context: file.context, source: source)
                    if let resolved = destination.file, TerminalArtifactPreview.supports(path: resolved) {
                        artifact = .init(link: .init(path: path, paneID: file.instance.paneID, hostID: host.id), context: file.context, source: source, path: resolved)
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
                let source = FileBrowserSource.remote(hostID: host.id, paneID: preview.link.paneID, connection: connection)
                let destination = try await preview.destination(for: request)
                if request.prefersPreview, let path = destination.file, TerminalArtifactPreview.supports(path: path) {
                    artifact = .init(link: request, context: preview.context, source: source, path: path)
                    return
                }
                let binding = connection.relayClient.workspaceInputState.binding(paneID: preview.link.paneID)
                let descriptor: HostFileTab
                if connection.relayClient.hostSupportsIndependentResources {
                    guard let session = connection.relayClient.resourceSessions.first(where: { $0.name == route.sessionName }) else {
                        throw AgentWorkflowError("Refresh the source session before opening Files.")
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

        private func loadModels() {
            guard let captured = snapshot else { return }
            modelTarget = captured
            models = nil
            error = nil
            showsModels = true
        }

        private var modelSheet: some View {
            NavigationStack {
                List {
                    if let models {
                        if let reason = models.unavailableReason {
                            Text(reason).foregroundStyle(.secondary)
                        }
                        if let warning = models.catalogWarning {
                            Text(warning).font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(models.models) { model in
                            Section(model.name) {
                                if model.efforts.isEmpty {
                                    Button(model.name) { chooseModel(.init(model: model.id, effort: nil), current: models) }
                                        .disabled(working || models.unavailableReason != nil)
                                } else {
                                    ForEach(model.efforts, id: \.self) { effort in
                                        Button {
                                            chooseModel(.init(model: model.id, effort: effort), current: models)
                                        } label: {
                                            HStack {
                                                Text(effort.capitalized)
                                                Spacer()
                                                if models.selection == .init(model: model.id, effort: effort) {
                                                    Symbols.checkmark.image
                                                }
                                            }
                                        }.disabled(working || models.unavailableReason != nil)
                                    }
                                }
                            }
                        }
                    } else if error == nil {
                        ProgressView("Reading Agent model…")
                    }
                    if let error {
                        Text(error).foregroundStyle(.red)
                    }
                }
                .navigationTitle("Model and Reasoning")
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { showsModels = false } } }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Refresh") { models = nil
                            error = nil
                            modelsRevision += 1
                        }.disabled(working || !endpoint.isConnected)
                    }
                }
                .task(id: modelsRevision) {
                    guard let target = modelTarget else { return }
                    do {
                        models = try await endpoint.request(
                            .models(conversationID: target.conversationID, refresh: true, selection: nil, expectedSelection: nil, runtimeID: nil),
                            hostID: target.hostID,
                            instance: target.instance
                        ).models
                    } catch { self.error = error.localizedDescription }
                }
            }
        }

        private func chooseModel(_ selection: AgentModelSelection, current: AgentModelSnapshot) {
            guard let target = modelTarget, !working else { return }
            working = true
            Task {
                defer { working = false }
                do {
                    models = try await endpoint.request(
                        .models(
                            conversationID: target.conversationID,
                            refresh: false,
                            selection: selection,
                            expectedSelection: current.selection,
                            runtimeID: current.runtimeID
                        ),
                        hostID: target.hostID,
                        instance: target.instance
                    ).models
                    error = nil
                } catch { self.error = error.localizedDescription }
            }
        }
    }
#endif
