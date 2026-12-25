import Foundation

public enum OrbieChatWire {
    public static let engineIDs: Set = ["codex", "claude-code", "traex", "antigravity"]
    public static let version = 1
    public static let maximumInputBytes = 32_000
    public static let maximumRequestBytes = 256 * 1_024
    public static let maximumResponseFrameBytes = RelayPayloadLimits.maxWebSocketFrameBytes
    public static let maximumAnswerBytes = 512 * 1_024
    public static let pageSize = 3
    public static let mainConversation = "orbie"
}

public enum OrbieChatHistorySource: String, Codable, Equatable, Hashable, Sendable {
    case native
    case saved
}

/// Extensible capability token so newer Hosts do not break older Viewers.
public struct OrbieChatCapability: RawRepresentable, Codable, Equatable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let readOnlyHistory = Self(rawValue: "readOnlyHistory")
    public static let writeControls = Self(rawValue: "writeControls")
    public static let roleFollowUp = Self(rawValue: "roleFollowUp")
    public static let stagedAttachmentPreview = Self(rawValue: "stagedAttachmentPreview")
}

public struct OrbieChatTarget: Codable, Equatable, Sendable {
    public let agentID: AgentID
    public let conversationID: String

    public init(agentID: AgentID, conversationID: String) {
        self.agentID = agentID
        self.conversationID = conversationID
    }
}

public struct ManageOrbieChat: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public enum Operation: Codable, Equatable, Sendable {
        case snapshot(conversationID: String, endingAt: UUID?)
        case snapshotForward(conversationID: String, startingAt: UUID)
        case send(conversationID: String, id: UUID, text: String)
        case receipt(conversationID: String, id: UUID)
        case stop(conversationID: String, messageID: UUID)
        case orbiterDirectory(offset: Int)
        case orbiterSettings(id: String)
        case orbiterDraft(conversationID: String, messageID: UUID)
        case changeBotState(id: String, revision: Int, state: OrbiterBot.State)
        case clearBotBaseline(id: String, revision: Int, expectedBaselineMessageID: UUID)
        case runBotNow(id: String, revision: Int, messageID: UUID)
        case saveBot(OrbiterBot)
        case prepareBot(id: String, revision: Int)
        case dismissOrbiterSuggestion(messageID: UUID)
        case setEnabled(Bool)
        case create(pluginID: String, providerID: String?)
        case createOrbiter(OrbieChatOrbiterDraft, pluginID: String, providerID: String?, forkSource: AgentWorkflowInstance?)
        case associate(AgentWorkflowInstance)
        case restore(conversationID: String)
        case reset
        case clearUnstarted
        case fileSource(conversationID: String, messageID: UUID)
        case attachments(conversationID: String, messageID: UUID)
        case report(conversationID: String, messageID: UUID)
        case models(conversationID: String, refresh: Bool, selection: AgentModelSelection?, expectedSelection: AgentModelSelection?, runtimeID: String?)
        case chat(conversationID: String, ManageAgentChat.Operation)

        public var isMutation: Bool {
            switch self {
            case .orbiterDirectory,
                 .orbiterSettings,
                 .orbiterDraft,
                 .snapshot,
                 .snapshotForward,
                 .receipt,
                 .fileSource,
                 .attachments,
                 .report: false
            case let .models(_, _, selection, _, _): selection != nil
            case let .chat(_, operation): operation.isMutation
            default: true
            }
        }
    }

    public let version: Int
    public let expectedHostID: UUID?
    public let expectedCreationID: UUID?
    public let expectedInstance: AgentWorkflowInstance?
    public let expectedBotRevision: Int?
    public let operation: Operation
    /// Additive opt-in fields for negotiated Agent Chat parity. Older Hosts ignore them.
    public let chatProtocol: Int?
    public let controlsOnly: Bool?
    public let observesHistory: Bool?
    public let knownHistoryPage: UUID?
    public let historySource: OrbieChatHistorySource?
    public let supportsFollowUpParent: Bool?
    public let expectedParentMessageID: UUID?
    /// Verified native conversation ID captured from the model snapshot when
    /// issuing model writes (distinct from the Orbie role `conversationID`).
    public let expectedModelConversationID: String?

    public init(
        _ operation: Operation,
        expectedHostID: UUID? = nil,
        expectedCreationID: UUID? = nil,
        expectedInstance: AgentWorkflowInstance? = nil,
        expectedBotRevision: Int? = nil,
        version: Int = OrbieChatWire.version,
        chatProtocol: Int? = nil,
        controlsOnly: Bool? = nil,
        observesHistory: Bool? = nil,
        knownHistoryPage: UUID? = nil,
        historySource: OrbieChatHistorySource? = nil,
        supportsFollowUpParent: Bool? = nil,
        expectedParentMessageID: UUID? = nil,
        expectedModelConversationID: String? = nil
    ) {
        self.operation = operation
        self.expectedHostID = expectedHostID
        self.expectedCreationID = expectedCreationID
        self.expectedInstance = expectedInstance
        self.expectedBotRevision = expectedBotRevision
        self.version = version
        self.chatProtocol = chatProtocol
        self.controlsOnly = controlsOnly
        self.observesHistory = observesHistory
        self.knownHistoryPage = knownHistoryPage
        self.historySource = historySource
        self.supportsFollowUpParent = supportsFollowUpParent
        self.expectedParentMessageID = expectedParentMessageID
        self.expectedModelConversationID = expectedModelConversationID?.isEmpty == false ? expectedModelConversationID : nil
    }

    public var commandType: CommandType {
        .manageOrbieChat(self)
    }

    public var maximumEncodedBytes: Int {
        if case .chat(_, .stageAttachments) = operation {
            return 768 * 1_024
        }
        return OrbieChatWire.maximumRequestBytes
    }
}

public struct OrbieChatOrbiterDraft: Codable, Equatable, Sendable {
    public var id = UUID()
    public var title = ""
    public var goal = ""
    public var source = ""
    public var materials = ""
    public var directory = "~/"

    public init() { }

    public var text: String {
        [goal, source, materials].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

public struct OrbieChatConversation: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public var state: OrbiterBot.State?
    public var icon: String?

    public var isDisabled: Bool {
        state == .disabled
    }

    public init(id: String, title: String, state: OrbiterBot.State? = nil, icon: String? = nil) {
        self.id = id
        self.title = title
        self.state = state
        self.icon = icon
    }
}

public struct OrbieChatSnapshot: Codable, Equatable, Sendable {
    public let hostID: UUID
    public var conversationID = OrbieChatWire.mainConversation
    public var redirectedFrom: String?
    public var previousConversationIDs: [String]?
    public var title = "Orbie"
    public var conversations: [OrbieChatConversation] = []
    /// Presence advertises support for user-confirmed Bot operations.
    public var botVersion: Int?
    public var botRevision: Int?
    public var enabled = false
    public var hasCreation = false
    public var creationID: UUID?
    public var instance: AgentWorkflowInstance?
    public var replyInstance: AgentWorkflowInstance?
    public var binding: AgentWorkflowInstance?
    public var directory = ""
    public var availability: String?
    public var issue: String?
    public var status = "Loading…"
    public var isBusy = false
    /// True when the active verified target supports native next-turn model switching while working.
    public var supportsWorkingModelSwitch: Bool?
    public var canRestore = false
    public var tabClosed = false
    public var hasUnstartedRequest = false
    public var messages: [RichChatMessage] = []
    public var olderPageEndID: UUID?
    public var newerPageStartID: UUID?
    /// Negotiated shared chat metadata. Native pages populate only `chat.messages`;
    /// saved pages populate only outer `messages`, `textReferences` and ledger cursors.
    public var sharedChatVersion: Int?
    public var capabilities: [OrbieChatCapability]?
    public var historySource: OrbieChatHistorySource?
    public var historyRevision: UUID?
    public var chat: AgentChatSnapshot?
    public var textReferences: [AgentChatTextReference]?
    public var historyIssue: String?
    public var pendingMessage: AgentChatPendingMessage?
    public var initialDraft: String?
    public var fixedInitialMessageID: UUID?

    public func supports(_ capability: OrbieChatCapability) -> Bool {
        sharedChatVersion == AgentChatWire.version && capabilities?.contains(capability) == true
    }

    public init(hostID: UUID) {
        self.hostID = hostID
    }
}

public struct OrbieChatFileSource: Codable, Equatable, Sendable {
    public let messageID: UUID
    public let context: RepositoryFileContext
    public let instance: AgentWorkflowInstance

    public init(messageID: UUID, context: RepositoryFileContext, instance: AgentWorkflowInstance) {
        self.messageID = messageID
        self.context = context
        self.instance = instance
    }
}

public struct OrbieChatAttachment: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let path: String

    public init(id: UUID, name: String, path: String) {
        self.id = id
        self.name = name
        self.path = path
    }
}

public struct OrbieChatResponse: Codable, Equatable, Sendable {
    public let version: Int
    public let hostID: UUID
    public var snapshot: OrbieChatSnapshot?
    public var fileSource: OrbieChatFileSource?
    public var attachments: [OrbieChatAttachment]?
    public var report: String?
    public var models: AgentModelSnapshot?
    public var directory: OrbiterDirectory?
    public var bot: OrbiterBot?
    public var baseline: String?
    public var baselineMessageID: UUID?
    public var nextRun: Date?
    public var scheduleIssue: String?
    public var acceptedMessageID: UUID?
    public var acceptedMessageFailed: Bool?
    public var acceptedMessageStatus: AgentWorkflowInvocationStatus?
    public var createdConversationID: String?
    public var text: AgentChatTextPage?
    public var attachmentPaths: [String]?
    public var stagedAttachmentData: Data?

    public init(hostID: UUID, snapshot: OrbieChatSnapshot? = nil) {
        self.version = OrbieChatWire.version
        self.hostID = hostID
        self.snapshot = snapshot
    }
}
