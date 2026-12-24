import Foundation

/// Display-only. A record or offset from this interface is never evidence of
/// submission, completion, or a safe handoff context.
public protocol AgentChatHistoryProviding: AgentContextExporting {
    func chatSource(sessionID: String, invocation: AgentResumeInvocation?) async throws -> AgentChatSource
}

/// Lightweight native conversation preview and non-empty check used when archiving
/// a tab whose plugin does not expose a full `AgentChatHistoryProviding` transcript.
public struct AgentArchivePreview: Equatable, Sendable {
    public let hasUserMessage: Bool
    public let firstPrompt: String?
    public let lastReply: String?

    public init(hasUserMessage: Bool, firstPrompt: String?, lastReply: String?) {
        self.hasUserMessage = hasUserMessage
        self.firstPrompt = firstPrompt
        self.lastReply = lastReply
    }
}

public protocol AgentArchivePreviewProviding: PluginCore {
    func archivePreview(sessionID: String, invocation: AgentResumeInvocation?) async throws -> AgentArchivePreview?
}

public struct AgentChatSource: Sendable {
    public let path: String
    public let root: String
    /// Bump when this plugin changes the meaning of persisted chat records.
    public let projectionVersion: Int
    public let fullPath: String?
    public let validateHeader: (@Sendable (Data) throws -> Void)?
    public let project: @Sendable (Data) throws -> AgentChatRecord?

    public init(
        path: String,
        root: String,
        projectionVersion: Int = 1,
        fullPath: String? = nil,
        validateHeader: (@Sendable (Data) throws -> Void)? = nil,
        project: @escaping @Sendable (Data) throws -> AgentChatRecord?
    ) {
        self.path = path
        self.root = root
        self.projectionVersion = projectionVersion
        self.fullPath = fullPath
        self.validateHeader = validateHeader
        self.project = project
    }
}

/// Only public text and structural information cross the plugin boundary.
/// A nil projection skips a record. A barrier prevents accidentally joining
/// subsequent output to an unrelated input.
public struct AgentChatRecord: Codable, Sendable {
    public enum Part: Codable, Sendable {
        case reply(String)
        case issue(String)
        case compacted
        case activity(id: String, text: String)
        case call(id: String?, name: String, command: String?, path: String?)
        case result(id: String?, name: String?, exit: Int?, text: String?)
    }

    public struct Link: Codable, Sendable {
        public let id: String
        public let parent: String?
        public let leaf: Bool

        public init(id: String, parent: String?, leaf: Bool) {
            self.id = id
            self.parent = parent
            self.leaf = leaf
        }
    }

    public var input: String?
    public var inputDate: Date?
    public var nativeID: String?
    public var turnID: String?
    public var parts: [Part]
    public var rollback: Int?
    public var barrier: Bool
    public var link: Link?
    public var stepKey: String?
    public var truncated: Bool
    public var startsBatch: Bool

    public init(
        input: String? = nil,
        inputDate: Date? = nil,
        nativeID: String? = nil,
        turnID: String? = nil,
        parts: [Part] = [],
        rollback: Int? = nil,
        barrier: Bool = false,
        link: Link? = nil,
        stepKey: String? = nil,
        truncated: Bool = false,
        startsBatch: Bool = false
    ) {
        self.input = input
        self.inputDate = inputDate
        self.nativeID = nativeID
        self.turnID = turnID
        self.parts = parts
        self.rollback = rollback
        self.barrier = barrier
        self.link = link
        self.stepKey = stepKey
        self.truncated = truncated
        self.startsBatch = startsBatch
    }
}

public enum AgentChatSourceError: LocalizedError {
    case identity
    case malformed

    public var errorDescription: String? {
        switch self {
        case .identity: "The native conversation changed. Return to the latest messages."
        case .malformed: "Part of the native transcript could not be read."
        }
    }
}
