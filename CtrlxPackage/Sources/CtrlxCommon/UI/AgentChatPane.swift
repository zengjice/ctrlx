import CtrlxNetworking
import Dependencies
import SwiftUI

/// A pane keeps its terminal and, once opened, chat renderer mounted. Switching
/// presentation does not replace the native Agent or its terminal stream.
@MainActor
public struct AgentChatPane<Terminal: View>: View {
    let endpoint: AgentChatEndpoint?
    let fileSource: ((AgentWorkflowInstance) throws -> FileBrowserSource)?
    let terminal: (Bool) -> Terminal
    let onModeChange: (Bool) -> Void
    let isActive: Bool
    let onActivate: () -> Void
    let showsHeader: Bool
    @Environment(\.agentChatEnabled) private var isChatEnabled
    @Environment(\.agentChatPresentation) private var sharedPresentation
    @State private var localPresentation = AgentChatPresentation()
    @State private var openedChat = false
    @Dependency(PreferencesService.self) private var preferences
    private var canPresentChat: Bool {
        guard isChatEnabled else { return false }
        return endpoint.map { $0.isSupported || (openedChat && !$0.isReady) } ?? false
    }

    private var presentation: AgentChatPresentation {
        sharedPresentation ?? localPresentation
    }

    private var showsChat: Bool {
        get { isChatEnabled && (endpoint.map { presentation.showsChat(for: $0) } ?? false) }
        nonmutating set {
            if let endpoint {
                presentation.setChat(newValue, for: endpoint)
            }
        }
    }

    private var isShowingChat: Bool {
        showsChat && canPresentChat
    }

    public init(endpoint: AgentChatEndpoint?, isActive: Bool = true, showsHeader: Bool = true, onActivate: @escaping () -> Void = { }, fileSource: ((AgentWorkflowInstance) throws -> FileBrowserSource)? = nil, onModeChange: @escaping (Bool) -> Void = { _ in }, @ViewBuilder terminal: @escaping (Bool) -> Terminal) {
        self.endpoint = endpoint
        self.isActive = isActive
        self.onActivate = onActivate
        self.showsHeader = showsHeader
        self.fileSource = fileSource
        self.onModeChange = onModeChange
        self.terminal = terminal
    }

    public var body: some View {
        VStack(spacing: 0) {
            if showsHeader, let endpoint, canPresentChat {
                HStack {
                    Text(endpoint.title).font(.caption.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 8)
                    AgentChatDisplayModePicker(endpoint: endpoint, presentation: presentation)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                Divider()
            }
            ZStack {
                terminal(!isShowingChat)
                    .environment(\.agentChatTerminalVisible, !isShowingChat)
                    .opacity(isShowingChat ? 0 : 1)
                    .allowsHitTesting(!isShowingChat)
                    .accessibilityHidden(isShowingChat)
                if openedChat, let endpoint {
                    AgentChatConversationView(endpoint: endpoint, isVisible: isShowingChat, isActive: isActive, onActivate: onActivate, fileSource: fileSource, openTerminal: { showsChat = false }, preferences: preferences)
                        .id(endpoint.id)
                        .opacity(isShowingChat ? 1 : 0)
                        .allowsHitTesting(isShowingChat)
                        .accessibilityHidden(!isShowingChat)
                }
            }
        }
        .task(id: endpoint?.preferenceKey) {
            updatePresentation()
        }
        .onChange(of: isShowingChat) { updatePresentation() }
    }

    private func updatePresentation() {
        // A mode preference alone must not retain an unsupported Host's Chat offline.
        openedChat = openedChat || isShowingChat
        onModeChange(isShowingChat)
    }
}

private struct AgentChatTerminalVisibilityKey: EnvironmentKey {
    static let defaultValue = true
}

public extension EnvironmentValues {
    var agentChatTerminalVisible: Bool {
        get { self[AgentChatTerminalVisibilityKey.self] }
        set { self[AgentChatTerminalVisibilityKey.self] = newValue }
    }
}

public extension View {
    func agentChat(endpoint: AgentChatEndpoint?, isActive: Bool = true, showsHeader: Bool = true, onActivate: @escaping () -> Void = { }, fileSource: ((AgentWorkflowInstance) throws -> FileBrowserSource)? = nil, onModeChange: @escaping (Bool) -> Void = { _ in }) -> some View {
        AgentChatPane(endpoint: endpoint, isActive: isActive, showsHeader: showsHeader, onActivate: onActivate, fileSource: fileSource, onModeChange: onModeChange) { _ in self }
    }
}

extension AgentChatSnapshot {
    var composerNotice: String? {
        guard let pendingMessage else { return inputIssue }
        // Older Hosts sent this placeholder even for an ordinary running turn.
        // Only suppress the display text. The pending ID still blocks sends.
        if let inputIssue, inputIssue != "This Agent has an unfinished message. Open its terminal for questions or approvals." {
            return inputIssue
        }
        guard pendingMessage.instance.matchesBinding(instance) else {
            return "A previous message is still pending."
        }
        guard instance.readiness != .busy, form == nil, (pendingQuestionCount ?? 0) == 0 else { return nil }
        return "Waiting for the Agent to finish the previous message."
    }
}

@MainActor
struct AgentChatConversationView: View {
    let endpoint: AgentChatEndpoint
    let isVisible: Bool
    var isActive = true
    var onActivate: () -> Void = { }
    let fileSource: ((AgentWorkflowInstance) throws -> FileBrowserSource)?
    let openTerminal: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openTerminalFileLink) private var openFileLink
    @Environment(\.agentWorkflowNavigation) private var workflowNavigation
    #if os(macOS)
        @Environment(\.agentManagementMenu) private var managementMenu
    #endif
    @State private var drafts: ChatDrafts
    @State private var snapshot: AgentChatSnapshot?
    @State private var preview: AgentChatSnapshot?
    @State private var previewRead: Task<Void, Never>?
    @State private var artifactReader = AgentChatArtifactReader()
    @State private var pageCursor: UUID?
    @State private var verifiedReadID: String?
    @State private var lastControlsRead: ContinuousClock.Instant?
    @State private var openTrace = AgentChatOpenTrace()
    @State private var controls: AgentChatSnapshot?
    @State private var controlsIssue: String?
    @State private var formContentHeight: CGFloat?
    @State private var loadedTarget: AgentChatTarget?
    @State private var endingBefore: UUID?
    @State private var textReader = AgentChatTextReader()
    @State private var issue: String?
    @State private var rejectedSend: (instance: AgentWorkflowInstance, text: String)?
    @State private var outgoing: OutgoingMessage?
    @State private var working = false
    @State private var refreshToken: UUID?
    @State private var refreshRevision = 0
    @State private var showsModels = false
    @State private var modelSnapshot: AgentModelSnapshot?
    @State private var modelScope: String?
    @State private var confirmsInterrupt = false
    @State private var confirmsDiscard = false
    @State private var confirmsStopWaiting = false
    @State private var pendingStop: AgentChatPendingMessage?
    @State private var imagePaste: AgentChatImagePaste?
    @State private var uploading = false
    @State private var composerFocused = false
    @State private var navigationTask: Task<Void, Never>?
    @State private var latestRequestID: UUID?
    @State private var readingRevision: UUID?
    @Dependency(ClipboardClient.self) private var clipboard

    init(endpoint: AgentChatEndpoint, isVisible: Bool, isActive: Bool = true, onActivate: @escaping () -> Void = { }, fileSource: ((AgentWorkflowInstance) throws -> FileBrowserSource)?, openTerminal: @escaping () -> Void, preferences: PreferencesService) {
        self.endpoint = endpoint
        self.isVisible = isVisible
        self.isActive = isActive
        self.onActivate = onActivate
        self.fileSource = fileSource
        self.openTerminal = openTerminal
        self._drafts = State(initialValue: ChatDrafts(preferences: preferences, namespace: "agent.chat.draft."))
    }

    private var scope: String {
        if let instance = snapshot?.instance {
            return instance.conversationID.isEmpty ? "process:\(instance.processRuntimeID)" : "conversation:\(instance.pluginID):\(instance.conversationID)"
        }
        return endpoint.target.conversationID.map { "conversation:\(endpoint.target.pluginID):\($0)" } ?? "unresolved"
    }

    private var draft: OrbieChatDraft {
        drafts.draft(host: endpoint.id, conversation: scope)
    }

    private struct OutgoingMessage {
        let attempt: OrbieChatSendAttempt
        let text: String
        var accepted = false

        init(_ attempt: OrbieChatSendAttempt, draft: OrbieChatDraft) {
            self.attempt = attempt
            let names = draft.attachments.map { "[\($0.name)]" }.joined(separator: " ")
            self.text = [draft.text, names].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }

        func shouldDisplay(in state: AgentChatSnapshot) -> Bool {
            attempt.instance.matchesBinding(state.instance)
                && attempt.instance.workingDirectory == state.instance.workingDirectory
                && !state.messages.contains(where: { $0.id == attempt.id })
        }

        var message: RichChatMessage {
            .init(id: attempt.id, text: text, answer: nil, pending: true, issue: accepted ? "Syncing conversation…" : "Sending…", source: .init(attempt.instance))
        }
    }

    private var unconfirmedAttempt: OrbieChatSendAttempt? {
        if let outgoing, !outgoing.accepted, draft.attempt?.id == outgoing.attempt.id {
            return nil
        }
        return draft.attempt
    }

    private var readID: String {
        "\(endpoint.id):\(endpoint.generation?.uuidString ?? ""):\(endpoint.target.workspacePane.windowID):\(endpoint.target.workspacePane.sessionID):\(endpoint.target.pluginID):\(endpoint.target.conversationID ?? ""):\(endpoint.pane?.agentSession?.processRuntimeID ?? ""):\(isVisible):\(endpoint.isReady):\(endpoint.isSupported):\(scenePhase)"
    }

    private var verified: Bool {
        verifiedReadID == readID && loadedTarget == endpoint.target
    }

    private var interaction: AgentChatSnapshot? {
        controls ?? (verified ? snapshot : nil)
    }

    private var pendingQuestionCount: Int {
        interaction?.pendingQuestionCount ?? endpoint.pane?.agentSession?.pendingQuestionIDs?.count ?? 0
    }

    private var canOperate: Bool {
        verified && endpoint.isReady && endpoint.isSupported && !working
    }

    private var canRespond: Bool {
        (controls != nil || verified) && controlsIssue == nil && endpoint.isReady && endpoint.isSupported && !working
    }

    private var sendState: AgentChatSnapshot? {
        guard
            canOperate, controlsIssue == nil, let snapshot, let state = interaction,
            state.hostID == snapshot.hostID, state.instance.matchesBinding(snapshot.instance),
            state.instance.workingDirectory == snapshot.instance.workingDirectory,
            state.workflowID == nil, state.form == nil, pendingQuestionCount == 0,
            state.inputIssue == nil, state.pendingMessage == nil,
            state.instance.readiness == .ready || (state.instance.readiness == .busy && state.canSendWhileBusy == true)
        else { return nil }
        return state
    }

    private var canSend: Bool {
        sendState != nil && !uploading && draft.attempt == nil
            && !draft.messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.messageText.utf8.count <= AgentChatWire.maximumInputBytes
    }

    var body: some View {
        VStack(spacing: 0) {
            if let state = snapshot ?? preview {
                if verified, let workflow = state.workflowID {
                    HStack {
                        Label("Workflow is using this Agent", symbol: .flowchart).font(.caption)
                        Spacer()
                        if let workflowNavigation, let route = endpoint.workflowRoute {
                            Button("View Workflow") {
                                workflowNavigation.open(.init(hostID: state.hostID, runID: workflow, eventID: UUID()), route: route)
                            }
                        }
                        Button("Terminal", action: openTerminal)
                    }.padding(8)
                }
                if verified, endingBefore != nil {
                    HStack {
                        if let readingRevision, let revision = state.historyRevision, readingRevision != revision {
                            Text("New messages available").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("Earlier messages").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Latest") { endingBefore = nil
                            latestRequestID = UUID()
                            refreshRevision += 1
                        }
                    }.padding(8)
                }
                conversation(state)
                    .allowsHitTesting(verified)
                    .onAgentReplyRead(instance: state.instance, pane: endpoint.pane, message: state.messages.last, isLatestPage: verified && isVisible && endingBefore == nil && pageCursor == nil && state.historySyncing != true && state.historyIssue == nil && hasCompleteReply(state), isConnected: endpoint.isReady, perform: endpoint.acknowledge)
                if !verified {
                    Text("Refreshing conversation…").font(.caption).foregroundStyle(.secondary).padding(8)
                } else if state.historySyncing == true {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(endingBefore != nil ? "Loading earlier messages…" : "Syncing recent messages…")
                        Spacer()
                        Button("Terminal", action: openTerminal)
                    }.font(.caption).padding(8)
                }
                if let historyIssue = state.historyIssue {
                    Text(historyIssue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).padding(8)
                }
                if let textIssue = textReader.issue {
                    Text("Complete text could not be loaded: " + textIssue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).padding(8)
                }
            } else if let issue {
                ContentUnavailableView("Chat unavailable", symbol: .textBubbleFill, description: issue)
            } else {
                ProgressView("Reading native conversation…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let form = interaction?.form, case let .permission(request) = form.request, request.requiresNativeApproval == true {
                HStack {
                    Text(request.description).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("Terminal", action: openTerminal)
                }.padding(12).accessibilityIdentifier("agent-chat-native-approval")
            } else if let form = interaction?.form {
                ScrollView {
                    AgentChatFormView(form: form, enabled: canRespond) { value in
                        mutate(.respond(requestID: form.requestID, response: value), instance: interaction?.instance)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { formContentHeight = $0 }
                }.frame(maxHeight: min(formContentHeight ?? 320, 320)).layoutPriority(2).id(form.requestID)
            } else if let forms = interaction?.questionForms, !forms.isEmpty {
                ScrollView {
                    VStack {
                        HStack {
                            Text("Questions").font(.headline)
                            Spacer()
                            Button("Terminal", action: openTerminal)
                        }.padding(.horizontal, 12)
                        ForEach(forms, id: \.requestID) { form in
                            AgentChatFormView(form: form, enabled: canRespond) { value in
                                mutate(.respond(requestID: form.requestID, response: value), instance: interaction?.instance)
                            }.id(form.requestID)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { formContentHeight = $0 }
                }.frame(maxHeight: min(formContentHeight ?? 320, 320)).layoutPriority(2).accessibilityIdentifier("agent-chat-questions")
            } else if pendingQuestionCount > 0 {
                HStack {
                    Label("The Agent has questions for you.", symbol: .textBubbleFill).font(.callout)
                    Spacer(minLength: 4)
                    Button("Answer in Terminal", action: openTerminal)
                }.padding(12).accessibilityIdentifier("agent-chat-native-question")
            }
            if let controlsIssue {
                Text(controlsIssue).font(.caption).foregroundStyle(.secondary).padding(8)
            }
            if let issue, snapshot != nil || preview != nil {
                Text(issue).font(.caption).foregroundStyle(.red).textSelection(.enabled).padding(8)
            }
            if !endpoint.isConnected {
                Text("Host offline · Your draft is kept on this device").font(.caption).padding(8)
            }
            composer
                .frame(maxWidth: 880)
                .frame(maxWidth: .infinity)
                .layoutPriority(1)
        }
        .background(.background)
        .task(id: "\(readID):\(refreshRevision)") {
            guard isVisible, scenePhase == .active, endpoint.isReady, endpoint.isSupported else {
                verifiedReadID = nil
                return
            }
            refreshToken = nil
            let runtime = endpoint.pane?.agentSession?.processRuntimeID
            let replaced = runtime != nil && snapshot != nil && snapshot?.instance.processRuntimeID != runtime
            if loadedTarget != endpoint.target || replaced {
                // SessionStart can arrive after a new Agent's first chat send.
                // Only the verified process may migrate the process-bound draft.
                let discovering = snapshot.map {
                    $0.instance.conversationID.isEmpty && $0.instance.pluginID == endpoint.target.pluginID
                        && $0.instance.workspacePane.isSamePane(as: endpoint.target.workspacePane)
                } == true
                if !discovering || replaced {
                    snapshot = nil
                    pageCursor = nil
                }
                textReader.reset()
                endingBefore = nil
                loadedTarget = endpoint.target
                issue = nil
            }
            if !verified {
                // Reset before discovery. A local snapshot can finish before
                // the independent controls task even starts.
                lastControlsRead = nil
                preview = snapshot == nil ? AgentChatPageCache.shared.latest(for: endpoint) : nil
                openTrace.begin(retained: snapshot?.messages.isEmpty == false, cached: preview != nil)
            }
            while !Task.isCancelled {
                if preview != nil {
                    // Preview media may request workspace files before validation.
                    // Share the first read and never resolve files from a cached root.
                    let read = Task { await refresh() }
                    previewRead = read
                    await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
                    if previewRead == read {
                        previewRead = nil
                    }
                } else {
                    await refresh()
                }
                let delay: Duration = snapshot?.historySyncing == true ? .milliseconds(250) : .seconds(2)
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
        .task(id: "receipt:\(endpoint.id):\(endpoint.generation?.uuidString ?? ""):\(scope):\(unconfirmedAttempt?.id.uuidString ?? ""):\(isVisible):\(endpoint.isReady):\(endpoint.isSupported):\(scenePhase)") {
            await observeReceipt()
        }
        .task(id: modelReadID) { await refreshModels() }
        .onChange(of: automaticTextRead, initial: true) { _, read in synchronizeTextReads(read) }
        .onDisappear {
            textReader.reset()
        }
        .task(id: readID) {
            controls = nil
            controlsIssue = nil
            guard isVisible, scenePhase == .active, endpoint.isReady, endpoint.isSupported else { return }
            // A fast snapshot already includes the form. Slow history must never
            // hold up a question, including on a cold open.
            var delay = Duration.milliseconds(200)
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) } catch { return }
                delay = .seconds(1)
                let started = ContinuousClock.now
                if let lastControlsRead, started - lastControlsRead < .milliseconds(900) {
                    continue
                }
                do {
                    let response = try await endpoint.request(.snapshot(endingBefore: nil), controlsOnly: true)
                    try Task.checkCancellation()
                    if let lastControlsRead, lastControlsRead > started {
                        continue
                    }
                    lastControlsRead = started
                    controls = response.snapshot
                    controlsIssue = nil
                    if
                        let latest = controls?.historyRevision, let state = snapshot,
                        state.historyRevision != latest, controls?.instance.matchesBinding(state.instance) == true,
                        refreshToken == nil, !working {
                        refreshRevision += 1
                    }
                } catch is CancellationError { return }
                catch {
                    guard !Task.isCancelled else { return }
                    if let lastControlsRead, lastControlsRead > started {
                        continue
                    }
                    controls = nil
                    controlsIssue = "Question controls could not be refreshed: " + error.localizedDescription
                }
            }
        }
        .sheet(isPresented: $showsModels) {
            if let instance = snapshot?.instance {
                ChatModelPicker(instance: instance) { request in
                    let response = try await endpoint.request(.models(refresh: request.refresh, selection: request.selection, expectedSelection: request.expectedSelection, runtimeID: request.runtimeID), instance: instance)
                    guard let models = response.models else { throw AgentWorkflowError("The Host returned no model controls.") }
                    guard snapshot?.instance.matchesBinding(instance) == true else { throw AgentWorkflowError("The Agent changed. Reopen the model picker.") }
                    modelScope = modelBinding
                    modelSnapshot = models
                    return models
                }
            }
        }
        .confirmationDialog("Interrupt the current Agent turn?", isPresented: $confirmsInterrupt) {
            Button("Interrupt", role: .destructive) { mutate(.interrupt) }
        } message: { Text("Your chat draft is kept. The Agent remains in its current terminal session.") }
        .confirmationDialog("Discard the unconfirmed send?", isPresented: $confirmsDiscard) {
            Button("Keep Draft and Discard Retry", role: .destructive) { drafts.discardAttempt(host: endpoint.id, conversation: scope) }
        } message: { Text("The Host may already have received it. Check the conversation before submitting it as a new message.") }
        .confirmationDialog("Stop waiting for this message?", isPresented: $confirmsStopWaiting, presenting: pendingStop) { pending in
            Button("Stop Waiting", role: .destructive) { mutate(.stopWaiting(pending)) }
        } message: { _ in Text("This only releases the saved wait. It does not interrupt the Agent, undo its work, or resend the message. Your draft is kept.") }
    }

    private var remoteHostID: String? {
        // FileBrowserSource uses the pair ID for remote Hosts and "local" locally.
        guard let state = snapshot, let fileSource, let source = try? fileSource(state.instance), source.id != "local" else { return nil }
        return source.id
    }

    @ViewBuilder
    private func conversation(_ state: AgentChatSnapshot) -> some View {
        let content = RichChatConversation(messages: presentedMessages(state), title: endpoint.title, onAction: action, onReference: { _, path in
            guard let instance = snapshot?.instance else { return }
            openFileLink?(.init(path: path, paneID: instance.paneID, hostID: remoteHostID, prefersPreview: true))
        }, imageLoader: { id, path in try await loadArtifact(id, path: path, html: false) }, htmlLoader: { id, path in try await loadArtifact(id, path: path, html: true) }, onRendered: openTrace.didRender, onLoadEarlier: earlierAction(state), latestRequestID: latestRequestID, pendingStatus: .init(isConnected: endpoint.isConnected, instance: state.instance), plainReplies: true, inputPreviewIDs: Set(state.textReferences.filter { $0.part == .input && textReader.value($0) == nil }.map(\.messageID)))
        #if os(macOS)
            if let managementMenu {
                content.agentContextMenu { managementMenu(remoteHostID, state.instance.paneID) }
            } else {
                content
            }
        #else
            content
        #endif
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !draft.attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(draft.attachments) { attachment in
                            HStack(spacing: 6) {
                                Label(attachment.name, symbol: .paperclip).lineLimit(1)
                                Button {
                                    drafts.setAttachments(draft.attachments.filter { $0.id != attachment.id }, host: endpoint.id, conversation: scope)
                                } label: { Symbols.xmark.image.frame(width: 28, height: 28) }
                                    .accessibilityLabel("Remove \(attachment.name)")
                                    .disabled(draft.attempt != nil)
                            }
                            .font(.caption).padding(8).background(.quaternary, in: .rect(cornerRadius: 8))
                            .accessibilityIdentifier("agent-chat-attachment")
                        }
                    }
                }
                .frame(height: 44).scrollIndicators(.hidden)
            }
            if let attempt = unconfirmedAttempt {
                HStack {
                    Text("Previous send is unconfirmed.").font(.caption)
                    Button("Check") { checkReceipt(attempt) }.disabled(!canOperate)
                    Button("Discard…") { confirmsDiscard = true }.disabled(working)
                }
            }
            if verified, let snapshot, let rejectedSend, rejectedSend.text == draft.messageText, rejectedSend.instance.matchesBinding(snapshot.instance) {
                Text("The Agent could not accept this message. Your draft was kept. Check its terminal before trying again.")
                    .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("agent-chat-send-rejected")
            }
            if verified, snapshot?.workflowID == nil, let state = interaction, let reason = state.composerNotice {
                HStack {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("agent-chat-input-notice")
                    Spacer(minLength: 4)
                    if state.inputIssue != nil {
                        Button("Terminal", action: openTerminal)
                    }
                    if let pending = state.pendingMessage {
                        Button("Stop Waiting…") { confirmStopWaiting(pending) }
                            .disabled(!canOperate).accessibilityIdentifier("agent-chat-stop-waiting")
                    }
                }
            }
            AgentChatInputTools(
                text: text,
                endpoint: endpoint,
                instance: snapshot?.instance,
                draftID: scope,
                isVisible: isVisible,
                enabled: canOperate && snapshot?.instance != nil && draft.attempt == nil,
                openTerminal: openTerminal,
                report: { issue = $0 },
                imagePaste: $imagePaste,
                uploading: $uploading,
                receiveAttachments: { captured, attachments in
                    guard isVisible, captured.matches(snapshot?.instance, draftID: scope) else { return }
                    let saved = drafts.draft(host: endpoint.id, conversation: captured.draftID)
                    guard saved.attempt == nil else { return }
                    drafts.setAttachments(saved.attachments + attachments, host: endpoint.id, conversation: captured.draftID)
                },
                isEditing: composerFocused,
                editor: { composerEditor },
                model: { modelButton },
                refresh: { refreshButton },
                navigation: { navigationTools }
            )

        }.padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func focusComposer() {
        composerFocused = true
        onActivate()
    }

    private var composerEditor: some View {
        HStack(alignment: .bottom, spacing: 0) {
            Group {
                #if os(macOS)
                    ChatTextComposer(text: text, autoFocus: false, focusID: isVisible && isActive ? endpoint.id : nil, undoID: endpoint.id + ":" + scope, onFocus: focusComposer, onBlur: { composerFocused = false }, send: send, dismiss: { }, accessibilityID: "agent-chat-draft")
                        .onImagePaste(receive: pasteImages, error: { issue = $0 })
                #else
                    AgentWorkflowTextInput(title: "Message \(endpoint.title)…", text: text, isEditable: true, receive: pasteImages, pasteError: { issue = $0 }, lines: 1...6, accessibilityID: "agent-chat-draft", onFocus: focusComposer, onBlur: { composerFocused = false }, isVisible: isVisible, includesImageMarkers: false, verticalInset: 4)
                        .id(endpoint.id + ":" + scope)
                #endif
            }
            .padding(.vertical, 9)
            .frame(minHeight: OrbieSendButton.minimumHitSize)
            if interaction?.instance.readiness == .busy, interaction?.workflowID == nil, !canSend {
                Button { confirmsInterrupt = true } label: {
                    Symbols.stopFill.image.frame(width: OrbieSendButton.minimumHitSize, height: OrbieSendButton.minimumHitSize).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(OrbieChatStyle.accent)
                .disabled(!canOperate).accessibilityLabel("Interrupt Agent")
            } else {
                OrbieSendButton(enabled: canSend, compact: true, send: send).accessibilityIdentifier("agent-chat-send")
            }
        }
        .padding(.leading, 12)
        .background {
            // The border is more compact than the 44-point button hit targets.
            RoundedRectangle(cornerRadius: 16)
                .fill(.background)
                .strokeBorder(.primary.opacity(0.12))
                .padding(.vertical, 7)
        }
    }

    private var modelButton: some View {
        Button { showsModels = true } label: {
            HStack(spacing: 5) {
                Text(modelTitle).lineLimit(1).truncationMode(.middle)
                Symbols.chevronDown.image.font(.caption2)
            }
        }
        .frame(minHeight: 44)
        .buttonStyle(.borderless)
        .accessibilityLabel("Model and reasoning: \(modelTitle)")
        .accessibilityIdentifier("agent-chat-model")
        .disabled(!canOperate || snapshot?.instance.readiness != .ready || snapshot?.workflowID != nil)
    }

    private var navigationSize: CGFloat {
        #if os(iOS)
            44
        #else
            24
        #endif
    }

    private var refreshButton: some View {
        Button { refreshRevision += 1
        } label: {
            ZStack {
                if working {
                    ProgressView().controlSize(.small)
                } else {
                    Symbols.arrowClockwise.image
                }
            }.frame(width: navigationSize, height: 44)
        }
        .buttonStyle(.plain)
        .disabled(!endpoint.isConnected || working)
        .accessibilityIdentifier("agent-chat-refresh")
        .accessibilityLabel(working ? "Agent operation in progress" : "Refresh chat")
    }

    private var navigationTools: some View {
        HStack(spacing: 0) {
            navigationButton(.down, symbol: .arrowDown, label: "Send Down Arrow", id: "agent-chat-down")
            navigationButton(.up, symbol: .arrowUp, label: "Send Up Arrow", id: "agent-chat-up")
        }
    }

    private var navigationState: AgentChatSnapshot? {
        guard
            canOperate, controlsIssue == nil, endpoint.supportsNavigation,
            let state = interaction, let snapshot,
            state.instance.matchesBinding(snapshot.instance), state.instance.workingDirectory == snapshot.instance.workingDirectory,
            state.workflowID == nil, state.canNavigate == true, state.navigationSelection != nil else { return nil }
        return state
    }

    private func navigationButton(_ key: TmuxKey, symbol: Symbols, label: String, id: String) -> some View {
        Button {
            guard
                let state = navigationState else { return }
            let receivedAt = ContinuousClock.now
            let previous = navigationTask
            navigationTask = Task {
                await previous?.value
                do {
                    try await endpoint.sendNavigation(key, snapshot: state, receivedAt: receivedAt)
                } catch {
                    issue = error.localizedDescription
                }
            }
        } label: {
            symbol.image.frame(width: navigationSize, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(navigationState == nil)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    private func pasteImages(_ sources: [AgentWorkflowImageSource]) {
        guard isVisible, canOperate, draft.attempt == nil, let instance = snapshot?.instance else {
            issue = "Wait for the current Agent chat to be ready before pasting images."
            return
        }
        imagePaste = .init(scope: .init(instance: instance, draftID: scope), sources: sources)
    }

    private var modelTitle: String {
        guard let binding = modelBinding, modelScope == binding, let selection = modelSnapshot?.selection else { return "Model & Effort" }
        let name = modelSnapshot?.models.first { $0.id == selection.model }?.name ?? selection.model
        return [name, selection.effort?.capitalized].compactMap { $0 }.joined(separator: " · ")
    }

    private var text: Binding<String> {
        let host = endpoint.id, conversation = scope
        // Native IME callbacks can outlive the editor's displayed conversation.
        return .init(get: { drafts.draft(host: host, conversation: conversation).text }, set: { drafts.setText($0, host: host, conversation: conversation) })
    }

    private var modelBinding: String? {
        guard verified, let state = snapshot else { return nil }
        let instance = state.instance
        return "\(endpoint.id):\(state.hostID):\(instance.pluginID):\(instance.processRuntimeID):\(instance.conversationID):\(instance.workingDirectory)"
    }

    private var modelReadID: String? {
        guard isVisible, scenePhase == .active, endpoint.isReady, endpoint.isSupported, !working, !showsModels, let modelBinding else { return nil }
        return "\(modelBinding):\(endpoint.generation?.uuidString ?? ""):\(refreshRevision)"
    }

    private func refreshModels() async {
        guard !Task.isCancelled, let id = modelReadID, let binding = modelBinding, let instance = snapshot?.instance else { return }
        if modelScope != binding {
            modelSnapshot = nil
            modelScope = binding
        }
        while !Task.isCancelled {
            do {
                let response = try await endpoint.request(.models(refresh: false, selection: nil, expectedSelection: nil, runtimeID: nil), instance: instance)
                try Task.checkCancellation()
                guard modelReadID == id, snapshot?.instance.matchesBinding(instance) == true else { return }
                modelSnapshot = response.models
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, modelReadID == id else { return }
                // Optional metadata failure must not stop history, forms or receipts.
                modelSnapshot = nil
            }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    private func refresh() async {
        guard !working, refreshToken == nil else { return }
        let token = UUID()
        refreshToken = token
        defer {
            if refreshToken == token {
                refreshToken = nil
            }
        }
        let target = endpoint.target
        let readingID = readID
        do {
            // Discovery follows the current pane, including a replacement process
            // before SessionStart. Mutations still require the exact binding.
            let started = ContinuousClock.now
            let cursor = endingBefore
            let base = pageCursor == cursor ? snapshot ?? preview : nil
            let response = try await endpoint.request(.snapshot(endingBefore: cursor), hostID: snapshot?.hostID, previousPage: base, measureOpen: openTrace.needsMeasurement)
            try Task.checkCancellation()
            guard refreshToken == token, readID == readingID, endingBefore == cursor, target == loadedTarget, let state = response.snapshot else { return }
            openTrace.received(response.openTiming, since: started, remote: endpoint.generation != nil, hasMessages: !state.messages.isEmpty)
            if lastControlsRead.map({ $0 <= started }) ?? true {
                lastControlsRead = started
                controls = nil
                controlsIssue = nil
            }
            try adopt(state)
            verifiedReadID = readingID
            issue = nil
        } catch is CancellationError { return }
        catch {
            if !Task.isCancelled, refreshToken == token, loadedTarget == target {
                preview = nil
                issue = error.localizedDescription
            }
        }
    }

    private func observeReceipt() async {
        guard
            isVisible, scenePhase == .active, endpoint.isReady, endpoint.isSupported,
            let attempt = unconfirmedAttempt else { return }
        let conversation = scope
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(2))
                guard scope == conversation, draft.attempt?.id == attempt.id else { return }
                let receipt = try await endpoint.request(.receipt(attempt.id), instance: attempt.instance)
                try Task.checkCancellation()
                guard scope == conversation, draft.attempt?.id == attempt.id else { return }
                acknowledge(receipt, conversation: conversation)
                if receipt.acceptedMessageID == attempt.id {
                    return
                }
            } catch is CancellationError { return }
            catch {
                // A missing receipt never retries the send. Keep checking while visible.
                guard !Task.isCancelled, !working else { continue }
                issue = error.localizedDescription
            }
        }
    }

    private func adopt(_ incoming: AgentChatSnapshot) throws {
        var state = incoming
        if let previous = snapshot ?? preview, pageCursor == endingBefore || (state.messages.isEmpty && state.historySyncing == true) {
            state.preserveHistoryIfNeeded(from: previous)
        }
        if let previous = snapshot?.instance, previous.conversationID.isEmpty, previous.matchesProcess(state.instance), !state.instance.conversationID.isEmpty {
            try drafts.migrate(host: endpoint.id, from: scope, to: "conversation:\(state.instance.pluginID):\(state.instance.conversationID)")
        } else if snapshot == nil {
            let destination = state.instance.conversationID.isEmpty ? "process:\(state.instance.processRuntimeID)" : "conversation:\(state.instance.pluginID):\(state.instance.conversationID)"
            try drafts.migrate(host: endpoint.id, from: scope, to: destination)
        }
        if endingBefore == nil {
            AgentChatPageCache.shared.save(state, for: endpoint)
        }
        // A busy follow-up can steer the current turn without generating a
        // separate native row. Never merge by text or persist a local echo.
        if
            let outgoing, outgoing.accepted,
            !outgoing.shouldDisplay(in: state) || state.historySyncing != true || outgoing.attempt.instance.readiness == .busy {
            self.outgoing = nil
        }
        pageCursor = endingBefore
        preview = nil
        snapshot = state
    }

    private func send() {
        guard canSend, let state = sendState else { return }
        do {
            let input = draft
            let attempt = try drafts.beginSend(host: endpoint.id, conversation: scope, hostID: state.hostID, instance: state.instance, clearComposer: true)
            rejectedSend = nil
            outgoing = OutgoingMessage(attempt, draft: input)
            refreshToken = nil
            endingBefore = nil
            latestRequestID = attempt.id
            submit(attempt)
        } catch { issue = error.localizedDescription }
    }

    private func submit(_ attempt: OrbieChatSendAttempt) {
        let conversation = scope
        let target = endpoint.target
        working = true
        Task { @MainActor in
            defer {
                if outgoing?.accepted == false {
                    outgoing = nil
                    drafts.restoreUnconfirmedInput(attempt.id, host: endpoint.id, conversation: conversation)
                }
                working = false
            }
            do {
                let response = try await endpoint.request(.send(id: attempt.id, text: attempt.text), instance: attempt.instance)
                if response.acceptedMessageID == attempt.id {
                    acknowledge(response, conversation: conversation)
                    outgoing?.accepted = response.acceptedMessageFailed != true
                }
                guard loadedTarget == target else { return }
                if loadedTarget == endpoint.target, let state = response.snapshot {
                    try adopt(state)
                } else {
                    refreshRevision += 1
                }
                issue = nil
            } catch {
                if loadedTarget == target {
                    issue = error.localizedDescription
                }
            }
        }
    }

    private func acknowledge(_ response: AgentChatResponse, conversation: String) {
        guard let id = response.acceptedMessageID else { return }
        let failed = response.acceptedMessageFailed == true
        let attempt = drafts.draft(host: endpoint.id, conversation: conversation).attempt
        guard let attempt, attempt.id == id else { return }
        drafts.acknowledge(id, failed: failed, host: endpoint.id, conversation: conversation)
        if failed, conversation == scope {
            rejectedSend = (attempt.instance, draft.messageText)
        }
    }

    private func checkReceipt(_ attempt: OrbieChatSendAttempt) {
        let conversation = scope
        let target = endpoint.target
        working = true
        Task { @MainActor in
            defer { working = false }
            do {
                let response = try await endpoint.request(.receipt(attempt.id), instance: attempt.instance)
                acknowledge(response, conversation: conversation)
                guard loadedTarget == target else { return }
                issue = response.acceptedMessageID == nil ? "No saved receipt yet. Check the terminal before sending again." : nil
            } catch {
                if loadedTarget == target {
                    issue = error.localizedDescription
                }
            }
        }
    }

    private func mutate(_ operation: ManageAgentChat.Operation, instance: AgentWorkflowInstance? = nil) {
        let allowed = if case .respond = operation {
            canRespond
        } else {
            canOperate
        }
        guard allowed, let instance = instance ?? snapshot?.instance else { return }
        let target = endpoint.target
        let conversation = scope
        working = true
        Task { @MainActor in
            defer { working = false }
            do {
                let controlsOnly = if case .respond = operation {
                    true
                } else {
                    false
                }
                let response = try await endpoint.request(operation, instance: instance, controlsOnly: controlsOnly)
                if case let .stopWaiting(pending) = operation, response.acceptedMessageID == pending.id {
                    let original = pending.instance
                    let scopes = Set([conversation, "process:\(original.processRuntimeID)", "conversation:\(original.pluginID):\(original.conversationID)"])
                    for conversation in scopes {
                        drafts.acknowledge(pending.id, failed: true, host: endpoint.id, conversation: conversation)
                    }
                }
                guard loadedTarget == target else { return }
                if loadedTarget == endpoint.target, let state = response.snapshot {
                    if case .respond = operation {
                        lastControlsRead = .now
                        controls = state
                    } else {
                        try adopt(state)
                    }
                } else {
                    refreshRevision += 1
                }
                issue = nil
            } catch {
                if loadedTarget == target {
                    issue = error.localizedDescription
                }
            }
        }
    }

    private struct AutomaticTextRead: Equatable {
        let scope: AgentChatTextReader.Scope
        let references: [AgentChatTextReference]
    }

    private var automaticTextRead: AutomaticTextRead? {
        guard verified, isVisible, scenePhase == .active, endpoint.isReady, let snapshot else { return nil }
        let messages = Set(snapshot.messages.map(\.id))
        return .init(scope: .init(viewID: readID, instance: snapshot.instance), references: snapshot.textReferences.filter { messages.contains($0.messageID) })
    }

    private func synchronizeTextReads(_ read: AutomaticTextRead?) {
        textReader.update(scope: read?.scope, references: read?.references ?? [])
        guard let read else { return }
        let automatic = read.references.reversed().filter { $0.part != .activity && $0.byteCount <= AgentChatTextReader.maximumRenderedAnswerBytes }
        textReader.startAutomatic(automatic, scope: read.scope) { reference, validate in
            try await endpoint.text(reference, instance: read.scope.instance, validate: validate)
        }
    }

    private func hasCompleteReply(_ state: AgentChatSnapshot) -> Bool {
        !state.textReferences.contains {
            $0.messageID == state.messages.last?.id && ($0.part == .answer || $0.part == .issue)
                && (textReader.value($0) == nil || ($0.part == .answer && $0.byteCount > AgentChatTextReader.maximumRenderedAnswerBytes))
        }
    }

    private func earlierAction(_ state: AgentChatSnapshot) -> (@MainActor @Sendable () async -> Void)? {
        guard let cursor = state.olderPageBeforeID else { return nil }
        return {
            if endingBefore == nil {
                readingRevision = state.historyRevision
            }
            endingBefore = cursor
            refreshRevision += 1
        }
    }

    private func presentedMessages(_ state: AgentChatSnapshot) -> [RichChatMessage] {
        var messages = expandedMessages(state)
        if let outgoing, verified, endingBefore == nil, outgoing.shouldDisplay(in: state) {
            messages.append(outgoing.message)
        }
        return messages
    }

    private func expandedMessages(_ state: AgentChatSnapshot) -> [RichChatMessage] {
        state.messages.map { message in
            let references = state.textReferences.filter { $0.messageID == message.id }
            var actions = message.actions.filter { $0.id != "load-text" }
            if references.contains(where: { textReader.value($0) == nil }) {
                actions.append(.init(id: "load-text", title: "Load Complete Text"))
            }
            @MainActor
            func value(_ part: AgentChatTextPart, _ original: String, activityID: String? = nil) -> String {
                guard let reference = state.textReferences.first(where: { $0.messageID == message.id && $0.part == part && $0.activityID == activityID }) else { return original }
                return textReader.value(reference) ?? original
            }
            return .init(
                id: message.id, text: value(.input, message.text),
                answer: message.answer.map { value(.answer, $0) }, answerSegmentStarts: message.answerSegmentStarts,
                activity: message.activity.enumerated().map { value(.activity, $0.element, activityID: message.activityIDs?[$0.offset]) },
                pending: message.pending, issue: message.issue.map { value(.issue, $0) }, actions: actions,
                activityIDs: message.activityIDs, source: message.source, completionTurn: message.completionTurn, recovery: message.recovery
            )
        }
    }

    private func action(_ id: UUID, _ action: String) {
        guard verified, !working, let state = snapshot, state.messages.contains(where: { $0.id == id }) else { return }
        if action == "stop" {
            if let pending = state.pendingMessage, pending.id == id {
                confirmStopWaiting(pending)
            }
            return
        }
        guard action == "load-text" || action == "copy", let read = automaticTextRead else { return }
        let copyID = action == "copy" ? clipboard.copyRequests.begin() : nil
        synchronizeTextReads(read)
        Task { @MainActor in
            do {
                for reference in read.references where reference.messageID == id && (action != "copy" || reference.part == .answer) {
                    _ = try await textReader.start(reference, scope: read.scope) { reference, validate in
                        try await endpoint.text(reference, instance: read.scope.instance, validate: validate)
                    }.value
                    guard let current = automaticTextRead, current.scope == read.scope, current.references.contains(reference) else { return }
                }
                if let copyID, clipboard.copyRequests.isCurrent(copyID), automaticTextRead?.scope == read.scope, let message = presentedMessages(state).first(where: { $0.id == id }), let answer = message.answer {
                    clipboard.setString(answer)
                }
            } catch {
                // Transfer failures are published by the reader, independently of Agent operation errors.
                return
            }
        }
    }

    private func confirmStopWaiting(_ pending: AgentChatPendingMessage) {
        guard canOperate else { return }
        pendingStop = pending
        confirmsStopWaiting = true
    }

    private func loadArtifact(_ id: UUID, path: String, html: Bool) async throws -> Data {
        await previewRead?.value
        try Task.checkCancellation()
        guard let state = snapshot, state.messages.contains(where: { $0.id == id }), let context = state.fileContext, let fileSource else {
            throw AgentWorkflowError("The original Agent workspace is unavailable.")
        }
        let ext = (path as NSString).pathExtension.lowercased()
        guard html ? (["html", "htm"].contains(ext) || RichChatHTMLResource.supports(path: path)) : (TerminalArtifactPreview.isImage(path: path) || ext == "svg") else {
            throw AgentWorkflowError("This file cannot be loaded inside the conversation.")
        }
        let source = try fileSource(state.instance)
        let data = try await artifactReader.load(path, messageID: id, instance: state.instance, context: context, source: source)
        guard
            let current = snapshot, current.instance.matchesBinding(state.instance), current.fileContext == context,
            current.messages.contains(where: { $0.id == id }) else {
            throw AgentWorkflowError("The original Agent workspace is unavailable.")
        }
        return data
    }
}
