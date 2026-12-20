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

    public init(
        _ operation: Operation, expectedHostID: UUID? = nil, expectedCreationID: UUID? = nil,
        expectedInstance: AgentWorkflowInstance? = nil, expectedBotRevision: Int? = nil, version: Int = OrbieChatWire.version
    ) {
        self.operation = operation
        self.expectedHostID = expectedHostID
        self.expectedCreationID = expectedCreationID
        self.expectedInstance = expectedInstance
        self.expectedBotRevision = expectedBotRevision
        self.version = version
    }

    public var commandType: CommandType {
        .manageOrbieChat(self)
    }

    public var maximumEncodedBytes: Int {
        OrbieChatWire.maximumRequestBytes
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

    public init(id: String, title: String) {
        self.id = id
        self.title = title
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
    public var canRestore = false
    public var tabClosed = false
    public var hasUnstartedRequest = false
    public var messages: [RichChatMessage] = []
    public var olderPageEndID: UUID?
    public var newerPageStartID: UUID?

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
    public var nextRun: Date?
    public var scheduleIssue: String?
    public var acceptedMessageID: UUID?
    public var acceptedMessageFailed: Bool?
    public var createdConversationID: String?

    public init(hostID: UUID, snapshot: OrbieChatSnapshot? = nil) {
        self.version = OrbieChatWire.version
        self.hostID = hostID
        self.snapshot = snapshot
    }
}
