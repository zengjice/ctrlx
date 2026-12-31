import CtrlxNetworking
import Foundation

/// Per-view history cursor and request-version guard.
/// Kept outside shared services so the Mac panel and Orbiters sheet never move each other's position.
public struct ChatPaginationState: Equatable, Sendable {
    public private(set) var requestVersion = UUID()
    public private(set) var cursor: UUID?
    public private(set) var newerStack: [UUID?] = []
    public private(set) var savedForward = false
    public private(set) var source: OrbieChatHistorySource?
    public private(set) var latestJumpID: UUID?
    public private(set) var loadedRequestVersion: UUID?
    public private(set) var loadedSource: OrbieChatHistorySource?
    public private(set) var loadedConversationID: String?

    public init() { }

    public var isViewingEarlier: Bool {
        cursor != nil
    }

    public var canGoNewer: Bool {
        !newerStack.isEmpty || (savedForward && cursor != nil)
    }

    public mutating func invalidateRequests() {
        requestVersion = UUID()
    }

    public func isCurrent(_ request: Self) -> Bool {
        requestVersion == request.requestVersion
    }

    public mutating func loadEarlier(cursor: UUID) {
        newerStack.append(self.cursor)
        self.cursor = cursor
        savedForward = false
        latestJumpID = nil
        invalidateRequests()
    }

    @discardableResult
    public mutating func loadNewer(savedNewerCursor: UUID?, isLegacyV1: Bool, scrollToBottomOnLatest: Bool = false) -> Bool {
        if isLegacyV1 {
            if let next = savedNewerCursor {
                cursor = next
                newerStack = []
                savedForward = true
                latestJumpID = nil
                invalidateRequests()
                return true
            }
            if cursor != nil {
                returnToLatest(scrollToBottom: scrollToBottomOnLatest)
                return true
            }
            return false
        }
        if !newerStack.isEmpty {
            let nextCursor = newerStack.removeLast()
            if nextCursor == nil {
                returnToLatest(scrollToBottom: scrollToBottomOnLatest)
            } else {
                cursor = nextCursor
                savedForward = false
                latestJumpID = nil
                invalidateRequests()
            }
            return true
        }
        if cursor != nil {
            returnToLatest(scrollToBottom: scrollToBottomOnLatest)
            return true
        }
        return false
    }

    public mutating func returnToLatest(scrollToBottom: Bool = false) {
        cursor = nil
        newerStack = []
        savedForward = false
        latestJumpID = scrollToBottom ? UUID() : nil
        invalidateRequests()
    }

    public mutating func resetSourceAndPagination() {
        guard source != nil || cursor != nil || !newerStack.isEmpty || savedForward else { return }
        source = nil
        returnToLatest(scrollToBottom: false)
    }

    public mutating func switchSource(_ next: OrbieChatHistorySource) {
        guard source != next else { return }
        source = next
        cursor = nil
        newerStack = []
        savedForward = false
        latestJumpID = nil
        invalidateRequests()
    }

    public mutating func clearLatestJump(_ id: UUID) {
        guard latestJumpID == id else { return }
        latestJumpID = nil
    }

    public mutating func markLoaded(requestVersion: UUID, source: OrbieChatHistorySource, conversationID: String) {
        loadedRequestVersion = requestVersion
        loadedSource = source
        loadedConversationID = conversationID
    }

    public mutating func clearLoaded() {
        loadedRequestVersion = nil
        loadedSource = nil
        loadedConversationID = nil
    }

    public func allowsPagination(from snapshotSource: OrbieChatHistorySource) -> Bool {
        source == nil || source == snapshotSource
    }

    public func canPaginate(snapshotSource: OrbieChatHistorySource, conversationID: String) -> Bool {
        canPaginate(
            snapshotSource: snapshotSource,
            conversationID: conversationID,
            loadedVersion: loadedRequestVersion,
            loadedSource: loadedSource,
            loadedConversationID: loadedConversationID
        )
    }

    public func canPaginate(
        snapshotSource: OrbieChatHistorySource,
        conversationID: String,
        loadedVersion: UUID?,
        loadedSource: OrbieChatHistorySource?,
        loadedConversationID: String?
    ) -> Bool {
        loadedVersion == requestVersion
            && loadedSource == snapshotSource
            && loadedConversationID == conversationID
            && allowsPagination(from: snapshotSource)
    }
}

public struct ChatMutationReceipt: Sendable {
    public let acceptedMessageID: UUID?
    public let acceptedMessageFailed: Bool
    public let acceptedMessageStatus: AgentWorkflowInvocationStatus?
    public let snapshot: ChatPageSnapshot?

    public init(
        acceptedMessageID: UUID? = nil,
        acceptedMessageFailed: Bool = false,
        acceptedMessageStatus: AgentWorkflowInvocationStatus? = nil,
        snapshot: ChatPageSnapshot? = nil
    ) {
        self.acceptedMessageID = acceptedMessageID
        self.acceptedMessageFailed = acceptedMessageFailed
        self.acceptedMessageStatus = acceptedMessageStatus
        self.snapshot = snapshot
    }
}

public struct ChatPageSnapshot: Sendable {
    public let hostID: UUID
    public let conversationID: String
    public let requestedConversationID: String
    public let redirectedFrom: String?
    public let previousConversationIDs: [String]?
    public let title: String
    public let creationID: UUID?
    public let instance: AgentWorkflowInstance?
    public let replyInstance: AgentWorkflowInstance?
    public let source: OrbieChatHistorySource
    public let isLegacyV1: Bool
    public var messages: [RichChatMessage]
    public var textReferences: [AgentChatTextReference]
    public var olderCursor: UUID?
    public var newerCursor: UUID?
    public var historyIssue: String?
    public var historySyncing: Bool
    public var historyRevision: UUID?
    public var historyGeneration: UUID?
    public var historyInvalidated: Bool
    public var historyPageID: UUID?
    public let canSendWhileBusy: Bool
    public let supportsWorkingModelSwitch: Bool
    public let supportsStagedAttachmentPreview: Bool
    public let followUpParentID: UUID?
    public let inputIssue: String?
    public let pendingMessage: AgentChatPendingMessage?
    public let workflowID: UUID?
    public let form: AgentChatForm?
    public let pendingQuestionCount: Int
    public let questionForms: [AgentChatForm]?
    public let fileContext: RepositoryFileContext?
    public let canNavigate: Bool
    public let navigationSelection: AgentChatNavigationSelection?
    public let initialDraft: String?
    public let fixedInitialMessageID: UUID?
    public let isArchived: Bool
    public var agentSnapshot: AgentChatSnapshot?
    public let orbieSnapshot: OrbieChatSnapshot?
    public let openTiming: AgentChatHostTiming?

    public func stopWaitingTarget(for messageID: UUID, isRoleSession: Bool) -> AgentChatPendingMessage? {
        if let pending = pendingMessage, pending.id == messageID {
            return pending
        }
        guard
            let message = messages.first(where: { $0.id == messageID }),
            (isRoleSession && message.pending) || message.recovery?.phase == .resending,
            let resolved = instance ?? orbieSnapshot?.binding else { return nil }
        return .init(id: messageID, instance: resolved)
    }

    public init(
        hostID: UUID,
        conversationID: String,
        requestedConversationID: String? = nil,
        redirectedFrom: String? = nil,
        previousConversationIDs: [String]? = nil,
        title: String,
        creationID: UUID? = nil,
        instance: AgentWorkflowInstance? = nil,
        replyInstance: AgentWorkflowInstance? = nil,
        source: OrbieChatHistorySource = .native,
        isLegacyV1: Bool = false,
        messages: [RichChatMessage] = [],
        textReferences: [AgentChatTextReference] = [],
        olderCursor: UUID? = nil,
        newerCursor: UUID? = nil,
        historyIssue: String? = nil,
        historySyncing: Bool = false,
        historyRevision: UUID? = nil,
        historyGeneration: UUID? = nil,
        historyInvalidated: Bool = false,
        historyPageID: UUID? = nil,
        canSendWhileBusy: Bool = false,
        supportsWorkingModelSwitch: Bool = false,
        supportsStagedAttachmentPreview: Bool = false,
        followUpParentID: UUID? = nil,
        inputIssue: String? = nil,
        pendingMessage: AgentChatPendingMessage? = nil,
        workflowID: UUID? = nil,
        form: AgentChatForm? = nil,
        pendingQuestionCount: Int = 0,
        questionForms: [AgentChatForm]? = nil,
        fileContext: RepositoryFileContext? = nil,
        canNavigate: Bool = false,
        navigationSelection: AgentChatNavigationSelection? = nil,
        initialDraft: String? = nil,
        fixedInitialMessageID: UUID? = nil,
        isArchived: Bool = false,
        agentSnapshot: AgentChatSnapshot? = nil,
        orbieSnapshot: OrbieChatSnapshot? = nil,
        openTiming: AgentChatHostTiming? = nil
    ) {
        self.hostID = hostID
        self.conversationID = conversationID
        self.requestedConversationID = requestedConversationID ?? conversationID
        self.redirectedFrom = redirectedFrom
        self.previousConversationIDs = previousConversationIDs
        self.title = title
        self.creationID = creationID
        self.instance = instance
        self.replyInstance = replyInstance
        self.source = source
        self.isLegacyV1 = isLegacyV1
        self.messages = messages
        self.textReferences = textReferences
        self.olderCursor = olderCursor
        self.newerCursor = newerCursor
        self.historyIssue = historyIssue
        self.historySyncing = historySyncing
        self.historyRevision = historyRevision
        self.historyGeneration = historyGeneration
        self.historyInvalidated = historyInvalidated
        self.historyPageID = historyPageID
        self.canSendWhileBusy = canSendWhileBusy
        self.supportsWorkingModelSwitch = supportsWorkingModelSwitch
        self.supportsStagedAttachmentPreview = supportsStagedAttachmentPreview
        self.followUpParentID = followUpParentID
        self.inputIssue = inputIssue
        self.pendingMessage = pendingMessage
        self.workflowID = workflowID
        self.form = form
        self.pendingQuestionCount = pendingQuestionCount
        self.questionForms = questionForms
        self.fileContext = fileContext
        self.canNavigate = canNavigate
        self.navigationSelection = navigationSelection
        self.initialDraft = initialDraft
        self.fixedInitialMessageID = fixedInitialMessageID
        self.isArchived = isArchived
        self.agentSnapshot = agentSnapshot
        self.orbieSnapshot = orbieSnapshot
        self.openTiming = openTiming
    }

    public var composerNotice: String? {
        if let agentSnapshot {
            return agentSnapshot.composerNotice
        }
        guard !isArchived else { return nil }
        guard let pendingMessage else {
            if orbieSnapshot != nil, messages.contains(where: \.pending), instance?.readiness != .awaitingHuman {
                return nil
            }
            return inputIssue
        }
        if let inputIssue, inputIssue != "This Agent has an unfinished message. Open its terminal for questions or approvals." {
            return inputIssue
        }
        if let instance, !pendingMessage.instance.matchesBinding(instance) {
            return "A previous message is still pending."
        }
        guard instance?.readiness != .busy, form == nil, pendingQuestionCount == 0 else { return nil }
        return "Waiting for the Agent to finish the previous message."
    }

    public static func from(agent: AgentChatSnapshot, title: String, openTiming: AgentChatHostTiming? = nil) -> Self {
        Self(
            hostID: agent.hostID,
            conversationID: agent.instance.conversationID,
            title: title,
            instance: agent.instance,
            source: .native,
            isLegacyV1: false,
            messages: agent.messages,
            textReferences: agent.textReferences,
            olderCursor: agent.olderPageBeforeID,
            newerCursor: nil,
            historyIssue: agent.historyIssue,
            historySyncing: agent.historySyncing == true,
            historyRevision: agent.historyRevision,
            historyGeneration: agent.historyGeneration,
            historyInvalidated: agent.historyInvalidated == true,
            historyPageID: agent.historyPageID,
            canSendWhileBusy: agent.canSendWhileBusy == true,
            supportsWorkingModelSwitch: agent.supportsWorkingModelSwitch == true,
            supportsStagedAttachmentPreview: agent.supportsStagedAttachmentPreview == true,
            followUpParentID: agent.followUpParentID,
            inputIssue: agent.inputIssue,
            pendingMessage: agent.pendingMessage,
            workflowID: agent.workflowID,
            form: agent.form,
            pendingQuestionCount: agent.pendingQuestionCount ?? 0,
            questionForms: agent.questionForms,
            fileContext: agent.fileContext,
            canNavigate: agent.canNavigate == true,
            navigationSelection: agent.navigationSelection,
            isArchived: false,
            agentSnapshot: agent,
            orbieSnapshot: nil,
            openTiming: openTiming
        )
    }

    public static func from(orbie: OrbieChatSnapshot, requested: String) -> Self {
        let negotiated = orbie.sharedChatVersion == AgentChatWire.version
        if negotiated, orbie.historySource == .native, let chat = orbie.chat {
            return Self(
                hostID: orbie.hostID,
                conversationID: orbie.conversationID,
                requestedConversationID: requested,
                redirectedFrom: orbie.redirectedFrom,
                previousConversationIDs: orbie.previousConversationIDs,
                title: orbie.title,
                creationID: orbie.creationID,
                instance: chat.instance,
                replyInstance: orbie.replyInstance,
                source: .native,
                isLegacyV1: false,
                messages: chat.messages,
                textReferences: chat.textReferences,
                olderCursor: chat.olderPageBeforeID,
                newerCursor: nil,
                historyIssue: chat.historyIssue ?? orbie.historyIssue,
                historySyncing: chat.historySyncing == true,
                historyRevision: chat.historyRevision,
                historyGeneration: chat.historyGeneration,
                historyInvalidated: chat.historyInvalidated == true,
                historyPageID: chat.historyPageID,
                canSendWhileBusy: chat.canSendWhileBusy == true,
                supportsWorkingModelSwitch: chat.supportsWorkingModelSwitch == true,
                supportsStagedAttachmentPreview: orbie.supports(.stagedAttachmentPreview) || chat.supportsStagedAttachmentPreview == true,
                followUpParentID: chat.followUpParentID,
                inputIssue: chat.inputIssue,
                pendingMessage: chat.pendingMessage,
                workflowID: chat.workflowID,
                form: chat.form,
                pendingQuestionCount: chat.pendingQuestionCount ?? 0,
                questionForms: chat.questionForms,
                fileContext: chat.fileContext,
                canNavigate: false,
                navigationSelection: nil,
                initialDraft: orbie.initialDraft,
                fixedInitialMessageID: orbie.fixedInitialMessageID,
                isArchived: false,
                agentSnapshot: chat,
                orbieSnapshot: orbie
            )
        }
        let inner = negotiated ? orbie.chat : nil
        let instance = inner?.instance ?? orbie.instance
        let roleIssue: String? = if let issue = inner?.inputIssue {
            issue
        } else if !orbie.enabled {
            orbie.availability ?? "Orbie is disabled on this Host."
        } else if !orbie.hasCreation {
            orbie.availability ?? "Create Orbie to begin."
        } else {
            orbie.availability
        }
        return Self(
            hostID: orbie.hostID,
            conversationID: orbie.conversationID,
            requestedConversationID: requested,
            redirectedFrom: orbie.redirectedFrom,
            previousConversationIDs: orbie.previousConversationIDs,
            title: orbie.title,
            creationID: orbie.creationID,
            instance: instance,
            replyInstance: orbie.replyInstance,
            source: .saved,
            isLegacyV1: !negotiated,
            messages: orbie.messages,
            textReferences: orbie.textReferences ?? [],
            olderCursor: orbie.olderPageEndID,
            newerCursor: orbie.newerPageStartID,
            historyIssue: orbie.historyIssue,
            historySyncing: false,
            historyRevision: inner?.historyRevision ?? (negotiated ? orbie.historyRevision : nil),
            historyGeneration: nil,
            historyInvalidated: false,
            historyPageID: nil,
            canSendWhileBusy: inner?.canSendWhileBusy == true,
            supportsWorkingModelSwitch: (inner?.supportsWorkingModelSwitch ?? orbie.supportsWorkingModelSwitch) == true,
            supportsStagedAttachmentPreview: orbie.supports(.stagedAttachmentPreview),
            followUpParentID: inner?.followUpParentID,
            inputIssue: roleIssue,
            pendingMessage: inner?.pendingMessage ?? orbie.pendingMessage,
            workflowID: inner?.workflowID,
            form: inner?.form,
            pendingQuestionCount: inner?.pendingQuestionCount ?? 0,
            questionForms: inner?.questionForms,
            fileContext: nil,
            canNavigate: false,
            navigationSelection: nil,
            initialDraft: orbie.initialDraft,
            fixedInitialMessageID: orbie.fixedInitialMessageID,
            isArchived: instance == nil,
            agentSnapshot: nil,
            orbieSnapshot: orbie
        )
    }

    public func withCachedPreview(_ cached: ChatPageCache.CachedPage, previous: Self?) -> Self {
        Self(
            hostID: hostID,
            conversationID: conversationID,
            requestedConversationID: requestedConversationID,
            redirectedFrom: nil,
            previousConversationIDs: nil,
            title: title,
            creationID: creationID,
            instance: previous?.instance ?? instance,
            source: source,
            isLegacyV1: isLegacyV1,
            messages: cached.messages,
            textReferences: cached.textReferences,
            olderCursor: cached.olderCursor,
            newerCursor: cached.newerCursor,
            historyIssue: nil,
            historySyncing: false,
            historyRevision: cached.historyRevision,
            historyGeneration: cached.historyGeneration,
            historyInvalidated: false,
            historyPageID: cached.historyPageID,
            canSendWhileBusy: false,
            followUpParentID: nil,
            inputIssue: nil,
            pendingMessage: nil,
            workflowID: nil,
            form: nil,
            pendingQuestionCount: 0,
            questionForms: nil,
            fileContext: nil,
            canNavigate: false,
            navigationSelection: nil,
            isArchived: true,
            agentSnapshot: nil,
            orbieSnapshot: nil
        )
    }
}

/// Bridges Agent Tab and Orbie/Orbiter endpoints to the shared `ChatConversationView` kernel.
@MainActor
public struct ChatSessionAdapter {
    public let id: String
    public let modelSwitchHostID: String?
    public let draftScopeHost: String
    public let initialDraftScope: String
    public let isRoleSession: Bool
    public let title: String
    public let pluginID: String?
    public let workflowRoute: String?
    public let readScopeKey: String
    public let targetIdentityKey: String
    public let draftAccessibilityID: String
    public let sendAccessibilityID: String
    public let earlierAccessibilityID: String
    public let newerAccessibilityID: String
    public let latestAccessibilityID: String
    public let showsCommands: Bool
    public let showsNavigation: Bool
    public let processRuntimeID: @MainActor () -> String?
    public let canDiscoverReplacement: @MainActor (ChatPageSnapshot) -> Bool
    public let supportsControlsOnly: @MainActor () -> Bool
    public let supportsModels: @MainActor () -> Bool
    public let supportsInterrupt: @MainActor () -> Bool
    public let supportsAttachments: @MainActor () -> Bool
    public let supportsFollowUp: @MainActor () -> Bool
    public let supportsTextLoading: @MainActor () -> Bool
    public let isConnected: @MainActor () -> Bool
    public let isReady: @MainActor () -> Bool
    public let isSupported: @MainActor () -> Bool
    public let isReceiptReady: @MainActor () -> Bool
    public let generation: @MainActor () -> UUID?
    public let onReadScopeChanged: @MainActor () -> Void
    public let paneForInstance: @MainActor (AgentWorkflowInstance?) -> PaneState?
    public let acknowledge: @MainActor (MarkHandled) -> Void
    public let openTerminal: @MainActor () -> Void
    public let openFileReference: (@MainActor (UUID, String, ChatPageSnapshot) -> Void)?
    public let loadArtifact: @MainActor (UUID, String, ChatArtifactKind, ChatPageSnapshot) async throws -> Data
    public let loadStagedAttachment: (@MainActor (UUID, String, ChatPageSnapshot) async throws -> Data?)?
    public let onCustomAction: (@MainActor (UUID, String, ChatPageSnapshot) -> Void)?
    public let remoteHostID: @MainActor (ChatPageSnapshot) -> String?
    public let loadCachedPreview: @MainActor (ChatPaginationState, ChatPageSnapshot?) -> ChatPageSnapshot?
    public let saveCachedPreview: @MainActor (ChatPageSnapshot, ChatPaginationState) -> Void
    public let loadSnapshot: @MainActor (ChatPaginationState, ChatPageSnapshot?, UUID?, OrbieChatHistorySource?, Bool, Bool) async throws -> ChatPageSnapshot?
    public let loadText: @MainActor (AgentChatTextReference, ChatPageSnapshot, @escaping @MainActor () throws -> Void) async throws -> String
    public let prepareBot: (@MainActor (ChatPageSnapshot) async throws -> ChatPageSnapshot)?
    public let send: @MainActor (OrbieChatSendAttempt) async throws -> ChatMutationReceipt
    public let receipt: @MainActor (OrbieChatSendAttempt) async throws -> ChatMutationReceipt
    public let stopWaiting: @MainActor (AgentChatPendingMessage, ChatPageSnapshot) async throws -> ChatMutationReceipt
    public let respond: @MainActor (String, AgentResponse, AgentWorkflowInstance, UUID, UUID?) async throws -> ChatMutationReceipt
    public let interrupt: @MainActor (AgentWorkflowInstance, UUID, UUID?) async throws -> ChatMutationReceipt
    public let stageAttachments: (@MainActor ([DroppedFile], AgentWorkflowInstance, UUID?) async throws -> [String])?
    public let insertCommand: (@MainActor (String, AgentWorkflowInstance) async throws -> Void)?
    public let sendNavigation: (@MainActor (TmuxKey, ChatPageSnapshot, ContinuousClock.Instant) async throws -> Void)?
    public let models: @MainActor (AgentModelControls, AgentWorkflowInstance, UUID, UUID?) async throws -> AgentModelSnapshot
    public let onSnapshotAdopted: (@MainActor (ChatPageSnapshot) -> Void)?
    public let onConversationRedirect: (@MainActor (String) -> Void)?

    public init(
        id: String,
        modelSwitchHostID: String? = nil,
        draftScopeHost: String,
        initialDraftScope: String,
        isRoleSession: Bool,
        title: String,
        pluginID: String? = nil,
        workflowRoute: String? = nil,
        readScopeKey: String,
        targetIdentityKey: String,
        draftAccessibilityID: String = "agent-chat-draft",
        sendAccessibilityID: String = "agent-chat-send",
        earlierAccessibilityID: String = "agent-chat-earlier",
        newerAccessibilityID: String = "agent-chat-newer",
        latestAccessibilityID: String = "agent-chat-latest",
        showsCommands: Bool = false,
        showsNavigation: Bool = false,
        processRuntimeID: @escaping @MainActor () -> String? = { nil },
        canDiscoverReplacement: @escaping @MainActor (ChatPageSnapshot) -> Bool = { _ in false },
        supportsControlsOnly: @escaping @MainActor () -> Bool = { true },
        supportsModels: @escaping @MainActor () -> Bool = { true },
        supportsInterrupt: @escaping @MainActor () -> Bool = { true },
        supportsAttachments: @escaping @MainActor () -> Bool = { true },
        supportsFollowUp: @escaping @MainActor () -> Bool = { true },
        supportsTextLoading: @escaping @MainActor () -> Bool = { true },
        isConnected: @escaping @MainActor () -> Bool,
        isReady: @escaping @MainActor () -> Bool,
        isSupported: @escaping @MainActor () -> Bool,
        isReceiptReady: @escaping @MainActor () -> Bool = { true },
        generation: @escaping @MainActor () -> UUID? = { nil },
        onReadScopeChanged: @escaping @MainActor () -> Void = { },
        paneForInstance: @escaping @MainActor (AgentWorkflowInstance?) -> PaneState? = { _ in nil },
        acknowledge: @escaping @MainActor (MarkHandled) -> Void = { _ in },
        openTerminal: @escaping @MainActor () -> Void = { },
        openFileReference: (@MainActor (UUID, String, ChatPageSnapshot) -> Void)? = nil,
        loadArtifact: @escaping @MainActor (UUID, String, ChatArtifactKind, ChatPageSnapshot) async throws -> Data = { _, _, _, _ in
            throw AgentWorkflowError("The original Agent workspace is unavailable.")
        },
        loadStagedAttachment: (@MainActor (UUID, String, ChatPageSnapshot) async throws -> Data?)? = nil,
        onCustomAction: (@MainActor (UUID, String, ChatPageSnapshot) -> Void)? = nil,
        remoteHostID: @escaping @MainActor (ChatPageSnapshot) -> String? = { _ in nil },
        loadCachedPreview: @escaping @MainActor (ChatPaginationState, ChatPageSnapshot?) -> ChatPageSnapshot? = { _, _ in nil },
        saveCachedPreview: @escaping @MainActor (ChatPageSnapshot, ChatPaginationState) -> Void = { _, _ in },
        loadSnapshot: @escaping @MainActor (ChatPaginationState, ChatPageSnapshot?, UUID?, OrbieChatHistorySource?, Bool, Bool) async throws -> ChatPageSnapshot?,
        loadText: @escaping @MainActor (AgentChatTextReference, ChatPageSnapshot, @escaping @MainActor () throws -> Void) async throws -> String,
        prepareBot: (@MainActor (ChatPageSnapshot) async throws -> ChatPageSnapshot)? = nil,
        send: @escaping @MainActor (OrbieChatSendAttempt) async throws -> ChatMutationReceipt,
        receipt: @escaping @MainActor (OrbieChatSendAttempt) async throws -> ChatMutationReceipt,
        stopWaiting: @escaping @MainActor (AgentChatPendingMessage, ChatPageSnapshot) async throws -> ChatMutationReceipt,
        respond: @escaping @MainActor (String, AgentResponse, AgentWorkflowInstance, UUID, UUID?) async throws -> ChatMutationReceipt,
        interrupt: @escaping @MainActor (AgentWorkflowInstance, UUID, UUID?) async throws -> ChatMutationReceipt,
        stageAttachments: (@MainActor ([DroppedFile], AgentWorkflowInstance, UUID?) async throws -> [String])? = nil,
        insertCommand: (@MainActor (String, AgentWorkflowInstance) async throws -> Void)? = nil,
        sendNavigation: (@MainActor (TmuxKey, ChatPageSnapshot, ContinuousClock.Instant) async throws -> Void)? = nil,
        models: @escaping @MainActor (AgentModelControls, AgentWorkflowInstance, UUID, UUID?) async throws -> AgentModelSnapshot,
        onSnapshotAdopted: (@MainActor (ChatPageSnapshot) -> Void)? = nil,
        onConversationRedirect: (@MainActor (String) -> Void)? = nil
    ) {
        self.id = id
        self.modelSwitchHostID = modelSwitchHostID
        self.draftScopeHost = draftScopeHost
        self.initialDraftScope = initialDraftScope
        self.isRoleSession = isRoleSession
        self.title = title
        self.pluginID = pluginID
        self.workflowRoute = workflowRoute
        self.readScopeKey = readScopeKey
        self.targetIdentityKey = targetIdentityKey
        self.draftAccessibilityID = draftAccessibilityID
        self.sendAccessibilityID = sendAccessibilityID
        self.earlierAccessibilityID = earlierAccessibilityID
        self.newerAccessibilityID = newerAccessibilityID
        self.latestAccessibilityID = latestAccessibilityID
        self.showsCommands = showsCommands
        self.showsNavigation = showsNavigation
        self.processRuntimeID = processRuntimeID
        self.canDiscoverReplacement = canDiscoverReplacement
        self.supportsControlsOnly = supportsControlsOnly
        self.supportsModels = supportsModels
        self.supportsInterrupt = supportsInterrupt
        self.supportsAttachments = supportsAttachments
        self.supportsFollowUp = supportsFollowUp
        self.supportsTextLoading = supportsTextLoading
        self.isConnected = isConnected
        self.isReady = isReady
        self.isSupported = isSupported
        self.isReceiptReady = isReceiptReady
        self.generation = generation
        self.onReadScopeChanged = onReadScopeChanged
        self.paneForInstance = paneForInstance
        self.acknowledge = acknowledge
        self.openTerminal = openTerminal
        self.openFileReference = openFileReference
        self.loadArtifact = loadArtifact
        self.loadStagedAttachment = loadStagedAttachment
        self.onCustomAction = onCustomAction
        self.remoteHostID = remoteHostID
        self.loadCachedPreview = loadCachedPreview
        self.saveCachedPreview = saveCachedPreview
        self.loadSnapshot = loadSnapshot
        self.loadText = loadText
        self.prepareBot = prepareBot
        self.send = send
        self.receipt = receipt
        self.stopWaiting = stopWaiting
        self.respond = respond
        self.interrupt = interrupt
        self.stageAttachments = stageAttachments
        self.insertCommand = insertCommand
        self.sendNavigation = sendNavigation
        self.models = models
        self.onSnapshotAdopted = onSnapshotAdopted
        self.onConversationRedirect = onConversationRedirect
    }

    public static func agentChat(
        endpoint: AgentChatEndpoint,
        artifactReader: AgentChatArtifactReader,
        fileSource: ((AgentWorkflowInstance) throws -> FileBrowserSource)?,
        openTerminal: @escaping @MainActor () -> Void
    ) -> Self {
        let target = endpoint.target
        let targetKey = "\(target.workspacePane.serverID):\(target.workspacePane.sessionID):\(target.workspacePane.windowID):\(target.workspacePane.paneID):\(target.pluginID):\(target.conversationID ?? "")"
        let initialScope = target.conversationID.map { "conversation:\(target.pluginID):\($0)" } ?? "unresolved"
        let readScopeKey = "\(endpoint.id):\(target.workspacePane.windowID):\(target.workspacePane.sessionID):\(target.pluginID):\(target.conversationID ?? ""):\(endpoint.pane?.agentSession?.processRuntimeID ?? "")"
        func makeReceipt(_ response: AgentChatResponse) -> ChatMutationReceipt {
            ChatMutationReceipt(
                acceptedMessageID: response.acceptedMessageID,
                acceptedMessageFailed: response.acceptedMessageFailed == true,
                acceptedMessageStatus: response.acceptedMessageStatus,
                snapshot: response.snapshot.map { ChatPageSnapshot.from(agent: $0, title: endpoint.title) }
            )
        }
        let loadArtifact: @MainActor (UUID, String, ChatArtifactKind, ChatPageSnapshot) async throws -> Data = { id, path, kind, state in
            guard let instance = state.instance, let context = state.fileContext, let fileSource else {
                throw AgentWorkflowError("The original Agent workspace is unavailable.")
            }
            guard AgentChatArtifactReader.isSupported(path: path, kind: kind) else {
                throw AgentWorkflowError("This file cannot be loaded inside the conversation.")
            }
            let source = try fileSource(instance)
            return try await artifactReader.load(path, messageID: id, instance: instance, context: context, source: source)
        }
        let loadStagedAttachment: @MainActor (UUID, String, ChatPageSnapshot) async throws -> Data? = { id, path, state in
            guard endpoint.isReady, endpoint.isSupported, state.supportsStagedAttachmentPreview, let instance = state.instance else { return nil }
            let response = try await endpoint.request(.stagedAttachment(messageID: id, path: path), instance: instance)
            return response.stagedAttachmentData
        }
        let loadSnapshot: @MainActor (ChatPaginationState, ChatPageSnapshot?, UUID?, OrbieChatHistorySource?, Bool, Bool) async throws -> ChatPageSnapshot? = { pagination, previousPage, fallbackHostID, _, controlsOnly, measureOpen in
            let response = try await endpoint.request(
                .snapshot(endingBefore: controlsOnly ? nil : pagination.cursor),
                hostID: previousPage?.hostID ?? fallbackHostID,
                controlsOnly: controlsOnly,
                previousPage: controlsOnly ? nil : previousPage?.agentSnapshot,
                measureOpen: measureOpen,
                supportsFollowUpParent: true
            )
            return response.snapshot.map { ChatPageSnapshot.from(agent: $0, title: endpoint.title, openTiming: response.openTiming) }
        }
        let loadText: @MainActor (AgentChatTextReference, ChatPageSnapshot, @escaping @MainActor () throws -> Void) async throws -> String = { reference, state, validate in
            guard let instance = state.instance else {
                throw AgentWorkflowError("The source Agent is unavailable.")
            }
            return try await endpoint.text(reference, instance: instance, validate: validate)
        }
        let send: @MainActor (OrbieChatSendAttempt) async throws -> ChatMutationReceipt = { attempt in
            let response = try await endpoint.request(
                .send(id: attempt.id, text: attempt.text),
                instance: attempt.instance,
                expectedParentMessageID: attempt.followUpParentID
            )
            return makeReceipt(response)
        }
        let receipt: @MainActor (OrbieChatSendAttempt) async throws -> ChatMutationReceipt = { attempt in
            try makeReceipt(await endpoint.request(.receipt(attempt.id), instance: attempt.instance))
        }
        let stopWaiting: @MainActor (AgentChatPendingMessage, ChatPageSnapshot) async throws -> ChatMutationReceipt = { pending, state in
            guard let instance = state.instance else {
                throw AgentWorkflowError("The source Agent is unavailable.")
            }
            return try makeReceipt(await endpoint.request(.stopWaiting(pending), instance: instance))
        }
        let respond: @MainActor (String, AgentResponse, AgentWorkflowInstance, UUID, UUID?) async throws -> ChatMutationReceipt = { requestID, value, instance, _, _ in
            try makeReceipt(await endpoint.request(.respond(requestID: requestID, response: value), instance: instance, controlsOnly: true))
        }
        let interrupt: @MainActor (AgentWorkflowInstance, UUID, UUID?) async throws -> ChatMutationReceipt = { instance, _, _ in
            try makeReceipt(await endpoint.request(.interrupt, instance: instance))
        }
        let stageAttachments: @MainActor ([DroppedFile], AgentWorkflowInstance, UUID?) async throws -> [String] = { files, instance, _ in
            let response = try await endpoint.request(.stageAttachments(files), instance: instance)
            guard let paths = response.attachmentPaths, paths.count == files.count else {
                throw AgentWorkflowError("The Host did not confirm the attachments.")
            }
            return paths
        }
        let insertCommand: @MainActor (String, AgentWorkflowInstance) async throws -> Void = { command, instance in
            _ = try await endpoint.request(.insertCommand(command), instance: instance)
        }
        let sendNavigation: (@MainActor (TmuxKey, ChatPageSnapshot, ContinuousClock.Instant) async throws -> Void)?
        if endpoint.supportsNavigation {
            sendNavigation = { key, state, receivedAt in
                guard let agent = state.agentSnapshot else {
                    throw AgentWorkflowError("Agent navigation is unavailable.")
                }
                try await endpoint.sendNavigation(key, snapshot: agent, receivedAt: receivedAt)
            }
        } else {
            sendNavigation = nil
        }
        let models: @MainActor (AgentModelControls, AgentWorkflowInstance, UUID, UUID?) async throws -> AgentModelSnapshot = { request, instance, _, _ in
            let response = try await endpoint.request(
                .models(refresh: request.refresh, selection: request.selection, expectedSelection: request.expectedSelection, runtimeID: request.runtimeID),
                instance: instance,
                expectedModelConversationID: request.expectedConversationID
            )
            guard let models = response.models else {
                throw AgentWorkflowError("The Host returned no model controls.")
            }
            return models
        }
        return ChatSessionAdapter(
            id: endpoint.id,
            modelSwitchHostID: endpoint.workflowRoute,
            draftScopeHost: endpoint.id,
            initialDraftScope: initialScope,
            isRoleSession: false,
            title: endpoint.title,
            pluginID: target.pluginID,
            workflowRoute: endpoint.workflowRoute,
            readScopeKey: readScopeKey,
            targetIdentityKey: targetKey,
            showsCommands: true,
            showsNavigation: true,
            processRuntimeID: { endpoint.pane?.agentSession?.processRuntimeID },
            canDiscoverReplacement: { previous in
                guard let instance = previous.instance else { return false }
                return instance.conversationID.isEmpty && instance.pluginID == target.pluginID
                    && instance.workspacePane.isSamePane(as: target.workspacePane)
            },
            isConnected: { endpoint.isConnected },
            isReady: { endpoint.isReady },
            isSupported: { endpoint.isSupported },
            generation: { endpoint.generation },
            paneForInstance: { _ in endpoint.pane },
            acknowledge: endpoint.acknowledge,
            openTerminal: openTerminal,
            loadArtifact: loadArtifact,
            loadStagedAttachment: loadStagedAttachment,
            remoteHostID: { state in
                guard let instance = state.instance, let fileSource, let source = try? fileSource(instance), source.id != "local" else { return nil }
                return source.id
            },
            loadCachedPreview: { _, _ in
                AgentChatPageCache.shared.latest(for: endpoint).map { ChatPageSnapshot.from(agent: $0, title: endpoint.title) }
            },
            saveCachedPreview: { state, pagination in
                guard !pagination.isViewingEarlier, let agent = state.agentSnapshot else { return }
                AgentChatPageCache.shared.save(agent, for: endpoint)
            },
            loadSnapshot: loadSnapshot,
            loadText: loadText,
            send: send,
            receipt: receipt,
            stopWaiting: stopWaiting,
            respond: respond,
            interrupt: interrupt,
            stageAttachments: stageAttachments,
            insertCommand: insertCommand,
            sendNavigation: sendNavigation,
            models: models
        )
    }

    public static func orbieChat(
        endpoint: OrbieChatEndpoint,
        conversationID: String,
        expectedHostID: UUID?,
        expectedCreationID: UUID? = nil,
        expectedInstance: AgentWorkflowInstance? = nil,
        title: String,
        modelSwitchHostID: String?,
        negotiation: OrbieChatNegotiation,
        pageCache: ChatPageCache = .shared,
        draftAccessibilityID: String = "orbie-panel-draft",
        sendAccessibilityID: String = "orbie-panel-send",
        paneForInstance: @escaping @MainActor (AgentWorkflowInstance?) -> PaneState? = { _ in nil },
        acknowledge: @escaping @MainActor (MarkHandled) -> Void = { _ in },
        openTerminal: @escaping @MainActor () -> Void = { },
        openFileReference: (@MainActor (UUID, String, ChatPageSnapshot) -> Void)? = nil,
        loadArtifact: @escaping @MainActor (UUID, String, ChatArtifactKind, ChatPageSnapshot) async throws -> Data,
        onCustomAction: (@MainActor (UUID, String, ChatPageSnapshot) -> Void)? = nil,
        onSnapshotAdopted: (@MainActor (ChatPageSnapshot) -> Void)? = nil,
        onConversationRedirect: (@MainActor (String) -> Void)? = nil
    ) -> Self {
        let routeID = "\(endpoint.id):\(conversationID)"
        let hostScope = endpoint.isLocal ? "local" : endpoint.id
        let recordRemoteBinding: @MainActor (OrbieChatSnapshot) -> Void = { state in
            guard !endpoint.isLocal, let generation = endpoint.generation else { return }
            if state.conversationID == conversationID {
                pageCache.rememberBinding(route: routeID, generation: generation, hostID: state.hostID, creationID: state.creationID, instance: state.instance)
            } else {
                pageCache.clearBinding(route: routeID, generation: generation)
            }
        }
        return Self(
            id: routeID,
            modelSwitchHostID: modelSwitchHostID ?? hostScope,
            draftScopeHost: hostScope,
            initialDraftScope: conversationID,
            isRoleSession: true,
            title: title,
            pluginID: nil,
            workflowRoute: hostScope,
            readScopeKey: "\(endpoint.id):\(conversationID):\(expectedHostID?.uuidString ?? "")",
            targetIdentityKey: "\(endpoint.id):\(conversationID)",
            draftAccessibilityID: draftAccessibilityID,
            sendAccessibilityID: sendAccessibilityID,
            earlierAccessibilityID: "orbie-chat-earlier",
            newerAccessibilityID: "orbie-chat-newer",
            latestAccessibilityID: "orbie-chat-latest",
            showsCommands: false,
            showsNavigation: false,
            supportsControlsOnly: { negotiation.supports(.readOnlyHistory) },
            supportsModels: { true },
            supportsInterrupt: { negotiation.supports(.writeControls) },
            supportsAttachments: { negotiation.supports(.writeControls) },
            supportsFollowUp: { negotiation.supports(.writeControls) && negotiation.supports(.roleFollowUp) },
            supportsTextLoading: { negotiation.supports(.readOnlyHistory) },
            isConnected: { endpoint.isConnected },
            isReady: { endpoint.isReady },
            isSupported: { endpoint.isSupported },
            isReceiptReady: { negotiation.isRecorded(for: endpoint.generation) },
            generation: { endpoint.generation },
            onReadScopeChanged: { negotiation.resetIfNeeded(generation: endpoint.generation) },
            paneForInstance: paneForInstance,
            acknowledge: acknowledge,
            openTerminal: openTerminal,
            openFileReference: openFileReference,
            loadArtifact: loadArtifact,
            loadStagedAttachment: { id, path, state in
                negotiation.resetIfNeeded(generation: endpoint.generation)
                guard endpoint.isReady, endpoint.isSupported, negotiation.supports(.stagedAttachmentPreview) else { return nil }
                let response = try await endpoint.request(
                    .chat(conversationID: conversationID, .stagedAttachment(messageID: id, path: path)),
                    hostID: state.hostID,
                    creationID: state.creationID,
                    instance: state.source == .native ? state.instance : nil,
                    chatProtocol: AgentChatWire.version,
                    historySource: state.source
                )
                return response.stagedAttachmentData
            },
            onCustomAction: onCustomAction,
            remoteHostID: { _ in endpoint.isLocal ? nil : endpoint.id },
            loadCachedPreview: { pagination, previous in
                guard endpoint.isReady, endpoint.isSupported else { return nil }
                let remembered: ChatPageCache.RememberedBinding? = if
                    !endpoint.isLocal,
                    let generation = endpoint.generation,
                    previous == nil,
                    expectedCreationID == nil,
                    expectedInstance == nil {
                    pageCache.binding(route: routeID, generation: generation, expectedHostID: expectedHostID)
                } else {
                    nil
                }
                guard let hostID = previous?.hostID ?? expectedHostID ?? remembered?.hostID else { return nil }
                let creationID = previous?.creationID ?? expectedCreationID ?? remembered?.creationID
                let instance = previous?.instance ?? expectedInstance ?? remembered?.instance
                if remembered != nil, let instance, let pane = paneForInstance(instance), !ChatPageCache.matches(instance, pane: pane) {
                    return nil
                }
                let liveBinding = instance.map(ChatPageCache.LiveBinding.init)
                let candidateSources: [OrbieChatHistorySource]
                if let explicit = pagination.source ?? previous?.source {
                    candidateSources = [explicit]
                } else if negotiation.hasRecorded {
                    candidateSources = [negotiation.supports(.readOnlyHistory) ? .native : .saved]
                } else if liveBinding != nil {
                    candidateSources = [.native, .saved]
                } else {
                    candidateSources = [.saved]
                }
                for source in candidateSources {
                    let key = ChatPageCache.Key(
                        route: routeID,
                        generation: endpoint.generation,
                        hostID: hostID,
                        conversationID: conversationID,
                        creationID: creationID,
                        source: source,
                        cursor: pagination.cursor,
                        liveBinding: liveBinding
                    )
                    guard let cached = pageCache.page(for: key) else { continue }
                    let base = ChatPageSnapshot(
                        hostID: hostID,
                        conversationID: conversationID,
                        title: previous?.title ?? title,
                        creationID: creationID,
                        instance: instance,
                        source: source,
                        isLegacyV1: !negotiation.isNegotiated,
                        isArchived: true
                    )
                    return base.withCachedPreview(cached, previous: previous)
                }
                return nil
            },
            saveCachedPreview: { state, pagination in
                guard endpoint.isReady, endpoint.isSupported, !state.historyInvalidated, !state.historySyncing, state.historyIssue == nil, !state.messages.isEmpty else { return }
                let key = ChatPageCache.Key(
                    route: routeID,
                    generation: endpoint.generation,
                    hostID: state.hostID,
                    conversationID: state.conversationID,
                    creationID: state.creationID,
                    source: state.source,
                    cursor: pagination.cursor,
                    liveBinding: state.instance.map(ChatPageCache.LiveBinding.init)
                )
                pageCache.save(
                    .init(
                        messages: state.messages,
                        textReferences: state.textReferences,
                        olderCursor: state.olderCursor,
                        newerCursor: state.newerCursor,
                        historyRevision: state.historyRevision,
                        historyGeneration: state.historyGeneration,
                        historyPageID: state.historyPageID
                    ),
                    for: key
                )
            },
            loadSnapshot: { pagination, previousPage, fallbackHostID, currentSource, controlsOnly, _ in
                negotiation.resetIfNeeded(generation: endpoint.generation)
                let hostID = previousPage?.hostID ?? fallbackHostID ?? expectedHostID
                let effectiveSource = pagination.source ?? currentSource ?? previousPage?.source
                let response: OrbieChatResponse
                if controlsOnly {
                    guard negotiation.supports(.readOnlyHistory) else { return nil }
                    response = try await endpoint.request(
                        .chat(conversationID: conversationID, .snapshot(endingBefore: nil)),
                        hostID: hostID,
                        instance: previousPage?.instance,
                        chatProtocol: AgentChatWire.version,
                        controlsOnly: true,
                        observesHistory: true,
                        historySource: effectiveSource,
                        supportsFollowUpParent: negotiation.supports(.roleFollowUp)
                    )
                    guard let state = response.snapshot else { return nil }
                    guard state.conversationID == conversationID || state.redirectedFrom == conversationID else {
                        throw AgentWorkflowError("The Host returned another conversation. Reload before continuing.")
                    }
                    negotiation.record(snapshot: state, generation: endpoint.generation)
                    guard state.chat != nil else { return nil }
                    return ChatPageSnapshot.from(orbie: state, requested: conversationID)
                }
                var resolvedHostID = hostID
                var resolvedSource = currentSource
                if !negotiation.hasRecorded {
                    let probeResponse = try await endpoint.request(
                        .snapshot(conversationID: conversationID, endingAt: nil),
                        hostID: resolvedHostID,
                        chatProtocol: AgentChatWire.version,
                        observesHistory: true
                    )
                    guard let probeState = probeResponse.snapshot else { return nil }
                    guard probeState.conversationID == conversationID || probeState.redirectedFrom == conversationID else {
                        throw AgentWorkflowError("The Host returned another conversation. Reload before continuing.")
                    }
                    negotiation.record(snapshot: probeState, generation: endpoint.generation)
                    recordRemoteBinding(probeState)
                    resolvedHostID = resolvedHostID ?? probeState.hostID
                    resolvedSource = resolvedSource ?? probeState.historySource
                    if pagination.cursor == nil, pagination.source == nil || pagination.source == probeState.historySource {
                        return ChatPageSnapshot.from(orbie: probeState, requested: conversationID)
                    }
                    if !negotiation.supports(.readOnlyHistory), effectiveSource != .saved {
                        return ChatPageSnapshot.from(orbie: probeState, requested: conversationID)
                    }
                }
                if negotiation.supports(.readOnlyHistory) {
                    let readSaved = pagination.source == .saved || (pagination.source == nil && resolvedSource == .saved && pagination.cursor != nil)
                    if readSaved {
                        response = try await endpoint.request(
                            .snapshot(conversationID: conversationID, endingAt: pagination.cursor),
                            hostID: resolvedHostID,
                            chatProtocol: AgentChatWire.version,
                            observesHistory: true,
                            historySource: .saved,
                            supportsFollowUpParent: negotiation.supports(.roleFollowUp)
                        )
                    } else if pagination.cursor != nil || pagination.source == .native {
                        response = try await endpoint.request(
                            .chat(conversationID: conversationID, .snapshot(endingBefore: pagination.cursor)),
                            hostID: resolvedHostID,
                            chatProtocol: AgentChatWire.version,
                            observesHistory: true,
                            historySource: pagination.source,
                            supportsFollowUpParent: negotiation.supports(.roleFollowUp)
                        )
                    } else {
                        response = try await endpoint.request(
                            .snapshot(conversationID: conversationID, endingAt: nil),
                            hostID: resolvedHostID,
                            chatProtocol: AgentChatWire.version,
                            observesHistory: true,
                            historySource: nil,
                            supportsFollowUpParent: negotiation.supports(.roleFollowUp)
                        )
                    }
                } else if pagination.savedForward, let cursor = pagination.cursor {
                    response = try await endpoint.request(
                        .snapshotForward(conversationID: conversationID, startingAt: cursor),
                        hostID: resolvedHostID,
                        chatProtocol: AgentChatWire.version
                    )
                } else {
                    response = try await endpoint.request(
                        .snapshot(conversationID: conversationID, endingAt: pagination.cursor),
                        hostID: resolvedHostID,
                        chatProtocol: AgentChatWire.version
                    )
                }
                guard let state = response.snapshot else { return nil }
                guard state.conversationID == conversationID || state.redirectedFrom == conversationID else {
                    throw AgentWorkflowError("The Host returned another conversation. Reload before continuing.")
                }
                negotiation.record(snapshot: state, generation: endpoint.generation)
                recordRemoteBinding(state)
                return ChatPageSnapshot.from(orbie: state, requested: conversationID)
            },
            loadText: { reference, state, validate in
                guard negotiation.supports(.readOnlyHistory) else {
                    throw AgentWorkflowError("Loading full text requires an updated Host connection.")
                }
                return try await endpoint.text(
                    reference,
                    conversationID: state.conversationID,
                    hostID: state.hostID,
                    instance: state.source == .native ? state.instance : nil,
                    historySource: state.source,
                    validate: validate
                )
            },
            prepareBot: { state in
                guard let orbie = state.orbieSnapshot else {
                    throw AgentWorkflowError("Check this Orbiter before sending. Your draft is kept.")
                }
                let ready = try await endpoint.prepareToSend(orbie)
                negotiation.record(snapshot: ready, generation: endpoint.generation)
                recordRemoteBinding(ready)
                return ChatPageSnapshot.from(orbie: ready, requested: conversationID)
            },
            send: { attempt in
                negotiation.resetIfNeeded(generation: endpoint.generation)
                let response: OrbieChatResponse
                if negotiation.supports(.writeControls) {
                    response = try await endpoint.request(
                        .chat(conversationID: conversationID, .send(id: attempt.id, text: attempt.text)),
                        hostID: attempt.hostID,
                        creationID: attempt.creationID,
                        instance: attempt.instance,
                        botRevision: attempt.botRevision,
                        chatProtocol: AgentChatWire.version,
                        expectedParentMessageID: attempt.followUpParentID
                    )
                } else {
                    guard attempt.followUpParentID == nil else {
                        throw AgentWorkflowError("Follow-up sends require an updated Host connection.")
                    }
                    response = try await endpoint.request(
                        .send(conversationID: conversationID, id: attempt.id, text: attempt.text),
                        hostID: attempt.hostID,
                        creationID: attempt.creationID,
                        instance: attempt.instance,
                        botRevision: attempt.botRevision
                    )
                }
                return ChatMutationReceipt(
                    acceptedMessageID: response.acceptedMessageID,
                    acceptedMessageFailed: response.acceptedMessageFailed == true,
                    acceptedMessageStatus: response.acceptedMessageStatus,
                    snapshot: response.snapshot.map { ChatPageSnapshot.from(orbie: $0, requested: conversationID) }
                )
            },
            receipt: { attempt in
                negotiation.resetIfNeeded(generation: endpoint.generation)
                // Wait for the connection's snapshot probe before falling back to legacy v1 .receipt,
                // which treats .writing/.uncertain messages as accepted.
                guard negotiation.hasRecorded else { return ChatMutationReceipt() }
                let response: OrbieChatResponse = if negotiation.supports(.writeControls) {
                    try await endpoint.request(
                        .chat(conversationID: conversationID, .receipt(attempt.id)),
                        hostID: attempt.hostID,
                        creationID: attempt.creationID,
                        instance: attempt.instance,
                        chatProtocol: AgentChatWire.version
                    )
                } else {
                    try await endpoint.request(
                        .receipt(conversationID: conversationID, id: attempt.id),
                        hostID: attempt.hostID
                    )
                }
                return ChatMutationReceipt(
                    acceptedMessageID: response.acceptedMessageID,
                    acceptedMessageFailed: response.acceptedMessageFailed == true,
                    acceptedMessageStatus: response.acceptedMessageStatus,
                    snapshot: response.snapshot.map { ChatPageSnapshot.from(orbie: $0, requested: conversationID) }
                )
            },
            stopWaiting: { pending, state in
                negotiation.resetIfNeeded(generation: endpoint.generation)
                let usesNegotiated = negotiation.supports(.writeControls) && state.pendingMessage?.id == pending.id
                let response: OrbieChatResponse = if usesNegotiated {
                    try await endpoint.request(
                        .chat(conversationID: state.conversationID, .stopWaiting(pending)),
                        hostID: state.hostID,
                        creationID: state.creationID,
                        instance: pending.instance,
                        chatProtocol: AgentChatWire.version
                    )
                } else {
                    try await endpoint.request(
                        .stop(conversationID: state.conversationID, messageID: pending.id),
                        hostID: state.hostID,
                        creationID: state.creationID
                    )
                }
                return ChatMutationReceipt(
                    acceptedMessageID: response.acceptedMessageID ?? (usesNegotiated ? nil : pending.id),
                    acceptedMessageFailed: response.acceptedMessageFailed == true || !usesNegotiated,
                    acceptedMessageStatus: response.acceptedMessageStatus,
                    snapshot: response.snapshot.map { ChatPageSnapshot.from(orbie: $0, requested: state.conversationID) }
                )
            },
            respond: { requestID, value, instance, hostID, creationID in
                negotiation.resetIfNeeded(generation: endpoint.generation)
                guard negotiation.supports(.writeControls) else {
                    throw AgentWorkflowError("Answering questions in Orbie requires an updated Host connection.")
                }
                let response = try await endpoint.request(
                    .chat(conversationID: conversationID, .respond(requestID: requestID, response: value)),
                    hostID: hostID,
                    creationID: creationID,
                    instance: instance,
                    chatProtocol: AgentChatWire.version,
                    controlsOnly: true,
                    observesHistory: true,
                    supportsFollowUpParent: negotiation.supports(.roleFollowUp)
                )
                return ChatMutationReceipt(
                    acceptedMessageID: response.acceptedMessageID,
                    acceptedMessageFailed: response.acceptedMessageFailed == true,
                    acceptedMessageStatus: response.acceptedMessageStatus,
                    snapshot: response.snapshot.flatMap { $0.chat != nil ? ChatPageSnapshot.from(orbie: $0, requested: conversationID) : nil }
                )
            },
            interrupt: { instance, hostID, creationID in
                negotiation.resetIfNeeded(generation: endpoint.generation)
                guard negotiation.supports(.writeControls) else {
                    throw AgentWorkflowError("Interrupting from Orbie requires an updated Host connection.")
                }
                let response = try await endpoint.request(
                    .chat(conversationID: conversationID, .interrupt),
                    hostID: hostID,
                    creationID: creationID,
                    instance: instance,
                    chatProtocol: AgentChatWire.version
                )
                return ChatMutationReceipt(
                    acceptedMessageID: response.acceptedMessageID,
                    acceptedMessageFailed: response.acceptedMessageFailed == true,
                    acceptedMessageStatus: response.acceptedMessageStatus,
                    snapshot: response.snapshot.map { ChatPageSnapshot.from(orbie: $0, requested: conversationID) }
                )
            },
            stageAttachments: { files, instance, creationID in
                negotiation.resetIfNeeded(generation: endpoint.generation)
                guard negotiation.supports(.writeControls) else {
                    throw AgentWorkflowError("Attachments require an updated Host connection.")
                }
                let response = try await endpoint.request(
                    .chat(conversationID: conversationID, .stageAttachments(files)),
                    hostID: instance.hostID,
                    creationID: creationID,
                    instance: instance,
                    chatProtocol: AgentChatWire.version
                )
                guard let paths = response.attachmentPaths, paths.count == files.count else {
                    throw AgentWorkflowError("The Host did not confirm the attachments.")
                }
                return paths
            },
            insertCommand: nil,
            sendNavigation: nil,
            models: { request, instance, hostID, creationID in
                let response: OrbieChatResponse = if negotiation.supports(.writeControls) {
                    try await endpoint.request(
                        .chat(conversationID: conversationID, .models(refresh: request.refresh, selection: request.selection, expectedSelection: request.expectedSelection, runtimeID: request.runtimeID)),
                        hostID: hostID,
                        creationID: creationID,
                        instance: instance,
                        chatProtocol: AgentChatWire.version,
                        expectedModelConversationID: request.expectedConversationID
                    )
                } else {
                    try await endpoint.request(
                        .models(conversationID: conversationID, refresh: request.refresh, selection: request.selection, expectedSelection: request.expectedSelection, runtimeID: request.runtimeID),
                        hostID: hostID,
                        creationID: creationID,
                        instance: instance,
                        expectedModelConversationID: request.expectedConversationID
                    )
                }
                guard let models = response.models else {
                    throw AgentWorkflowError("The Host returned no model controls.")
                }
                return models
            },
            onSnapshotAdopted: onSnapshotAdopted,
            onConversationRedirect: onConversationRedirect
        )
    }
}

package extension AgentChatSnapshot {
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
