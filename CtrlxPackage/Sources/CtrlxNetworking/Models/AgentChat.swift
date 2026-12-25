import Foundation

public enum AgentChatWire {
    public static let version = 2
    public static let engineIDs: Set = ["codex", "traex", "claude-code", "antigravity"]
    public static let maximumInputBytes = OrbieChatWire.maximumInputBytes
    public static let maximumRequestBytes = 256 * 1_024
    public static let pageSize = 12
    public static let previewBytes = 4_096
    public static let textChunkBytes = 8_192
}

/// Pane identity locates the terminal; conversation identity prevents a reused
/// pane from silently showing or writing another Agent conversation.
public struct AgentChatTarget: Codable, Equatable, Sendable {
    public let workspacePane: WorkspacePaneIdentity
    public let pluginID: String
    public let conversationID: String?

    public init(workspacePane: WorkspacePaneIdentity, pluginID: String, conversationID: String?) {
        self.workspacePane = workspacePane
        self.pluginID = pluginID
        self.conversationID = conversationID?.isEmpty == false ? conversationID : nil
    }
}

public enum AgentChatTextPart: String, Codable, Sendable {
    case input
    case answer
    case activity
    case issue
}

public struct AgentChatTextReference: Codable, Equatable, Sendable {
    public let messageID: UUID
    public let part: AgentChatTextPart
    public let byteCount: Int
    public let sha256: String
    public let activityID: String?

    public init(messageID: UUID, part: AgentChatTextPart, byteCount: Int, sha256: String, activityID: String? = nil) {
        self.messageID = messageID
        self.part = part
        self.byteCount = byteCount
        self.sha256 = sha256
        self.activityID = activityID
    }
}

/// A saved delivery that reserves this pane, possibly from a replaced process.
/// It is separate from the current conversation's history and file context.
public struct AgentChatPendingMessage: Codable, Equatable, Sendable {
    public let id: UUID
    public let instance: AgentWorkflowInstance

    public init(id: UUID, instance: AgentWorkflowInstance) {
        self.id = id
        self.instance = instance
    }
}

/// The Host's observed navigation source, quoted unchanged by the clicking Viewer.
public enum AgentChatNavigationSelection: Codable, Equatable, Sendable {
    case native(serverPID: Int32, runtimeID: String, conversationID: String?)
    case writer(String)
    case terminal
}

public struct ManageAgentChat: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public enum Operation: Codable, Equatable, Sendable {
        case snapshot(endingBefore: UUID?)
        case send(id: UUID, text: String)
        case receipt(UUID)
        case stopWaiting(AgentChatPendingMessage)
        case respond(requestID: String, response: AgentResponse)
        case interrupt
        case stageAttachments([DroppedFile])
        case stagedAttachment(messageID: UUID, path: String)
        case insertCommand(String)
        case navigate(TmuxKey)
        case text(AgentChatTextReference, offset: Int)
        case models(refresh: Bool, selection: AgentModelSelection?, expectedSelection: AgentModelSelection?, runtimeID: String?)

        public var isMutation: Bool {
            switch self {
            case .send,
                 .stopWaiting,
                 .respond,
                 .interrupt,
                 .stageAttachments,
                 .insertCommand,
                 .navigate: true
            case let .models(_, selection, _, _): selection != nil
            default: false
            }
        }
    }

    public let version: Int
    public let target: AgentChatTarget
    public let expectedHostID: UUID?
    public let expectedInstance: AgentWorkflowInstance?
    /// Verified native conversation ID captured from the model snapshot when
    /// issuing `.models` writes; kept separate from `expectedInstance`.
    public let expectedModelConversationID: String?
    public let operation: Operation
    /// Additive: old Hosts ignore this hint and return a normal snapshot.
    public let controlsOnly: Bool?
    public let observesHistory: Bool?
    /// Opt-in hints. A v2 peer that ignores them still returns a complete page.
    public let knownHistoryPage: UUID?
    public let measureOpen: Bool?
    public let expectedNavigationSelection: AgentChatNavigationSelection?
    public let supportsFollowUpParent: Bool?
    public let expectedParentMessageID: UUID?

    public init(
        _ operation: Operation,
        target: AgentChatTarget,
        expectedHostID: UUID? = nil,
        expectedInstance: AgentWorkflowInstance? = nil,
        expectedModelConversationID: String? = nil,
        version: Int = AgentChatWire.version,
        controlsOnly: Bool? = nil,
        observesHistory: Bool? = nil,
        knownHistoryPage: UUID? = nil,
        measureOpen: Bool? = nil,
        expectedNavigationSelection: AgentChatNavigationSelection? = nil,
        supportsFollowUpParent: Bool? = nil,
        expectedParentMessageID: UUID? = nil
    ) {
        self.version = version
        self.target = target
        self.expectedHostID = expectedHostID
        self.expectedInstance = expectedInstance
        self.expectedModelConversationID = expectedModelConversationID?.isEmpty == false ? expectedModelConversationID : nil
        self.operation = operation
        self.controlsOnly = controlsOnly
        self.observesHistory = observesHistory
        self.knownHistoryPage = knownHistoryPage
        self.measureOpen = measureOpen
        self.expectedNavigationSelection = expectedNavigationSelection
        self.supportsFollowUpParent = supportsFollowUpParent
        self.expectedParentMessageID = expectedParentMessageID
    }

    public var commandType: CommandType {
        .manageAgentChat(self)
    }

    public var maximumEncodedBytes: Int {
        if case .stageAttachments = operation {
            return 768 * 1_024
        }
        return AgentChatWire.maximumRequestBytes
    }
}

public struct AgentChatSnapshot: Codable, Equatable, Sendable {
    public let hostID: UUID
    public let instance: AgentWorkflowInstance
    public var messages: [RichChatMessage] = []
    public var textReferences: [AgentChatTextReference] = []
    public var olderPageBeforeID: UUID?
    public var historyIssue: String?
    public var historySyncing: Bool?
    public var historyRevision: UUID?
    public var historyGeneration: UUID?
    public var historyInvalidated: Bool?
    public var historyPageID: UUID?
    public var historyUnchanged: Bool?
    /// Advertises bound navigation and its current eligibility; absent on older Hosts.
    public var canNavigate: Bool?
    public var navigationSelection: AgentChatNavigationSelection?
    /// Only explicitly supported Hosts can accept native input during a running turn.
    public var canSendWhileBusy: Bool?
    /// True when the active verified target supports native next-turn model switching while working.
    public var supportsWorkingModelSwitch: Bool?
    /// True when the Host supports read-only preview reads of staged temporary chat images.
    public var supportsStagedAttachmentPreview: Bool?
    /// Required parent message ID when following up on a running role turn.
    public var followUpParentID: UUID?
    public var inputIssue: String?
    public var pendingMessage: AgentChatPendingMessage?
    public var workflowID: UUID?
    public var form: AgentChatForm?
    public var pendingQuestionCount: Int?
    public var questionForms: [AgentChatForm]?
    public var fileContext: RepositoryFileContext?

    /// An unchanged reply still carries current form, input and delivery state.
    public mutating func restoreHistory(from previous: Self?) throws {
        guard historyUnchanged == true else { return }
        guard
            let previous, let historyPageID, historyPageID == previous.historyPageID,
            previous.historyUnchanged != true, previous.historyGeneration == historyGeneration,
            previous.historyRevision == historyRevision, previous.hostID == hostID,
            previous.instance.matchesBinding(instance), previous.instance.workingDirectory == instance.workingDirectory,
            historyInvalidated != true, messages.isEmpty, textReferences.isEmpty else {
            throw AgentWorkflowError("The saved chat page changed. Refresh the conversation.")
        }
        messages = previous.messages
        textReferences = previous.textReferences
        olderPageBeforeID = previous.olderPageBeforeID
        historyUnchanged = nil
    }

    /// Only carry display data forward. Permission and pending state must come
    /// from the new response, even if the previous page is still on screen.
    public mutating func preserveHistoryIfNeeded(from previous: Self) {
        guard
            historyInvalidated != true, historyIssue != nil || historySyncing == true || !messages.isEmpty,
            messages.allSatisfy({ $0.pending }), previous.hostID == hostID,
            previous.instance.matchesBinding(instance), previous.instance.workingDirectory == instance.workingDirectory,
            historyGeneration == nil || previous.historyGeneration == historyGeneration else { return }
        let current = messages
        let ids = Set(current.map(\.id))
        guard previous.messages.contains(where: { !ids.contains($0.id) }) else { return }
        historyPageID = nil
        let combined = previous.messages.filter { !ids.contains($0.id) } + current
        messages = Array(combined.suffix(AgentChatWire.pageSize))
        if historyIssue == nil, messages.count > current.count {
            historySyncing = true
        }
        let retained = Set(messages.map(\.id))
        textReferences += previous.textReferences.filter { retained.contains($0.messageID) && !ids.contains($0.messageID) }
        olderPageBeforeID = combined.count > messages.count ? messages.first?.id : previous.olderPageBeforeID
        historyGeneration = previous.historyGeneration
    }

    public init(hostID: UUID, instance: AgentWorkflowInstance) {
        self.hostID = hostID
        self.instance = instance
    }
}

public struct AgentChatForm: Codable, Equatable, Sendable {
    public let requestID: String
    public let request: AgentResponseRequest

    public static func accepts(_ response: AgentResponse, for request: AgentResponseRequest) -> Bool {
        switch (request, response) {
        case (.askUserQuestion, .askUserQuestion),
             (.permission, .permission),
             (.approvePlan, .approvePlan): true
        default: false
        }
    }

    public init(requestID: String, request: AgentResponseRequest) {
        self.requestID = requestID
        self.request = request
    }
}

public struct AgentChatTextPage: Codable, Equatable, Sendable {
    public let reference: AgentChatTextReference
    public let offset: Int
    public let text: String
    public let nextOffset: Int?

    public init(reference: AgentChatTextReference, offset: Int, text: String, nextOffset: Int?) {
        self.reference = reference
        self.offset = offset
        self.text = text
        self.nextOffset = nextOffset
    }
}

/// Durations on the Host clock. No absolute times, identifiers or message contents.
public struct AgentChatHostTiming: Codable, Equatable, Sendable {
    public let identifyMS: Int
    public let historyMS: Int
    public let totalMS: Int

    public init(identifyMS: Int, historyMS: Int, totalMS: Int) {
        self.identifyMS = identifyMS
        self.historyMS = historyMS
        self.totalMS = totalMS
    }

    public static func milliseconds(_ duration: Duration) -> Int {
        let value = duration.components
        return Int(value.seconds) * 1_000 + Int(value.attoseconds / 1_000_000_000_000_000)
    }
}

public struct AgentChatResponse: Codable, Equatable, Sendable {
    public var openTiming: AgentChatHostTiming?
    public let version: Int
    public let hostID: UUID
    public var snapshot: AgentChatSnapshot?
    public var text: AgentChatTextPage?
    public var acceptedMessageID: UUID?
    public var acceptedMessageFailed: Bool?
    public var acceptedMessageStatus: AgentWorkflowInvocationStatus?
    public var models: AgentModelSnapshot?
    public var attachmentPaths: [String]?
    public var stagedAttachmentData: Data?

    public init(hostID: UUID) {
        self.version = AgentChatWire.version
        self.hostID = hostID
    }
}
