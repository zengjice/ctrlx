import CtrlxNetworking
import Dependencies
import SwiftUI

/// Shared shell for all four Orbie/Orbiter conversation entry points.
@MainActor
public struct OrbieChatShell<StatusCard: View, EmptyState: View>: View {
    let endpoint: OrbieChatEndpoint
    let conversationID: String
    let expectedHostID: UUID?
    let expectedCreationID: UUID?
    let expectedInstance: AgentWorkflowInstance?
    let title: String
    let drafts: ChatDrafts
    let modelSwitchHostID: String?
    let externalPagination: Binding<ChatPaginationState>?
    let isVisible: Bool
    let isActive: Bool
    let autoFocus: Bool
    let focusEnabled: Bool
    let draftAccessibilityID: String
    let sendAccessibilityID: String
    let originalRequestID: UUID?
    let pendingLatestRequestID: UUID?
    let refreshRevision: Int
    let hasEmptyState: Bool
    let paneForInstance: @MainActor (AgentWorkflowInstance?) -> PaneState?
    let acknowledge: @MainActor (MarkHandled) -> Void
    let openTerminal: @MainActor () -> Void
    let openFileReference: (@MainActor (UUID, String, OrbieChatSnapshot, OrbieChatNegotiation) -> Void)?
    let loadArtifact: @MainActor (UUID, String, ChatArtifactKind, OrbieChatSnapshot, OrbieChatNegotiation, AgentChatArtifactReader) async throws -> Data
    let onSnapshot: (@MainActor (OrbieChatSnapshot) -> Void)?
    let onConversationRedirect: (@MainActor (String) -> Void)?
    let onLatestPageLoaded: ((UUID) -> Void)?
    let onRoleAction: (@MainActor (UUID, String, OrbieChatSnapshot) -> Void)?
    let onOpenWorkflow: (@MainActor (UUID, UUID) -> Void)?
    let onAttachmentInterrupted: ((String) -> Void)?
    let onDismiss: () -> Void
    let statusCard: (OrbieChatSnapshot?) -> StatusCard
    let emptyState: (OrbieChatSnapshot) -> EmptyState

    @State private var negotiation = OrbieChatNegotiation()
    @State private var artifactReader = AgentChatArtifactReader()
    @Dependency(ClipboardClient.self) private var clipboard
    @State private var localPagination = ChatPaginationState()

    public init(
        endpoint: OrbieChatEndpoint,
        conversationID: String,
        expectedHostID: UUID? = nil,
        expectedCreationID: UUID? = nil,
        expectedInstance: AgentWorkflowInstance? = nil,
        title: String = "Orbie",
        drafts: ChatDrafts,
        modelSwitchHostID: String? = nil,
        pagination: Binding<ChatPaginationState>? = nil,
        isVisible: Bool = true,
        isActive: Bool = true,
        autoFocus: Bool = false,
        focusEnabled: Bool = true,
        draftAccessibilityID: String = "orbie-panel-draft",
        sendAccessibilityID: String = "orbie-panel-send",
        originalRequestID: UUID? = nil,
        pendingLatestRequestID: UUID? = nil,
        refreshRevision: Int = 0,
        hasEmptyState: Bool = false,
        paneForInstance: @escaping @MainActor (AgentWorkflowInstance?) -> PaneState? = { _ in nil },
        acknowledge: @escaping @MainActor (MarkHandled) -> Void = { _ in },
        openTerminal: @escaping @MainActor () -> Void = { },
        openFileReference: (@MainActor (UUID, String, OrbieChatSnapshot, OrbieChatNegotiation) -> Void)? = nil,
        loadArtifact: @escaping @MainActor (UUID, String, ChatArtifactKind, OrbieChatSnapshot, OrbieChatNegotiation, AgentChatArtifactReader) async throws -> Data,
        onSnapshot: (@MainActor (OrbieChatSnapshot) -> Void)? = nil,
        onConversationRedirect: (@MainActor (String) -> Void)? = nil,
        onLatestPageLoaded: ((UUID) -> Void)? = nil,
        onRoleAction: (@MainActor (UUID, String, OrbieChatSnapshot) -> Void)? = nil,
        onOpenWorkflow: (@MainActor (UUID, UUID) -> Void)? = nil,
        onAttachmentInterrupted: ((String) -> Void)? = nil,
        onDismiss: @escaping () -> Void = { },
        @ViewBuilder statusCard: @escaping (OrbieChatSnapshot?) -> StatusCard = { _ in EmptyView() },
        @ViewBuilder emptyState: @escaping (OrbieChatSnapshot) -> EmptyState = { _ in EmptyView() }
    ) {
        self.endpoint = endpoint
        self.conversationID = conversationID
        self.expectedHostID = expectedHostID
        self.expectedCreationID = expectedCreationID
        self.expectedInstance = expectedInstance
        self.title = title
        self.drafts = drafts
        self.modelSwitchHostID = modelSwitchHostID
        self.externalPagination = pagination
        self.isVisible = isVisible
        self.isActive = isActive
        self.autoFocus = autoFocus
        self.focusEnabled = focusEnabled
        self.draftAccessibilityID = draftAccessibilityID
        self.sendAccessibilityID = sendAccessibilityID
        self.originalRequestID = originalRequestID
        self.pendingLatestRequestID = pendingLatestRequestID
        self.refreshRevision = refreshRevision
        self.hasEmptyState = hasEmptyState
        self.paneForInstance = paneForInstance
        self.acknowledge = acknowledge
        self.openTerminal = openTerminal
        self.openFileReference = openFileReference
        self.loadArtifact = loadArtifact
        self.onSnapshot = onSnapshot
        self.onConversationRedirect = onConversationRedirect
        self.onLatestPageLoaded = onLatestPageLoaded
        self.onRoleAction = onRoleAction
        self.onOpenWorkflow = onOpenWorkflow
        self.onAttachmentInterrupted = onAttachmentInterrupted
        self.onDismiss = onDismiss
        self.statusCard = statusCard
        self.emptyState = emptyState
    }

    private var paginationBinding: Binding<ChatPaginationState> {
        externalPagination ?? $localPagination
    }

    private var adapter: ChatSessionAdapter {
        let openFile: (@MainActor (UUID, String, ChatPageSnapshot) -> Void)?
        if let handler = openFileReference {
            let currentNegotiation = negotiation
            openFile = { id, path, state in
                guard let orbie = state.orbieSnapshot else { return }
                handler(id, path, orbie, currentNegotiation)
            }
        } else {
            openFile = nil
        }
        let customAction: (@MainActor (UUID, String, ChatPageSnapshot) -> Void)?
        if let handler = onRoleAction {
            customAction = { id, action, state in
                guard let orbie = state.orbieSnapshot else { return }
                handler(id, action, orbie)
            }
        } else {
            customAction = nil
        }
        let currentNegotiation = negotiation
        let currentReader = artifactReader
        let artifactLoader = loadArtifact
        let loadData: @MainActor (UUID, String, ChatArtifactKind, ChatPageSnapshot) async throws -> Data = { id, path, kind, state in
            guard let orbie = state.orbieSnapshot else {
                throw AgentWorkflowError("The source conversation is unavailable.")
            }
            return try await artifactLoader(id, path, kind, orbie, currentNegotiation, currentReader)
        }
        let adopted: (@MainActor (ChatPageSnapshot) -> Void)? = onSnapshot.map { handler in
            let forward: @MainActor (ChatPageSnapshot) -> Void = { state in
                if let orbie = state.orbieSnapshot {
                    handler(orbie)
                }
            }
            return forward
        }
        return ChatSessionAdapter.orbieChat(
            endpoint: endpoint,
            conversationID: conversationID,
            expectedHostID: expectedHostID,
            expectedCreationID: expectedCreationID,
            expectedInstance: expectedInstance,
            title: title,
            modelSwitchHostID: modelSwitchHostID,
            negotiation: negotiation,
            draftAccessibilityID: draftAccessibilityID,
            sendAccessibilityID: sendAccessibilityID,
            paneForInstance: paneForInstance,
            acknowledge: acknowledge,
            openTerminal: openTerminal,
            openFileReference: openFile,
            loadArtifact: loadData,
            onCustomAction: customAction,
            onSnapshotAdopted: adopted,
            onConversationRedirect: onConversationRedirect
        )
    }

    public var body: some View {
        ChatConversationView(
            adapter: adapter,
            drafts: drafts,
            pagination: paginationBinding,
            isVisible: isVisible,
            isActive: isActive,
            autoFocus: autoFocus,
            focusEnabled: focusEnabled,
            onDismiss: onDismiss,
            originalRequestID: originalRequestID,
            pendingLatestRequestID: pendingLatestRequestID,
            refreshRevision: refreshRevision,
            hasEmptyState: hasEmptyState,
            onLatestPageLoaded: onLatestPageLoaded,
            onOpenWorkflow: onOpenWorkflow,
            onAttachmentInterrupted: onAttachmentInterrupted,
            clipboard: _clipboard,
            topBanner: { state in sourceBanner(state) },
            statusCard: { state in statusCard(state?.orbieSnapshot) },
            emptyState: { state in
                if let orbie = state.orbieSnapshot {
                    emptyState(orbie)
                }
            }
        )
    }

    @ViewBuilder
    private func sourceBanner(_ state: ChatPageSnapshot?) -> some View {
        if negotiation.supports(.readOnlyHistory), let state, state.instance != nil {
            let activeSource = paginationBinding.wrappedValue.source ?? state.source
            HStack(spacing: 8) {
                Picker("History Source", selection: Binding(
                    get: { activeSource },
                    set: { next in paginationBinding.wrappedValue.switchSource(next) }
                )) {
                    Text("Live Chat").tag(OrbieChatHistorySource.native)
                    Text("Saved Records").tag(OrbieChatHistorySource.saved)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 220)
                .accessibilityIdentifier("orbie-history-source")
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
        } else if negotiation.supports(.readOnlyHistory), let state, state.isArchived, !state.messages.isEmpty {
            HStack {
                Text("Saved Records").font(.caption2).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16).padding(.top, 4)
        }
    }
}
