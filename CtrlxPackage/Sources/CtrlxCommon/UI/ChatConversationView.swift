import CtrlxNetworking
import Dependencies
import SwiftUI

private let oversizedReplyIssues: Set = [
    "This reply exceeds the encrypted frame limit. Open the Agent tab to read it.",
    "This reply exceeds the chat preview limit. Open the Agent tab to read its full reply.",
    "This reply exceeds the encrypted preview limit. Open the Agent tab to read its full reply.",
]

private let oversizedFrameInputIssues: Set = [
    "This message exceeds the encrypted frame limit. Open the Agent tab to read it.",
    "This reply exceeds the encrypted frame limit. Open the Agent tab to read it.",
]

/// Shared conversation kernel for Agent Tab Chat and Orbie/Orbiter shells.
@MainActor
public struct ChatConversationView<TopBanner: View, StatusCard: View, EmptyState: View>: View {
    let adapter: ChatSessionAdapter
    let drafts: ChatDrafts
    let stagedAttachmentCache: ChatStagedAttachmentCache
    let externalPagination: Binding<ChatPaginationState>?
    let isVisible: Bool
    let isActive: Bool
    let autoFocus: Bool
    let focusEnabled: Bool
    let onActivate: () -> Void
    let onDismiss: () -> Void
    let originalRequestID: UUID?
    let pendingLatestRequestID: UUID?
    let externalRefreshRevision: Int
    let hasEmptyState: Bool
    let onLatestPageLoaded: ((UUID) -> Void)?
    let onOpenWorkflow: (@MainActor (UUID, UUID) -> Void)?
    let onAttachmentInterrupted: ((String) -> Void)?
    let topBanner: (ChatPageSnapshot?) -> TopBanner
    let statusCard: (ChatPageSnapshot?) -> StatusCard
    let emptyState: (ChatPageSnapshot) -> EmptyState

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openTerminalFileLink) private var openFileLink
    @Environment(\.agentWorkflowNavigation) private var workflowNavigation
    @Environment(\.openWorkflowsWindow) private var openWorkflowsWindow
    @Environment(\.agentModelSwitches) private var modelSwitches
    #if os(macOS)
        @Environment(\.agentManagementMenu) private var managementMenu
    #endif

    @State private var localPagination = ChatPaginationState()
    @State private var snapshot: ChatPageSnapshot?
    @State private var preview: ChatPageSnapshot?
    @State private var previewRead: Task<Void, Never>?
    @State private var pageCursor: UUID?
    @State private var pageSource: OrbieChatHistorySource?
    @State private var pageRequestVersion: UUID?
    @State private var verifiedReadID: String?
    @State private var lastControlsRead: ContinuousClock.Instant?
    @State private var openTrace = AgentChatOpenTrace()
    @State private var controls: ChatPageSnapshot?
    @State private var controlsIssue: String?
    @State private var formContentHeight: CGFloat?
    @State private var loadedTargetKey: String?
    @State private var textReader = AgentChatTextReader()
    @State private var issue: String?
    @State private var attachmentIssue: String?
    @State private var attachmentIssueTargetKey: String?
    @State private var rejectedSend: (instance: AgentWorkflowInstance, text: String)?
    @State private var cancelledSend = false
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
    @State private var pendingStop: PendingStopRequest?
    @State private var imagePaste: AgentChatImagePaste?
    @State private var uploading = false
    @State private var composerFocused = false
    @State private var composerComposing = false
    @State private var navigationTask: Task<Void, Never>?
    @State private var latestRequestID: UUID?
    @State private var handledLatestJumpID: UUID?
    @State private var readingRevision: UUID?
    @State private var requestedLatestID: UUID?
    @State private var scrollStore: ChatScrollStateStore
    @Dependency(ClipboardClient.self) private var clipboard

    public init(
        adapter: ChatSessionAdapter,
        drafts: ChatDrafts,
        stagedAttachmentCache: ChatStagedAttachmentCache = .shared,
        pagination: Binding<ChatPaginationState>? = nil,
        isVisible: Bool = true,
        isActive: Bool = true,
        autoFocus: Bool = false,
        focusEnabled: Bool = true,
        onActivate: @escaping () -> Void = { },
        onDismiss: @escaping () -> Void = { },
        originalRequestID: UUID? = nil,
        pendingLatestRequestID: UUID? = nil,
        refreshRevision: Int = 0,
        hasEmptyState: Bool = false,
        onLatestPageLoaded: ((UUID) -> Void)? = nil,
        onOpenWorkflow: (@MainActor (UUID, UUID) -> Void)? = nil,
        onAttachmentInterrupted: ((String) -> Void)? = nil,
        clipboard: Dependency<ClipboardClient> = Dependency(ClipboardClient.self),
        @ViewBuilder topBanner: @escaping (ChatPageSnapshot?) -> TopBanner = { _ in EmptyView() },
        @ViewBuilder statusCard: @escaping (ChatPageSnapshot?) -> StatusCard = { _ in EmptyView() },
        @ViewBuilder emptyState: @escaping (ChatPageSnapshot) -> EmptyState = { _ in EmptyView() }
    ) {
        self.adapter = adapter
        self.drafts = drafts
        self.stagedAttachmentCache = stagedAttachmentCache
        self.externalPagination = pagination
        self.isVisible = isVisible
        self.isActive = isActive
        self.autoFocus = autoFocus
        self.focusEnabled = focusEnabled
        self.onActivate = onActivate
        self.onDismiss = onDismiss
        self.originalRequestID = originalRequestID
        self.pendingLatestRequestID = pendingLatestRequestID
        self.externalRefreshRevision = refreshRevision
        self.hasEmptyState = hasEmptyState
        self.onLatestPageLoaded = onLatestPageLoaded
        self.onOpenWorkflow = onOpenWorkflow
        self.onAttachmentInterrupted = onAttachmentInterrupted
        self._clipboard = clipboard
        self._scrollStore = State(initialValue: ChatScrollStateStore(preferences: drafts.preferences))
        self.topBanner = topBanner
        self.statusCard = statusCard
        self.emptyState = emptyState
    }

    private var pagination: ChatPaginationState {
        get { externalPagination?.wrappedValue ?? localPagination }
        nonmutating set {
            if let externalPagination {
                externalPagination.wrappedValue = newValue
            } else {
                localPagination = newValue
            }
        }
    }

    private var scope: String {
        if adapter.isRoleSession {
            return snapshot?.conversationID ?? adapter.initialDraftScope
        }
        if let instance = snapshot?.instance {
            return instance.conversationID.isEmpty ? "process:\(instance.processRuntimeID)" : "conversation:\(instance.pluginID):\(instance.conversationID)"
        }
        return adapter.initialDraftScope
    }

    private var draft: OrbieChatDraft {
        drafts.draft(host: adapter.draftScopeHost, conversation: scope)
    }

    private var displayTitle: String {
        snapshot?.title ?? adapter.title
    }

    private struct OutgoingMessage {
        let attempt: OrbieChatSendAttempt
        let text: String
        var accepted = false

        init(_ attempt: OrbieChatSendAttempt, draft: OrbieChatDraft) {
            self.attempt = attempt
            let references = draft.attachments.map { attachment in
                ChatStagedAttachmentParser.attachment(for: attachment.path) != nil ? "<\(attachment.path)>" : "[\(attachment.name)]"
            }.joined(separator: " ")
            self.text = [draft.text, references].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }

        func shouldDisplay(in state: ChatPageSnapshot) -> Bool {
            guard let instance = state.instance else { return false }
            return attempt.creationID == state.creationID
                && attempt.instance.matchesBinding(instance)
                && attempt.instance.workingDirectory == instance.workingDirectory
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

    private var isConnected: Bool {
        adapter.isConnected()
    }

    private var isReady: Bool {
        adapter.isReady()
    }

    private var isSupported: Bool {
        adapter.isSupported()
    }

    private var generation: UUID? {
        adapter.generation()
    }

    private var readID: String {
        "\(adapter.readScopeKey):\(generation?.uuidString ?? ""):\(adapter.targetIdentityKey):\(isVisible):\(isReady):\(isSupported):\(scenePhase)"
    }

    private var verified: Bool {
        verifiedReadID == readID && loadedTargetKey == adapter.targetIdentityKey
    }

    private var interaction: ChatPageSnapshot? {
        if let controls {
            return controls
        }
        return verified ? snapshot : nil
    }

    private var currentPane: PaneState? {
        adapter.paneForInstance(interaction?.instance ?? snapshot?.instance)
    }

    private var pendingQuestionCount: Int {
        interaction?.pendingQuestionCount ?? currentPane?.agentSession?.pendingQuestionIDs?.count ?? 0
    }

    private var isSwitchingModel: Bool {
        modelSwitches?.isSwitching(hostID: adapter.modelSwitchHostID, instance: interaction?.instance ?? snapshot?.instance) == true
    }

    private var canOperate: Bool {
        verified && isReady && isSupported && !working
    }

    private var canCheckReceipt: Bool {
        isReady && isSupported && !working && adapter.isReceiptReady()
    }

    private var canRespond: Bool {
        (controls != nil || verified) && controlsIssue == nil && isReady && isSupported && !working && (!adapter.isRoleSession || adapter.supportsInterrupt())
    }

    private var sendState: ChatPageSnapshot? {
        guard
            canOperate, controlsIssue == nil, let snapshot, let snapInstance = snapshot.instance,
            let state = interaction, let stateInstance = state.instance,
            state.hostID == snapshot.hostID,
            state.creationID == snapshot.creationID,
            stateInstance.matchesBinding(snapInstance),
            stateInstance.workingDirectory == snapInstance.workingDirectory,
            state.workflowID == nil, state.form == nil, pendingQuestionCount == 0,
            state.inputIssue == nil, state.pendingMessage == nil,
            state.orbieSnapshot?.isBusy != true,
            state.orbieSnapshot?.enabled != false,
            state.orbieSnapshot?.hasCreation != false,
            state.orbieSnapshot?.hasUnstartedRequest != true
        else { return nil }
        if stateInstance.readiness == .ready {
            return state
        }
        if stateInstance.readiness == .busy, state.canSendWhileBusy, adapter.supportsFollowUp() {
            if adapter.isRoleSession, state.followUpParentID == nil {
                return nil
            }
            return state
        }
        return nil
    }

    private var currentBotIdentity: AgentChatPendingBotIdentity? {
        guard
            adapter.isRoleSession,
            let state = snapshot,
            let orbie = state.orbieSnapshot,
            orbie.botVersion == 1,
            let revision = orbie.botRevision else { return nil }
        return AgentChatPendingBotIdentity(
            hostID: state.hostID,
            conversationID: state.conversationID,
            botRevision: revision
        )
    }

    private func canPrepareBot(_ state: ChatPageSnapshot?) -> Bool {
        guard
            adapter.isRoleSession, adapter.prepareBot != nil,
            let state, state.instance == nil,
            let orbie = state.orbieSnapshot,
            orbie.botVersion == 1, orbie.botRevision != nil,
            orbie.availability == nil, orbie.isBusy != true,
            orbie.enabled, orbie.hasCreation, !orbie.hasUnstartedRequest,
            state.pendingMessage == nil, state.workflowID == nil,
            state.form == nil, pendingQuestionCount == 0 else { return false }
        return true
    }

    private var canSend: Bool {
        let readyToSend = sendState != nil || (canOperate && controlsIssue == nil && canPrepareBot(snapshot))
        return readyToSend && !isSwitchingModel && !uploading && draft.attempt == nil
            && !draft.messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && draft.messageText.utf8.count <= AgentChatWire.maximumInputBytes
    }

    private func canGoNewer(_ state: ChatPageSnapshot) -> Bool {
        pagination.canGoNewer || (state.newerCursor != nil && pagination.isViewingEarlier)
    }

    private func hasNewerMessages(_ state: ChatPageSnapshot) -> Bool {
        guard let readingRevision else { return false }
        let latest = controls?.historyRevision ?? state.historyRevision
        return latest != nil && latest != readingRevision
    }

    @ViewBuilder
    private func chatWorkflowBanner(state: ChatPageSnapshot, workflowID: UUID) -> some View {
        let paneStatus = adapter.paneForInstance(state.instance)?.workflow
        let matched = paneStatus?.runID == workflowID ? paneStatus : nil
        let attention = matched?.needsAttention == true || matched?.awaitingStepCompletion == true
        let symbol: Symbols = if matched?.awaitingStepCompletion == true {
            .bubbleLeftAndExclamationmarkBubbleRight
        } else if matched?.needsAttention == true {
            .exclamationmarkTriangle
        } else {
            .flowchart
        }
        let summary = matched.map { "\($0.name) · \($0.title) · Round \($0.round)" + ($0.nodeName.map { " · \($0)" } ?? "") }
            ?? "Workflow is using this Agent"
        HStack(spacing: 8) {
            Label(summary, symbol: symbol)
                .font(.caption)
                .foregroundStyle(attention ? Color.orange : .primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            if let onOpenWorkflow {
                Button(attention ? "Review Workflow" : "View Workflow") {
                    onOpenWorkflow(state.hostID, workflowID)
                }
                .font(.caption)
                .accessibilityIdentifier("chat-open-workflow")
            } else if let workflowNavigation, let route = adapter.workflowRoute {
                Button(attention ? "Review Workflow" : "View Workflow") {
                    workflowNavigation.open(.init(hostID: state.hostID, runID: workflowID, eventID: UUID()), route: route)
                    openWorkflowsWindow?()
                }
                .font(.caption)
                .accessibilityIdentifier("chat-open-workflow")
            }
            Button("Terminal", action: adapter.openTerminal)
                .font(.caption)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(attention ? Color.orange.opacity(0.1) : Color.clear)
    }

    public var body: some View {
        VStack(spacing: 0) {
            topBanner(snapshot)
            if let state = snapshot ?? preview {
                if verified, let workflow = state.workflowID {
                    chatWorkflowBanner(state: state, workflowID: workflow)
                }
                paginationBar(state)
                if hasEmptyState, state.messages.isEmpty, outgoing == nil, snapshot != nil {
                    emptyState(state)
                } else {
                    conversation(state)
                        .onAgentReplyRead(
                            instance: state.replyInstance ?? state.instance,
                            pane: adapter.paneForInstance(state.replyInstance ?? state.instance),
                            message: state.messages.last,
                            isLatestPage: verified && isVisible && snapshot != nil && !pagination.isViewingEarlier && pageCursor == nil && (!state.isArchived || state.replyInstance != nil) && !state.historySyncing && (state.historyIssue == nil || (state.source == .saved && (state.replyInstance ?? state.instance) != nil)) && hasCompleteReply(state),
                            isConnected: isReady,
                            perform: adapter.acknowledge
                        )
                }
                if !verified {
                    Text("Refreshing conversation…").font(.caption).foregroundStyle(.secondary).padding(8)
                } else if state.historySyncing {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(pagination.isViewingEarlier ? "Loading earlier messages…" : "Syncing recent messages…")
                        Spacer()
                        Button("Terminal", action: adapter.openTerminal)
                    }.font(.caption).padding(8)
                }
                if let historyIssue = state.historyIssue {
                    Text(historyIssue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).padding(8)
                }
                if let textIssue = textReader.issue {
                    Text("Complete text could not be loaded: " + textIssue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).padding(8)
                }
            } else if let issue {
                if adapter.isRoleSession {
                    Spacer(minLength: 0)
                    Text(issue).font(.caption).foregroundStyle(.red).textSelection(.enabled).padding(16)
                    Spacer(minLength: 0)
                } else {
                    ContentUnavailableView("Chat unavailable", symbol: .textBubbleFill, description: issue)
                }
            } else if !isConnected {
                ContentUnavailableView(
                    "Host Offline",
                    symbol: .wifiSlash,
                    description: "Reconnect to load this conversation. Your draft is kept on this device."
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !isSupported {
                ContentUnavailableView(
                    "Update Required",
                    symbol: .exclamationmarkTriangle,
                    description: adapter.isRoleSession
                        ? "Update the Host Mac to use Orbie on this device."
                        : "Update the Host Mac to use Agent Chat on this device."
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView(adapter.isRoleSession ? "Loading conversation…" : "Reading native conversation…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            statusCard(snapshot)
            formSection
            if let controlsIssue {
                Text(controlsIssue).font(.caption).foregroundStyle(.secondary).padding(8)
            }
            if let issue, snapshot != nil || preview != nil {
                Text(issue).font(.caption).foregroundStyle(.red).textSelection(.enabled).padding(8)
            }
            if let attachmentIssue {
                Text(attachmentIssue)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .padding(8)
                    .accessibilityIdentifier("agent-chat-attachment-issue")
            }
            if !isConnected, snapshot != nil || preview != nil {
                Text("Host offline · Your draft is kept on this device").font(.caption).padding(8)
            }
            composer
                .frame(maxWidth: 880)
                .frame(maxWidth: .infinity)
                .layoutPriority(1)
        }
        .background(.background)
        .task(id: "\(readID):\(refreshRevision):\(externalRefreshRevision):\(pagination.requestVersion)") {
            adapter.onReadScopeChanged()
            guard isVisible, scenePhase == .active, isReady, isSupported else {
                verifiedReadID = nil
                pageRequestVersion = nil
                clearLoadedPagination()
                return
            }
            refreshToken = nil
            let runtime = adapter.processRuntimeID()
            let replaced = runtime != nil && snapshot?.instance != nil && snapshot?.instance?.processRuntimeID != runtime
            if loadedTargetKey != adapter.targetIdentityKey || replaced {
                let discovering = snapshot.map(adapter.canDiscoverReplacement) == true
                if !discovering || replaced {
                    snapshot = nil
                    pageCursor = nil
                    pageSource = nil
                    pageRequestVersion = nil
                    clearLoadedPagination()
                }
                textReader.reset()
                if !adapter.isRoleSession, loadedTargetKey != nil, pagination.isViewingEarlier {
                    pagination.returnToLatest()
                }
                loadedTargetKey = adapter.targetIdentityKey
                issue = nil
                if attachmentIssueTargetKey != adapter.targetIdentityKey {
                    attachmentIssue = nil
                    attachmentIssueTargetKey = nil
                }
                cancelledSend = false
                rejectedSend = nil
                pendingStop = nil
                confirmsStopWaiting = false
            }
            if !verified {
                lastControlsRead = nil
                pageRequestVersion = nil
                clearLoadedPagination()
                preview = snapshot == nil ? adapter.loadCachedPreview(pagination, snapshot) : nil
                openTrace.begin(retained: snapshot?.messages.isEmpty == false, cached: preview != nil)
            }
            while !Task.isCancelled {
                if preview != nil {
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
        .task(id: "receipt:\(adapter.draftScopeHost):\(generation?.uuidString ?? ""):\(scope):\(unconfirmedAttempt?.id.uuidString ?? ""):\(isVisible):\(isReady):\(isSupported):\(adapter.isReceiptReady()):\(scenePhase)") {
            await observeReceipt()
        }
        .task(id: modelReadID) { await refreshModels() }
        .onChange(of: pendingLatestRequestID, initial: true) { _, requestID in
            guard let requestID, requestID != requestedLatestID else { return }
            requestedLatestID = requestID
            if pagination.isViewingEarlier {
                pagination.returnToLatest()
            } else {
                var next = pagination
                next.invalidateRequests()
                pagination = next
            }
        }
        .onChange(of: pagination.latestJumpID, initial: true) { _, _ in
            var next = pagination
            applyImmediateLatestJump(from: &next, state: snapshot ?? preview)
            if next != pagination {
                pagination = next
            }
        }
        .onChange(of: automaticTextRead, initial: true) { _, read in synchronizeTextReads(read) }
        .onChange(of: editorIdentity) { composerComposing = false }
        .onChange(of: isVisible) { _, visible in
            if !visible {
                attachmentIssue = nil
                attachmentIssueTargetKey = nil
            }
        }
        .onChange(of: uploading) { _, active in
            if active {
                attachmentIssue = nil
                attachmentIssueTargetKey = nil
            }
        }
        .onDisappear {
            composerComposing = false
            textReader.reset()
            pageRequestVersion = nil
            clearLoadedPagination()
        }
        .task(id: "\(readID):\(adapter.supportsControlsOnly())") {
            controls = nil
            controlsIssue = nil
            guard isVisible, scenePhase == .active, isReady, isSupported, adapter.supportsControlsOnly() else { return }
            var delay = Duration.milliseconds(200)
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) } catch { return }
                delay = .seconds(1)
                let started = ContinuousClock.now
                if let lastControlsRead, started - lastControlsRead < .milliseconds(900) {
                    continue
                }
                do {
                    let updated = try await adapter.loadSnapshot(pagination, snapshot, snapshot?.hostID, snapshot?.source, true, false)
                    try Task.checkCancellation()
                    if let lastControlsRead, lastControlsRead > started {
                        continue
                    }
                    lastControlsRead = started
                    controls = updated
                    controlsIssue = nil
                    if
                        let latest = updated?.historyRevision, let state = snapshot,
                        state.source == updated?.source,
                        !(state.source == .saved && state.historyRevision == nil),
                        state.historyRevision != latest,
                        let updatedInstance = updated?.instance, let stateInstance = state.instance,
                        updatedInstance.matchesBinding(stateInstance),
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
        #if os(iOS)
        .sheet(isPresented: $showsModels) {
            modelPickerContent
        }
        #endif
        .confirmationDialog("Interrupt the current Agent turn?", isPresented: $confirmsInterrupt) {
            Button("Interrupt", role: .destructive) { mutate(.interrupt) }
        } message: { Text("Your chat draft is kept. The Agent remains in its current terminal session.") }
        .confirmationDialog("Discard the unconfirmed send?", isPresented: $confirmsDiscard) {
            Button("Keep Draft and Discard Retry", role: .destructive) {
                drafts.discardAttempt(host: adapter.draftScopeHost, conversation: scope)
            }
        } message: { Text("The Host may already have received it. Check the conversation before submitting it as a new message.") }
        .confirmationDialog("Stop waiting for this message?", isPresented: $confirmsStopWaiting, presenting: pendingStop) { request in
            Button("Stop Waiting", role: .destructive) { mutate(.stopWaiting(request)) }
        } message: { _ in Text("This only releases the saved wait. It does not interrupt the Agent, undo its work, or resend the message. Your draft is kept.") }
    }

    @ViewBuilder
    private func paginationBar(_ state: ChatPageSnapshot) -> some View {
        #if os(macOS)
            if verified, state.olderCursor != nil || canGoNewer(state) || pagination.isViewingEarlier {
                let pageReady = canPaginate(state)
                HStack(spacing: 12) {
                    if let older = state.olderCursor {
                        Button("Earlier Messages") { goEarlier(older, state: state) }
                            .accessibilityIdentifier(adapter.earlierAccessibilityID)
                            .disabled(!pageReady || working || !isConnected)
                    }
                    if canGoNewer(state) {
                        Button("Newer Messages") { goNewer(state: state) }
                            .accessibilityIdentifier(adapter.newerAccessibilityID)
                            .disabled(!pageReady || working || !isConnected)
                    }
                    Spacer()
                    if pagination.isViewingEarlier {
                        Text(hasNewerMessages(state) ? "New messages available" : "Earlier messages")
                            .foregroundStyle(.secondary)
                        Button("Latest Messages") { goLatest() }
                            .accessibilityIdentifier(adapter.latestAccessibilityID)
                            .disabled(working || !isConnected)
                    }
                }
                .font(.caption).buttonStyle(.borderless)
                .padding(.horizontal, 12).padding(.vertical, 6)
            }
        #else
            if verified, pagination.isViewingEarlier {
                let pageReady = canPaginate(state)
                HStack(spacing: 12) {
                    Text(hasNewerMessages(state) ? "New messages available" : "Earlier messages")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if canGoNewer(state) {
                        Button("Newer") { goNewer(state: state) }
                            .accessibilityIdentifier(adapter.newerAccessibilityID)
                            .disabled(!pageReady || working || !isConnected)
                    }
                    Button("Latest") { goLatest() }
                        .accessibilityIdentifier(adapter.latestAccessibilityID)
                        .disabled(working || !isConnected)
                }
                .font(.caption)
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
        #endif
    }

    @ViewBuilder private var formSection: some View {
        if let form = interaction?.form, case let .permission(request) = form.request, request.requiresNativeApproval == true {
            HStack {
                Text(request.description).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button("Terminal", action: adapter.openTerminal)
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
                        Button("Terminal", action: adapter.openTerminal)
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
                Button("Answer in Terminal", action: adapter.openTerminal)
            }.padding(12).accessibilityIdentifier("agent-chat-native-question")
        }
    }

    private func scrollStorageKey(for state: ChatPageSnapshot, cursor: UUID?) -> String {
        let cursorKey = cursor?.uuidString ?? "latest"
        let identity: String
        if adapter.isRoleSession {
            let creationKey = state.creationID?.uuidString ?? ""
            if state.source == .native, let instance = state.instance {
                let nativeKey = instance.conversationID.isEmpty ? "process:\(instance.processRuntimeID)" : "\(instance.pluginID):\(instance.conversationID)"
                identity = "\(state.conversationID):\(creationKey):\(nativeKey)"
            } else {
                identity = "\(state.conversationID):\(creationKey)"
            }
        } else if let instance = state.instance {
            identity = instance.conversationID.isEmpty ? "process:\(instance.processRuntimeID)" : "\(instance.pluginID):\(instance.conversationID)"
        } else {
            identity = state.conversationID
        }
        return "\(adapter.id):\(adapter.draftAccessibilityID):\(state.source.rawValue):\(identity):\(cursorKey)"
    }

    private func markFollowingLatest(for state: ChatPageSnapshot?) {
        guard let state else { return }
        scrollStore.save(
            .following(conversationID: state.instance?.conversationID, creationID: state.creationID),
            for: scrollStorageKey(for: state, cursor: nil)
        )
    }

    @ViewBuilder
    private func conversation(_ state: ChatPageSnapshot) -> some View {
        let currentScrollKey = scrollStorageKey(for: state, cursor: pageCursor)
        let savedScroll = scrollStore.position(
            for: currentScrollKey,
            conversationID: state.instance?.conversationID,
            creationID: state.creationID
        )
        let previewToken = [
            isConnected ? "1" : "0",
            isReady ? "1" : "0",
            verified ? "1" : "0",
            state.supportsStagedAttachmentPreview ? "1" : "0",
            generation?.uuidString ?? "",
            adapter.targetIdentityKey,
            state.hostID.uuidString,
            state.conversationID,
            state.source.rawValue,
            scope,
        ].joined(separator: "|")
        let content = RichChatConversation(
            messages: presentedMessages(state),
            title: state.title,
            onAction: action,
            onReference: { id, path in
                guard verified, let current = snapshot else { return }
                if let custom = adapter.openFileReference {
                    custom(id, path, current)
                    return
                }
                guard let instance = current.instance else { return }
                openFileLink?(.init(path: path, paneID: instance.paneID, hostID: adapter.remoteHostID(current), prefersPreview: true))
            },
            imageLoader: { id, path in try await loadArtifact(id, path: path, kind: .image) },
            userAttachmentImageLoader: { id, path in try await loadUserAttachmentImage(id, path: path) },
            htmlLoader: { id, path in try await loadArtifact(id, path: path, kind: .html) },
            markdownLoader: { id, path in try await loadArtifact(id, path: path, kind: .markdown) },
            mermaidLoader: { id, path in try await loadArtifact(id, path: path, kind: .mermaid) },
            onRendered: openTrace.didRender,
            onLoadEarlier: earlierAction(state),
            onScrollPositionChanged: { raw in
                let attributed = ChatScrollPosition(
                    follow: raw.follow,
                    anchorMessageID: raw.anchorMessageID,
                    anchorOffsetTop: raw.anchorOffsetTop,
                    scrollY: raw.scrollY,
                    conversationID: state.instance?.conversationID,
                    creationID: state.creationID
                )
                scrollStore.save(attributed, for: currentScrollKey)
            },
            originalRequestID: originalRequestID,
            latestRequestID: latestRequestID,
            scrollKey: currentScrollKey,
            initialScrollPosition: savedScroll,
            defaultFollow: pageCursor == nil,
            pendingStatus: .init(isConnected: isConnected, instance: state.instance),
            plainReplies: true,
            inputPreviewIDs: Set(state.textReferences.filter { $0.part == .input && textReader.value($0) == nil }.map(\.messageID))
                .union(state.messages.filter { $0.issue.map(oversizedFrameInputIssues.contains) == true }.map(\.id)),
            attachmentPreviewToken: previewToken
        )
        #if os(macOS)
            if let managementMenu, let instance = state.instance {
                content.agentContextMenu { managementMenu(adapter.remoteHostID(state), instance.paneID) }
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
                            let previewData: Data? = if
                                ChatStagedAttachmentParser.isImageFilename(attachment.name)
                                || ChatStagedAttachmentParser.isImageFilename(attachment.path) {
                                stagedAttachmentCache.data(for: .init(
                                    hostScope: adapter.draftScopeHost,
                                    conversationScope: scope,
                                    path: attachment.path
                                ))
                            } else {
                                nil
                            }
                            HStack(spacing: 6) {
                                if let previewData {
                                    HStack(spacing: 6) {
                                        ChatDraftAttachmentThumbnail(data: previewData)
                                        Text(attachment.name)
                                            .lineLimit(1)
                                    }
                                    .padding(.leading, 6)
                                    .padding(.vertical, 4)
                                } else {
                                    Label(attachment.name, symbol: .paperclip)
                                        .lineLimit(1)
                                        .padding(.leading, 10)
                                        .padding(.vertical, 6)
                                }
                                Button {
                                    drafts.setAttachments(draft.attachments.filter { $0.id != attachment.id }, host: adapter.draftScopeHost, conversation: scope)
                                } label: {
                                    Symbols.xmark.image
                                    #if os(iOS)
                                        .frame(width: 44, height: 44)
                                    #else
                                        .frame(width: 28, height: 28)
                                    #endif
                                        .contentShape(.rect)
                                }
                                .buttonStyle(.ctrlxPressable)
                                .accessibilityLabel("Remove \(attachment.name)")
                                .disabled(draft.attempt != nil)
                            }
                            .font(.caption)
                            .padding(.trailing, 2)
                            .background(.quaternary, in: .rect(cornerRadius: CtrlxCornerRadius.xs))
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("agent-chat-attachment")
                        }
                    }
                }
                .frame(minHeight: 44).scrollIndicators(.hidden)
            }
            if let attempt = unconfirmedAttempt {
                HStack {
                    Text("Previous send is unconfirmed.").font(.caption)
                    Button("Check") { checkReceipt(attempt) }.disabled(!canCheckReceipt)
                    Button("Discard…") { confirmsDiscard = true }.disabled(working)
                }
            }
            if cancelledSend {
                Text("Stopped waiting; the Agent may still be working. Your draft was kept.")
                    .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("agent-chat-send-cancelled")
            } else if verified, let instance = snapshot?.instance, let rejectedSend, rejectedSend.text == draft.messageText, rejectedSend.instance.matchesBinding(instance) {
                Text("The Agent could not accept this message. Your draft was kept. Check its terminal before trying again.")
                    .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("agent-chat-send-rejected")
            }
            if verified, snapshot?.workflowID == nil, let state = interaction, let reason = state.composerNotice {
                HStack {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("agent-chat-input-notice")
                    Spacer(minLength: 4)
                    if state.inputIssue != nil, state.instance != nil {
                        Button("Terminal", action: adapter.openTerminal)
                    }
                    if let pending = state.pendingMessage {
                        Button("Stop Waiting…") { confirmStopWaiting(pending) }
                            .disabled(!canOperate).accessibilityIdentifier("agent-chat-stop-waiting")
                    }
                }
            }
            AgentChatInputTools(
                text: text,
                title: displayTitle,
                pluginID: adapter.pluginID ?? snapshot?.instance?.pluginID,
                showsCommands: adapter.showsCommands,
                showsNavigation: adapter.showsNavigation,
                instance: snapshot?.instance,
                pendingBot: currentBotIdentity,
                draftID: scope,
                isVisible: isVisible,
                enabled: canOperate && (snapshot?.instance != nil || canPrepareBot(snapshot)) && draft.attempt == nil,
                openTerminal: adapter.openTerminal,
                report: { reportAttachmentIssue($0) },
                onAttachmentInterrupted: onAttachmentInterrupted,
                prepareInstanceForAttachments: canPrepareBot(snapshot) ? adapter.prepareBot.map { prepare in
                    let expectedTargetKey = adapter.targetIdentityKey
                    let expectedScope = scope
                    return { expectedBot in
                        guard
                            isVisible,
                            loadedTargetKey == expectedTargetKey,
                            self.scope == expectedScope,
                            canPrepareBot(snapshot),
                            currentBotIdentity == expectedBot,
                            let current = snapshot else {
                            throw AgentWorkflowError("The Agent conversation changed. Refresh before attaching files.")
                        }
                        refreshToken = nil
                        let ready = try await prepare(current)
                        try Task.checkCancellation()
                        guard
                            isVisible,
                            loadedTargetKey == expectedTargetKey,
                            self.scope == expectedScope,
                            ready.hostID == expectedBot.hostID,
                            ready.conversationID == expectedBot.conversationID,
                            ready.orbieSnapshot?.botRevision == expectedBot.botRevision,
                            let preparedInstance = ready.instance else {
                            throw AgentWorkflowError("The Agent conversation changed. Refresh before attaching files.")
                        }
                        refreshToken = nil
                        try adopt(ready, requestedPagination: pagination)
                        return preparedInstance
                    }
                } : nil,
                stageFiles: adapter.supportsAttachments() ? adapter.stageAttachments.map { stage in
                    let expectedTargetKey = adapter.targetIdentityKey
                    let expectedScope = scope
                    return { files, targetInstance in
                        guard
                            isVisible,
                            loadedTargetKey == expectedTargetKey,
                            self.scope == expectedScope,
                            let currentSnapshot = snapshot,
                            let currentInstance = currentSnapshot.instance,
                            currentInstance.matchesBinding(targetInstance),
                            currentInstance.workingDirectory == targetInstance.workingDirectory else {
                            throw AgentWorkflowError("The Agent conversation changed. Refresh before attaching files.")
                        }
                        let paths = try await stage(files, targetInstance, currentSnapshot.creationID)
                        try Task.checkCancellation()
                        guard
                            isVisible,
                            loadedTargetKey == expectedTargetKey,
                            self.scope == expectedScope,
                            let latestInstance = snapshot?.instance,
                            latestInstance.matchesBinding(targetInstance),
                            latestInstance.workingDirectory == targetInstance.workingDirectory else {
                            throw AgentWorkflowError("The Agent conversation changed. Refresh before attaching files.")
                        }
                        return paths
                    }
                } : nil,
                insertCommand: adapter.showsCommands ? adapter.insertCommand : nil,
                imagePaste: $imagePaste,
                uploading: $uploading,
                receiveAttachments: { captured, attachments in
                    guard
                        isVisible,
                        loadedTargetKey == adapter.targetIdentityKey,
                        captured.matches(snapshot?.instance, draftID: scope, pendingBot: currentBotIdentity) else { return }
                    let saved = drafts.draft(host: adapter.draftScopeHost, conversation: captured.draftID)
                    guard saved.attempt == nil else { return }
                    attachmentIssue = nil
                    attachmentIssueTargetKey = nil
                    drafts.setAttachments(saved.attachments + attachments, host: adapter.draftScopeHost, conversation: captured.draftID)
                },
                cacheStagedImagePreviews: { captured, previews in
                    guard
                        isVisible,
                        loadedTargetKey == adapter.targetIdentityKey,
                        captured.matches(snapshot?.instance, draftID: scope, pendingBot: currentBotIdentity) else { return }
                    for item in previews {
                        stagedAttachmentCache.store(
                            item.data,
                            for: .init(hostScope: adapter.draftScopeHost, conversationScope: captured.draftID, path: item.path)
                        )
                    }
                },
                voiceContextSnapshot: { inputDraft in
                    let verifiedSnapshot = verified ? snapshot : nil
                    let messages = verifiedSnapshot.map { presentedMessages($0) } ?? []
                    return AgentChatVoiceContext.snapshot(
                        title: displayTitle,
                        workingDirectory: verifiedSnapshot?.instance?.workingDirectory,
                        messages: messages,
                        isVerified: verifiedSnapshot != nil,
                        inputDraft: inputDraft
                    )
                },
                isEditing: composerFocused,
                isComposing: composerComposing,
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

    private var editorIdentity: String {
        #if os(macOS)
            adapter.isRoleSession ? adapter.id + ":" + scope : adapter.id
        #else
            adapter.id + ":" + scope
        #endif
    }

    private var composerEditor: some View {
        let currentScope = scope
        let currentEditorIdentity = editorIdentity
        return HStack(alignment: .bottom, spacing: 0) {
            Group {
                #if os(macOS)
                    ChatTextComposer(
                        text: text,
                        autoFocus: autoFocus,
                        focusID: isVisible && isActive && focusEnabled ? adapter.id : nil,
                        undoID: adapter.id + ":" + currentScope,
                        onFocus: focusComposer,
                        onBlur: { composerFocused = false },
                        onCompositionChange: { composing in
                            if editorIdentity == currentEditorIdentity {
                                composerComposing = composing
                            }
                        },
                        send: send,
                        dismiss: onDismiss,
                        accessibilityID: adapter.draftAccessibilityID
                    )
                    .onImagePaste(receive: pasteImages, error: { reportAttachmentIssue($0) })
                    .id(currentEditorIdentity)
                    .overlay(alignment: .topLeading) {
                        if adapter.isRoleSession, draft.text.isEmpty {
                            Text("Message \(displayTitle)…")
                                .foregroundStyle(.tertiary).padding(.top, 4).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                #else
                    AgentWorkflowTextInput(
                        title: "Message \(displayTitle)…",
                        text: text,
                        isEditable: true,
                        receive: pasteImages,
                        pasteError: { reportAttachmentIssue($0) },
                        lines: 1...6,
                        accessibilityID: adapter.draftAccessibilityID,
                        onFocus: focusComposer,
                        onBlur: { composerFocused = false },
                        onCompositionChange: { composing in
                            if editorIdentity == currentEditorIdentity {
                                composerComposing = composing
                            }
                        },
                        isVisible: isVisible,
                        includesImageMarkers: false,
                        verticalInset: 4
                    )
                    .id(currentEditorIdentity)
                #endif
            }
            .padding(.vertical, 9)
            .frame(minHeight: OrbieSendButton.minimumHitSize)
            if
                adapter.supportsInterrupt(),
                interaction?.instance?.readiness == .busy,
                interaction?.workflowID == nil,
                !canSend {
                Button { confirmsInterrupt = true } label: {
                    Symbols.stopFill.image.frame(width: OrbieSendButton.minimumHitSize, height: OrbieSendButton.minimumHitSize).contentShape(Rectangle())
                }
                .buttonStyle(.ctrlxPressable)
                .foregroundStyle(OrbieChatStyle.accent)
                .disabled(!canOperate).accessibilityLabel("Interrupt Agent")
            } else {
                OrbieSendButton(enabled: canSend, compact: true, send: send)
                    .accessibilityIdentifier(adapter.sendAccessibilityID)
            }
        }
        .padding(.leading, 12)
        .background {
            // The border is more compact than the 44-point button hit targets.
            Color.clear
                .orbieComposerSurface(cornerRadius: 16)
                .padding(.vertical, 7)
        }
    }

    private var modelSwitchReadinessAllowed: Bool {
        guard let readiness = snapshot?.instance?.readiness else { return false }
        return readiness == .ready || (readiness == .busy && snapshot?.supportsWorkingModelSwitch == true)
    }

    @ViewBuilder
    private var modelPickerContent: some View {
        if let state = snapshot, let instance = state.instance {
            let hostID = state.hostID
            let creationID = state.creationID
            let switchHostID = adapter.modelSwitchHostID
            let switches = modelSwitches
            let requestModels = adapter.models
            ChatModelPicker(instance: instance, modelSwitchHostID: switchHostID) { request in
                if request.selection != nil, let switches {
                    let target = AgentModelSwitches.Target(hostID: switchHostID, instance: instance)
                    guard switches.begin(target) else {
                        throw AgentWorkflowError("A model change is already in progress for this Agent.")
                    }
                    defer { switches.end(target) }
                    let models = try await requestModels(request, instance, hostID, creationID)
                    if snapshot?.instance?.matchesBinding(instance) == true {
                        modelScope = modelBinding
                        modelSnapshot = models
                    }
                    return models
                }
                let models = try await requestModels(request, instance, hostID, creationID)
                guard snapshot?.instance?.matchesBinding(instance) == true else {
                    throw AgentWorkflowError("The Agent changed. Reopen the model picker.")
                }
                modelScope = modelBinding
                modelSnapshot = models
                return models
            }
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
        .disabled(!canOperate || isSwitchingModel || !adapter.supportsModels() || !modelSwitchReadinessAllowed)
        #if os(macOS)
            .popover(isPresented: $showsModels, arrowEdge: .top) {
                modelPickerContent
                    .frame(width: 360, height: 420)
            }
        #endif
    }

    private var navigationSize: CGFloat {
        #if os(iOS)
            44
        #else
            24
        #endif
    }

    private var refreshButton: some View {
        Button { refreshRevision += 1 } label: {
            ZStack {
                if working {
                    ProgressView().controlSize(.small)
                } else {
                    Symbols.arrowClockwise.image
                }
            }.frame(width: navigationSize, height: 44)
        }
        .buttonStyle(.ctrlxPressable)
        .disabled(!isConnected || working)
        .accessibilityIdentifier("agent-chat-refresh")
        .accessibilityLabel(working ? "Agent operation in progress" : "Refresh chat")
    }

    private var navigationTools: some View {
        HStack(spacing: 0) {
            navigationButton(.down, symbol: .arrowDown, label: "Send Down Arrow", id: "agent-chat-down")
            navigationButton(.up, symbol: .arrowUp, label: "Send Up Arrow", id: "agent-chat-up")
        }
    }

    private var navigationState: ChatPageSnapshot? {
        guard
            canOperate, controlsIssue == nil, adapter.sendNavigation != nil,
            let state = interaction, let snapshot,
            let stateInstance = state.instance, let snapInstance = snapshot.instance,
            stateInstance.matchesBinding(snapInstance), stateInstance.workingDirectory == snapInstance.workingDirectory,
            state.workflowID == nil, state.canNavigate, state.navigationSelection != nil else { return nil }
        return state
    }

    private func navigationButton(_ key: TmuxKey, symbol: Symbols, label: String, id: String) -> some View {
        Button {
            guard let state = navigationState, let sendNavigation = adapter.sendNavigation else { return }
            let receivedAt = ContinuousClock.now
            let previous = navigationTask
            navigationTask = Task {
                await previous?.value
                do {
                    try await sendNavigation(key, state, receivedAt)
                } catch {
                    issue = error.localizedDescription
                }
            }
        } label: {
            symbol.image.frame(width: navigationSize, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.ctrlxPressable)
        .disabled(navigationState == nil)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    private func reportAttachmentIssue(_ message: String) {
        attachmentIssue = message
        attachmentIssueTargetKey = adapter.targetIdentityKey
    }

    private func pasteImages(_ sources: [AgentWorkflowImageSource]) {
        guard isVisible, canOperate, adapter.supportsAttachments(), adapter.stageAttachments != nil, draft.attempt == nil else {
            reportAttachmentIssue("Wait for the current Agent chat to be ready before pasting images.")
            return
        }
        if let instance = snapshot?.instance {
            imagePaste = .init(scope: .init(instance: instance, draftID: scope), sources: sources)
        } else if canPrepareBot(snapshot), let pendingBot = currentBotIdentity, adapter.prepareBot != nil {
            imagePaste = .init(scope: .init(pendingBot: pendingBot, draftID: scope), sources: sources)
        } else {
            reportAttachmentIssue("Wait for the current Agent chat to be ready before pasting images.")
        }
    }

    private var modelTitle: String {
        guard let binding = modelBinding, modelScope == binding, let selection = modelSnapshot?.selection else { return "Model & Effort" }
        let name = modelSnapshot?.models.first { $0.id == selection.model }?.name ?? selection.model
        return [name, selection.effort?.capitalized].compactMap { $0 }.joined(separator: " · ")
    }

    private var text: Binding<String> {
        let host = adapter.draftScopeHost, conversation = scope
        // Native IME callbacks can outlive the editor's displayed conversation.
        return .init(
            get: { drafts.draft(host: host, conversation: conversation).text },
            set: {
                cancelledSend = false
                drafts.setText($0, host: host, conversation: conversation)
            }
        )
    }

    private var modelBinding: String? {
        guard verified, let state = snapshot, let instance = state.instance else { return nil }
        return "\(adapter.id):\(state.hostID):\(instance.pluginID):\(instance.processRuntimeID):\(instance.conversationID):\(instance.workingDirectory)"
    }

    private var modelReadID: String? {
        guard isVisible, scenePhase == .active, isReady, isSupported, adapter.supportsModels(), !working, !showsModels, let modelBinding else { return nil }
        return "\(modelBinding):\(generation?.uuidString ?? ""):\(refreshRevision)"
    }

    private func refreshModels() async {
        guard !Task.isCancelled, let id = modelReadID, let binding = modelBinding, let state = snapshot, let instance = state.instance else { return }
        if modelScope != binding {
            modelSnapshot = nil
            modelScope = binding
        }
        while !Task.isCancelled {
            do {
                let models = try await adapter.models(
                    .init(workspacePane: instance.workspacePane, refresh: false),
                    instance,
                    state.hostID,
                    state.creationID
                )
                try Task.checkCancellation()
                guard modelReadID == id, snapshot?.instance?.matchesBinding(instance) == true else { return }
                modelSnapshot = models
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, modelReadID == id else { return }
                modelSnapshot = nil
            }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    private func refresh() async {
        guard !working, !uploading, refreshToken == nil else { return }
        let token = UUID()
        refreshToken = token
        defer {
            if refreshToken == token {
                refreshToken = nil
            }
        }
        let targetKey = adapter.targetIdentityKey
        let readingID = readID
        let requestedPagination = pagination
        do {
            let started = ContinuousClock.now
            let base: ChatPageSnapshot? = (pageCursor == requestedPagination.cursor && (requestedPagination.source == nil || pageSource == requestedPagination.source)) ? (snapshot ?? preview) : nil
            guard let state = try await adapter.loadSnapshot(requestedPagination, base, snapshot?.hostID, snapshot?.source, false, openTrace.needsMeasurement) else { return }
            try Task.checkCancellation()
            guard refreshToken == token, readID == readingID, pagination.isCurrent(requestedPagination), targetKey == loadedTargetKey else { return }
            openTrace.received(state.openTiming, since: started, remote: generation != nil, hasMessages: !state.messages.isEmpty)
            let preservesControls = adapter.isRoleSession
                && state.source == .saved
                && state.agentSnapshot == nil
                && state.orbieSnapshot?.chat == nil
                && controls.flatMap { current in
                    guard
                        current.source == .saved,
                        current.hostID == state.hostID,
                        current.creationID == state.creationID,
                        let currentInstance = current.instance,
                        let nextInstance = state.instance else { return false }
                    return nextInstance.matchesBinding(currentInstance) && nextInstance.workingDirectory == currentInstance.workingDirectory
                } == true
            if !preservesControls, lastControlsRead.map({ $0 <= started }) ?? true {
                lastControlsRead = started
                controls = nil
                controlsIssue = nil
            }
            try adopt(state, requestedPagination: requestedPagination)
            verifiedReadID = readingID
            issue = nil
            if requestedPagination.cursor == nil, state.orbieSnapshot?.isBusy != true, let pending = pendingLatestRequestID, pending == requestedLatestID {
                onLatestPageLoaded?(pending)
                markFollowingLatest(for: state)
                latestRequestID = pending
            }
        } catch is CancellationError { return }
        catch {
            if !Task.isCancelled, refreshToken == token, loadedTargetKey == targetKey, pagination.isCurrent(requestedPagination) {
                preview = nil
                issue = error.localizedDescription
            }
        }
    }

    private func observeReceipt() async {
        guard isVisible, scenePhase == .active, isReady, isSupported, adapter.isReceiptReady(), let attempt = unconfirmedAttempt else { return }
        let conversation = scope
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(2))
                guard scope == conversation, draft.attempt?.id == attempt.id else { return }
                let receipt = try await adapter.receipt(attempt)
                try Task.checkCancellation()
                guard scope == conversation, draft.attempt?.id == attempt.id else { return }
                acknowledge(receipt, conversation: conversation)
                if receipt.acceptedMessageID == attempt.id {
                    return
                }
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, !working else { continue }
                issue = error.localizedDescription
            }
        }
    }

    private func adopt(_ incoming: ChatPageSnapshot, requestedPagination: ChatPaginationState) throws {
        var state = incoming
        if
            let previous = snapshot ?? preview,
            previous.source == state.source,
            pageCursor == requestedPagination.cursor || (state.messages.isEmpty && state.historySyncing),
            var currentAgent = state.agentSnapshot,
            let previousAgent = previous.agentSnapshot {
            currentAgent.preserveHistoryIfNeeded(from: previousAgent)
            state.messages = currentAgent.messages
            state.textReferences = currentAgent.textReferences
            state.olderCursor = currentAgent.olderPageBeforeID
            state.historySyncing = currentAgent.historySyncing == true
            state.historyGeneration = currentAgent.historyGeneration
            state.historyPageID = currentAgent.historyPageID
            state.agentSnapshot = currentAgent
        }
        if adapter.isRoleSession {
            if let orbie = state.orbieSnapshot {
                let canonical = try drafts.synchronize(host: adapter.draftScopeHost, snapshot: orbie, requested: state.requestedConversationID)
                if canonical != adapter.initialDraftScope {
                    stagedAttachmentCache.migrate(hostScope: adapter.draftScopeHost, from: adapter.initialDraftScope, to: canonical)
                    adapter.onConversationRedirect?(canonical)
                }
            }
            if let initial = state.initialDraft, let creationID = state.creationID {
                drafts.applyInitialDraftIfNeeded(initial, creationID: creationID, host: adapter.draftScopeHost, conversation: state.conversationID)
            }
        } else if let instance = state.instance {
            if let previous = snapshot?.instance, previous.conversationID.isEmpty, previous.matchesProcess(instance), !instance.conversationID.isEmpty {
                let destination = "conversation:\(instance.pluginID):\(instance.conversationID)"
                try drafts.migrate(host: adapter.draftScopeHost, from: scope, to: destination)
                stagedAttachmentCache.migrate(hostScope: adapter.draftScopeHost, from: scope, to: destination)
            } else if snapshot == nil {
                let destination = instance.conversationID.isEmpty ? "process:\(instance.processRuntimeID)" : "conversation:\(instance.pluginID):\(instance.conversationID)"
                try drafts.migrate(host: adapter.draftScopeHost, from: scope, to: destination)
                stagedAttachmentCache.migrate(hostScope: adapter.draftScopeHost, from: scope, to: destination)
            }
        }
        let downgradedToV1 = adapter.isRoleSession
            && state.isLegacyV1
            && (requestedPagination.source == .native || snapshot?.source == .native || pagination.source == .native)
        let fellBackToSaved = adapter.isRoleSession
            && !state.isLegacyV1
            && state.source == .saved
            && requestedPagination.source != .saved
            && (requestedPagination.source == .native || snapshot?.source == .native)
        var nextPagination = pagination
        var effectivePagination = requestedPagination
        if downgradedToV1 || fellBackToSaved {
            nextPagination.resetSourceAndPagination()
            effectivePagination = nextPagination
        }
        adapter.saveCachedPreview(state, effectivePagination)
        if
            let outgoing, outgoing.accepted,
            !outgoing.shouldDisplay(in: state) || !state.historySyncing || outgoing.attempt.instance.readiness == .busy || outgoing.attempt.followUpParentID != nil {
            self.outgoing = nil
        }
        if !effectivePagination.isViewingEarlier {
            readingRevision = nil
        }
        pageCursor = effectivePagination.cursor
        pageSource = state.source
        pageRequestVersion = effectivePagination.requestVersion
        nextPagination.markLoaded(requestVersion: effectivePagination.requestVersion, source: state.source, conversationID: state.conversationID)
        var consumedJumpID: UUID?
        if effectivePagination.cursor == nil, let jumpID = requestedPagination.latestJumpID {
            nextPagination.clearLatestJump(jumpID)
            if jumpID != handledLatestJumpID {
                consumedJumpID = jumpID
            }
        }
        if nextPagination != pagination {
            pagination = nextPagination
        }
        preview = nil
        snapshot = state
        if let jumpID = consumedJumpID {
            handledLatestJumpID = jumpID
            markFollowingLatest(for: state)
            latestRequestID = jumpID
        }
        adapter.onSnapshotAdopted?(state)
    }

    private func send() {
        guard canSend, !isSwitchingModel else { return }
        attachmentIssue = nil
        attachmentIssueTargetKey = nil
        if let state = sendState, let instance = state.instance {
            submitReady(state: state, instance: instance)
            return
        }
        guard canPrepareBot(snapshot), let current = snapshot, let prepare = adapter.prepareBot else { return }
        let initialDraft = draft
        let targetKey = adapter.targetIdentityKey
        let conversation = scope
        let host = adapter.draftScopeHost
        working = true
        refreshToken = nil
        Task { @MainActor in
            do {
                let ready = try await prepare(current)
                guard
                    loadedTargetKey == targetKey, scope == conversation,
                    drafts.draft(host: host, conversation: conversation) == initialDraft,
                    let instance = ready.instance else {
                    working = false
                    return
                }
                try adopt(ready, requestedPagination: pagination)
                submitReady(state: ready, instance: instance)
            } catch {
                working = false
                if loadedTargetKey == targetKey {
                    issue = error.localizedDescription
                }
            }
        }
    }

    private func submitReady(state: ChatPageSnapshot, instance: AgentWorkflowInstance) {
        let followUpParentID: UUID? = instance.readiness == .busy ? state.followUpParentID : nil
        if adapter.isRoleSession, instance.readiness == .busy, followUpParentID == nil {
            working = false
            return
        }
        do {
            let input = draft
            let attempt = try drafts.beginSend(
                host: adapter.draftScopeHost,
                conversation: scope,
                hostID: state.hostID,
                instance: instance,
                creationID: state.creationID,
                botRevision: state.orbieSnapshot?.botRevision,
                fixedID: state.fixedInitialMessageID,
                followUpParentID: followUpParentID,
                clearComposer: true
            )
            rejectedSend = nil
            cancelledSend = false
            outgoing = OutgoingMessage(attempt, draft: input)
            refreshToken = nil
            var next = pagination
            next.returnToLatest(scrollToBottom: true)
            readingRevision = nil
            applyImmediateLatestJump(from: &next, state: snapshot ?? state)
            pagination = next
            submit(attempt)
        } catch {
            working = false
            issue = error.localizedDescription
        }
    }

    private func submit(_ attempt: OrbieChatSendAttempt) {
        let host = adapter.draftScopeHost
        let conversation = scope
        let targetKey = adapter.targetIdentityKey
        let sendAction = adapter.send
        working = true
        Task { @MainActor in
            defer {
                if outgoing?.attempt.id == attempt.id, outgoing?.accepted == false {
                    outgoing = nil
                    drafts.restoreUnconfirmedInput(attempt.id, host: host, conversation: conversation)
                }
                working = false
            }
            do {
                let response = try await sendAction(attempt)
                if response.acceptedMessageID == attempt.id {
                    let failed = response.acceptedMessageFailed || response.acceptedMessageStatus == .failed || response.acceptedMessageStatus == .cancelled
                    acknowledge(response, conversation: conversation)
                    if outgoing?.attempt.id == attempt.id {
                        outgoing?.accepted = !failed
                    }
                }
                guard loadedTargetKey == targetKey else { return }
                if loadedTargetKey == adapter.targetIdentityKey, let state = response.snapshot {
                    try adopt(state, requestedPagination: pagination)
                } else {
                    refreshRevision += 1
                }
                issue = nil
            } catch {
                if loadedTargetKey == targetKey {
                    issue = error.localizedDescription
                }
            }
        }
    }

    private func acknowledge(_ response: ChatMutationReceipt, conversation: String) {
        guard let id = response.acceptedMessageID else { return }
        let failed = response.acceptedMessageFailed || response.acceptedMessageStatus == .failed || response.acceptedMessageStatus == .cancelled
        guard let attempt = drafts.draft(host: adapter.draftScopeHost, conversation: conversation).attempt, attempt.id == id else { return }
        drafts.acknowledge(id, failed: failed, host: adapter.draftScopeHost, conversation: conversation)
        if failed, conversation == scope {
            if response.acceptedMessageStatus == .cancelled {
                cancelledSend = true
                rejectedSend = nil
            } else {
                cancelledSend = false
                rejectedSend = (attempt.instance, draft.messageText)
            }
        }
    }

    private func checkReceipt(_ attempt: OrbieChatSendAttempt) {
        let conversation = scope
        let targetKey = adapter.targetIdentityKey
        let receiptAction = adapter.receipt
        working = true
        Task { @MainActor in
            defer { working = false }
            do {
                let response = try await receiptAction(attempt)
                acknowledge(response, conversation: conversation)
                guard loadedTargetKey == targetKey else { return }
                issue = response.acceptedMessageID == nil ? "No saved receipt yet. Check the terminal before sending again." : nil
            } catch {
                if loadedTargetKey == targetKey {
                    issue = error.localizedDescription
                }
            }
        }
    }

    private struct PendingStopRequest {
        let pending: AgentChatPendingMessage
        let snapshot: ChatPageSnapshot
        let targetKey: String
        let generation: UUID?
    }

    private enum MutationKind {
        case stopWaiting(PendingStopRequest)
        case respond(requestID: String, response: AgentResponse)
        case interrupt
    }

    private func mutate(_ operation: MutationKind, instance: AgentWorkflowInstance? = nil) {
        let allowed = if case .respond = operation {
            canRespond
        } else {
            canOperate
        }
        if case let .stopWaiting(request) = operation {
            pendingStop = nil
            guard request.targetKey == adapter.targetIdentityKey, request.generation == generation else { return }
        }
        guard allowed, let currentSnapshot = snapshot ?? interaction else { return }
        let targetKey = adapter.targetIdentityKey
        let conversation = scope
        let host = adapter.draftScopeHost
        working = true
        Task { @MainActor in
            defer { working = false }
            do {
                let response: ChatMutationReceipt
                switch operation {
                case let .stopWaiting(request):
                    let pending = request.pending
                    response = try await adapter.stopWaiting(pending, request.snapshot)
                    if response.acceptedMessageID == pending.id {
                        var scopes = Set([conversation])
                        if !adapter.isRoleSession {
                            let original = pending.instance
                            scopes.insert("process:\(original.processRuntimeID)")
                            scopes.insert("conversation:\(original.pluginID):\(original.conversationID)")
                        }
                        for scopeID in scopes {
                            drafts.acknowledge(pending.id, failed: true, host: host, conversation: scopeID)
                        }
                        if response.acceptedMessageStatus == .cancelled {
                            cancelledSend = true
                        }
                    }
                case let .respond(requestID, value):
                    let respondSnapshot = interaction ?? currentSnapshot
                    guard let live = instance ?? respondSnapshot.instance else { return }
                    response = try await adapter.respond(requestID, value, live, respondSnapshot.hostID, respondSnapshot.creationID)
                case .interrupt:
                    guard let live = instance ?? currentSnapshot.instance else { return }
                    response = try await adapter.interrupt(live, currentSnapshot.hostID, currentSnapshot.creationID)
                }
                guard loadedTargetKey == targetKey else { return }
                if loadedTargetKey == adapter.targetIdentityKey, let state = response.snapshot {
                    if case .respond = operation {
                        lastControlsRead = .now
                        controls = state
                    } else {
                        try adopt(state, requestedPagination: pagination)
                    }
                } else {
                    refreshRevision += 1
                }
                issue = nil
            } catch {
                if loadedTargetKey == targetKey {
                    issue = error.localizedDescription
                }
            }
        }
    }

    private struct AutomaticTextRead: Equatable {
        let scope: AgentChatTextReader.Scope
        let references: [AgentChatTextReference]
    }

    private var textBindingKey: String? {
        guard let snapshot else { return nil }
        if let instance = snapshot.instance, snapshot.source == .native {
            return AgentChatTextReader.Scope(viewID: "", instance: instance).bindingKey
        }
        return "role:\(snapshot.hostID.uuidString):\(snapshot.conversationID):\(snapshot.creationID?.uuidString ?? ""):\(snapshot.source.rawValue):\(pageCursor?.uuidString ?? "latest")"
    }

    private var automaticTextRead: AutomaticTextRead? {
        guard verified, isVisible, scenePhase == .active, isReady, adapter.supportsTextLoading(), let snapshot else { return nil }
        let messages = Set(snapshot.messages.map(\.id))
        let readerScope: AgentChatTextReader.Scope = if let instance = snapshot.instance, snapshot.source == .native {
            .init(viewID: readID, instance: instance)
        } else {
            .init(
                viewID: readID,
                bindingKey: "role:\(snapshot.hostID.uuidString):\(snapshot.conversationID):\(snapshot.creationID?.uuidString ?? ""):\(snapshot.source.rawValue):\(pageCursor?.uuidString ?? "latest")",
                instance: snapshot.instance
            )
        }
        return .init(scope: readerScope, references: snapshot.textReferences.filter { messages.contains($0.messageID) })
    }

    private func synchronizeTextReads(_ read: AutomaticTextRead?) {
        textReader.update(scope: read?.scope, references: read?.references ?? [], bindingKey: textBindingKey)
        guard let read, let state = snapshot else { return }
        let automatic = read.references.reversed().filter { $0.part != .activity && $0.byteCount <= AgentChatTextReader.maximumRenderedAnswerBytes }
        textReader.startAutomatic(automatic, scope: read.scope) { reference, validate in
            try await adapter.loadText(reference, state, validate)
        }
    }

    private func hasCompleteReply(_ state: ChatPageSnapshot) -> Bool {
        if let lastIssue = state.messages.last?.issue, oversizedReplyIssues.contains(lastIssue), state.messages.last?.answer == nil {
            return false
        }
        return !state.textReferences.contains {
            $0.messageID == state.messages.last?.id && ($0.part == .answer || $0.part == .issue)
                && (textReader.value($0) == nil || ($0.part == .answer && $0.byteCount > AgentChatTextReader.maximumRenderedAnswerBytes))
        }
    }

    private func clearLoadedPagination() {
        guard pagination.loadedRequestVersion != nil || pagination.loadedSource != nil || pagination.loadedConversationID != nil else { return }
        var next = pagination
        next.clearLoaded()
        pagination = next
    }

    private func canPaginate(_ state: ChatPageSnapshot) -> Bool {
        verified && pagination.canPaginate(
            snapshotSource: state.source,
            conversationID: state.conversationID,
            loadedVersion: pageRequestVersion,
            loadedSource: pageSource,
            loadedConversationID: snapshot?.conversationID
        )
    }

    private func applyImmediateLatestJump(from next: inout ChatPaginationState, state: ChatPageSnapshot?) {
        guard pageCursor == nil, let jumpID = next.latestJumpID, jumpID != handledLatestJumpID, let state else { return }
        handledLatestJumpID = jumpID
        next.clearLatestJump(jumpID)
        readingRevision = nil
        markFollowingLatest(for: state)
        latestRequestID = jumpID
    }

    private func goEarlier(_ cursor: UUID, state: ChatPageSnapshot) {
        guard canPaginate(state) else { return }
        if !pagination.isViewingEarlier {
            readingRevision = state.historyRevision
        }
        var next = pagination
        next.loadEarlier(cursor: cursor)
        pagination = next
    }

    private func goNewer(state: ChatPageSnapshot) {
        guard canPaginate(state) else { return }
        var next = pagination
        guard next.loadNewer(savedNewerCursor: state.newerCursor, isLegacyV1: state.isLegacyV1, scrollToBottomOnLatest: true) else { return }
        if !next.isViewingEarlier {
            readingRevision = nil
            applyImmediateLatestJump(from: &next, state: state)
        }
        pagination = next
    }

    private func goLatest() {
        var next = pagination
        next.returnToLatest(scrollToBottom: true)
        readingRevision = nil
        applyImmediateLatestJump(from: &next, state: snapshot ?? preview)
        pagination = next
    }

    private func earlierAction(_ state: ChatPageSnapshot) -> (@MainActor @Sendable () async -> Void)? {
        guard canPaginate(state), let cursor = state.olderCursor else { return nil }
        return {
            goEarlier(cursor, state: state)
        }
    }

    private func presentedMessages(_ state: ChatPageSnapshot) -> [RichChatMessage] {
        var messages = expandedMessages(state)
        if let outgoing, verified, !pagination.isViewingEarlier, outgoing.shouldDisplay(in: state) {
            messages.append(outgoing.message)
        }
        return messages
    }

    private func expandedMessages(_ state: ChatPageSnapshot) -> [RichChatMessage] {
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
                id: message.id,
                text: value(.input, message.text),
                answer: message.answer.map { value(.answer, $0) },
                answerSegmentStarts: message.answerSegmentStarts,
                activity: message.activity.enumerated().map { value(.activity, $0.element, activityID: message.activityIDs?[$0.offset]) },
                pending: message.pending,
                issue: message.issue.map { value(.issue, $0) },
                actions: actions,
                activityIDs: message.activityIDs,
                source: message.source,
                completionTurn: message.completionTurn,
                recovery: message.recovery,
                delegationReports: message.delegationReports
            )
        }
    }

    private func action(_ id: UUID, _ action: String) {
        guard verified, !working, let state = snapshot, state.messages.contains(where: { $0.id == id }) else { return }
        if action == "stop" {
            if let target = state.stopWaitingTarget(for: id, isRoleSession: adapter.isRoleSession) {
                confirmStopWaiting(target)
            }
            return
        }
        if action == "copy" || action == "load-text" {
            let copyID = action == "copy" ? clipboard.copyRequests.begin() : nil
            guard let read = automaticTextRead, read.references.contains(where: { $0.messageID == id && (action != "copy" || $0.part == .answer) }) else {
                if let copyID, clipboard.copyRequests.isCurrent(copyID), let message = presentedMessages(state).first(where: { $0.id == id }), let answer = message.answer {
                    clipboard.setString(answer)
                }
                return
            }
            synchronizeTextReads(read)
            Task { @MainActor in
                do {
                    for reference in read.references where reference.messageID == id && (action != "copy" || reference.part == .answer) {
                        _ = try await textReader.start(reference, scope: read.scope) { reference, validate in
                            try await adapter.loadText(reference, state, validate)
                        }.value
                        guard let current = automaticTextRead, current.scope == read.scope, current.references.contains(reference) else { return }
                    }
                    if let copyID, clipboard.copyRequests.isCurrent(copyID), automaticTextRead?.scope == read.scope, let message = presentedMessages(state).first(where: { $0.id == id }), let answer = message.answer {
                        clipboard.setString(answer)
                    }
                } catch {
                    return
                }
            }
            return
        }
        adapter.onCustomAction?(id, action, state)
    }

    private func confirmStopWaiting(_ pending: AgentChatPendingMessage) {
        guard canOperate, let currentSnapshot = interaction?.pendingMessage?.id == pending.id ? (interaction ?? snapshot) : (snapshot ?? interaction) else { return }
        pendingStop = PendingStopRequest(pending: pending, snapshot: currentSnapshot, targetKey: adapter.targetIdentityKey, generation: generation)
        confirmsStopWaiting = true
    }

    private func loadArtifact(_ id: UUID, path: String, kind: ChatArtifactKind) async throws -> Data {
        await previewRead?.value
        try Task.checkCancellation()
        guard verified, let state = snapshot, state.messages.contains(where: { $0.id == id }) else {
            throw AgentWorkflowError("The original Agent workspace is unavailable.")
        }
        guard AgentChatArtifactReader.isSupported(path: path, kind: kind) else {
            throw AgentWorkflowError("This file cannot be loaded inside the conversation.")
        }
        let expectedGeneration = generation
        let expectedTarget = adapter.targetIdentityKey
        let data = try await adapter.loadArtifact(id, path, kind, state)
        guard
            let current = snapshot,
            adapter.targetIdentityKey == expectedTarget,
            generation == expectedGeneration,
            isConnected,
            current.hostID == state.hostID,
            current.conversationID == state.conversationID,
            current.creationID == state.creationID,
            current.source == state.source,
            current.messages.contains(where: { $0.id == id }) else {
            throw AgentWorkflowError("The original Agent workspace is unavailable.")
        }
        if !adapter.isRoleSession || state.instance != nil || current.instance != nil {
            guard
                let oldInstance = state.instance, let newInstance = current.instance,
                newInstance.matchesBinding(oldInstance),
                newInstance.workingDirectory == oldInstance.workingDirectory,
                adapter.isRoleSession || current.fileContext == state.fileContext else {
                throw AgentWorkflowError("The original Agent workspace is unavailable.")
            }
        }
        return data
    }

    private func loadUserAttachmentImage(_ id: UUID, path: String) async throws -> Data? {
        let currentScope = scope
        let cacheKey = ChatStagedAttachmentCache.Key(
            hostScope: adapter.draftScopeHost,
            conversationScope: currentScope,
            path: path
        )
        // Prefer session-scoped local memory cache even offline, on older Hosts, or while sending.
        if let cached = stagedAttachmentCache.data(for: cacheKey) {
            return cached
        }
        await previewRead?.value
        try Task.checkCancellation()
        guard
            let state = snapshot,
            state.messages.contains(where: { $0.id == id }),
            isConnected,
            isReady,
            isSupported,
            verified,
            state.supportsStagedAttachmentPreview,
            let loader = adapter.loadStagedAttachment else {
            return nil
        }
        guard
            let parts = ChatStagedAttachmentParser.components(for: path),
            ChatStagedAttachmentParser.isImageFilename(parts.filename) else {
            return nil
        }
        let expectedGeneration = generation
        let expectedTarget = adapter.targetIdentityKey
        let expectedReadID = readID
        let expectedScope = currentScope
        let isStillValid: @MainActor () -> Bool = {
            guard
                let current = snapshot,
                loadedTargetKey == expectedTarget,
                verifiedReadID == expectedReadID,
                generation == expectedGeneration,
                scope == expectedScope,
                isConnected,
                isReady,
                isSupported,
                verified,
                current.supportsStagedAttachmentPreview,
                current.hostID == state.hostID,
                current.conversationID == state.conversationID,
                current.creationID == state.creationID,
                current.source == state.source,
                current.messages.contains(where: { $0.id == id }) else {
                return false
            }
            if let oldInstance = state.instance {
                guard
                    let newInstance = current.instance,
                    newInstance.matchesBinding(oldInstance),
                    newInstance.workingDirectory == oldInstance.workingDirectory else {
                    return false
                }
            } else if current.instance != nil, !adapter.isRoleSession {
                return false
            }
            return true
        }
        let data = try await stagedAttachmentCache.load(for: cacheKey, shouldStore: isStillValid) {
            try await loader(id, path, state)
        }
        try Task.checkCancellation()
        guard isStillValid() else {
            return nil
        }
        return data
    }
}

private struct ChatDraftAttachmentThumbnail: View {
    let data: Data

    var body: some View {
        Group {
            #if os(macOS)
                if let image = NSImage(data: data) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Symbols.photo.image
                        .foregroundStyle(.secondary)
                }
            #else
                if let image = UIImage(data: data) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Symbols.photo.image
                        .foregroundStyle(.secondary)
                }
            #endif
        }
        .frame(width: 28, height: 28)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Image preview")
        .accessibilityIdentifier("agent-chat-attachment-thumbnail")
    }
}
