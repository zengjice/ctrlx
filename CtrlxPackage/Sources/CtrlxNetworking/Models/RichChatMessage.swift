import Foundation

public struct RichChatMessage: Codable, Equatable, Identifiable, Sendable {
    public struct Recovery: Codable, Equatable, Sendable {
        public enum Phase: String, Codable, Sendable {
            case restarting
            case resending
            case completed
            case failed
            case interrupted
        }

        public let retryMessageID: UUID
        public var phase: Phase
        public var detail: String?

        public init(retryMessageID: UUID, phase: Phase, detail: String? = nil) {
            self.retryMessageID = retryMessageID
            self.phase = phase
            self.detail = detail
        }
    }

    /// Display ownership only; command authorization still uses the original instance.
    public struct Source: Codable, Equatable, Sendable {
        public let agentID: AgentID
        public let pluginID: String
        public let conversationID: String
        public let runtimeID: String

        public init(_ instance: AgentWorkflowInstance) {
            self.agentID = instance.agentID
            self.pluginID = instance.pluginID
            self.conversationID = instance.conversationID
            self.runtimeID = instance.processRuntimeID
        }

        public func matches(_ other: Self) -> Bool {
            guard agentID == other.agentID, pluginID == other.pluginID, conversationID == other.conversationID else { return false }
            return !conversationID.isEmpty || runtimeID == other.runtimeID
        }
    }

    public struct Action: Codable, Equatable, Sendable {
        public let id: String
        public let title: String

        public init(id: String, title: String) {
            self.id = id
            self.title = title
        }
    }

    public struct Reference: Codable, Equatable, Sendable {
        public enum PreviewKind: String, Codable, Sendable {
            case image
            case html
        }

        public let target: String
        public let path: String
        public let previewKind: PreviewKind?

        init(target: String, path: String) {
            self.target = target
            self.path = path
            if target.removingPercentEncoding?.hasSuffix("/") == true {
                self.previewKind = nil
            } else {
                switch (path as NSString).pathExtension.lowercased() {
                case "png",
                     "jpg",
                     "jpeg",
                     "gif",
                     "heic",
                     "webp",
                     "tiff",
                     "bmp",
                     "svg": self.previewKind = .image
                case "html",
                     "htm": self.previewKind = .html
                default: self.previewKind = nil
                }
            }
        }
    }

    public let id: UUID
    public let text: String
    public let answer: String?
    /// UTF-16 starts of subsequent native replies in the complete answer, after each double newline.
    public let answerSegmentStarts: [Int]?
    public let activity: [String]
    /// Stable IDs aligned with activity; absent on older peers.
    public let activityIDs: [String]?
    public let source: Source?
    public let completionTurn: PluginWorkflowTurn?
    public let pending: Bool
    public let issue: String?
    public let actions: [Action]
    public let references: [Reference]
    public let recovery: Recovery?
    public let delegationReports: [String]?
    /// Host-authoritative flag indicating the underlying saved message has a verified
    /// successful reply even if its preview `answer` was omitted due to size limits;
    /// `nil` on older Hosts that do not publish this field (R61).
    public let isVerifiedBotReply: Bool?

    public init(id: UUID, text: String, answer: String?, answerSegmentStarts: [Int]? = nil, activity: [String] = [], pending: Bool = false, issue: String? = nil, actions: [Action] = [], activityIDs: [String]? = nil, source: Source? = nil, completionTurn: PluginWorkflowTurn? = nil, recovery: Recovery? = nil, delegationReports: [String]? = nil, isVerifiedBotReply: Bool? = nil) {
        self.id = id
        self.text = text
        self.answer = answer
        self.answerSegmentStarts = answerSegmentStarts
        self.activity = activity
        self.activityIDs = activityIDs
        self.source = source
        self.completionTurn = completionTurn
        self.pending = pending
        self.issue = issue
        self.actions = actions
        self.references = Self.references(in: answer ?? "")
        self.recovery = recovery
        self.delegationReports = delegationReports
        self.isVerifiedBotReply = isVerifiedBotReply
    }

    /// Register validated targets; Marked decides which occurrences are links or examples.
    static func references(in text: String) -> [Reference] {
        var result: [Reference] = []
        var registered: Set<String> = []
        let separators = CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "<>()[]\"'`\\"))
        var cursor = text.startIndex
        while let start = text.range(of: "repo:", range: cursor..<text.endIndex) {
            cursor = start.upperBound
            let wrapper = start.lowerBound > text.startIndex ? text.index(before: start.lowerBound) : nil
            let limit = text.index(start.lowerBound, offsetBy: RepositoryFileLink.maximumLength, limitedBy: text.endIndex) ?? text.endIndex
            let delimiter = text.rangeOfCharacter(from: separators, range: start.upperBound..<limit)?.lowerBound
            guard let end = delimiter ?? (limit == text.endIndex ? limit : nil) else { continue }
            if let wrapper, text[wrapper] == "<", end == text.endIndex || text[end] != ">" {
                continue
            }
            let target = String(text[start.lowerBound..<end])
            guard let path = RepositoryFileLink.path(linkTarget: target), registered.insert(target).inserted else { continue }
            result.append(.init(target: target, path: path))
            cursor = end
        }
        return result
    }
}
