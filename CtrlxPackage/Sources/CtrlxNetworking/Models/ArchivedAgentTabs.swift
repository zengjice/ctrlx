import Foundation

/// Non-sensitive summary of an archived coding-agent tab, safe to send over Relay.
/// Host-private resume descriptors (`AgentResumeDescriptor`) are never serialized here.
public struct ArchivedAgentTabSummary: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let roomID: UUID
    public var roomName: String
    public let pluginID: String
    public let providerID: String?
    public let sessionID: String
    public var title: String
    public let projectPath: String
    public var gitBranch: String?
    public var firstPromptPreview: String?
    public var lastReplyPreview: String?
    public var note: String?
    public var forkedFromTitle: String?
    public var forkedFromSessionID: String?
    public var isPinned: Bool
    public var archivedAt: Date
    public var lastActiveAt: Date
    public var canResume: Bool
    public var canFork: Bool

    public init(
        id: UUID,
        roomID: UUID,
        roomName: String,
        pluginID: String,
        providerID: String? = nil,
        sessionID: String,
        title: String,
        projectPath: String,
        gitBranch: String? = nil,
        firstPromptPreview: String? = nil,
        lastReplyPreview: String? = nil,
        note: String? = nil,
        forkedFromTitle: String? = nil,
        forkedFromSessionID: String? = nil,
        isPinned: Bool = false,
        archivedAt: Date,
        lastActiveAt: Date,
        canResume: Bool = true,
        canFork: Bool = true
    ) {
        self.id = id
        self.roomID = roomID
        self.roomName = ArchivedAgentsWire.bounded(roomName, limit: ArchivedAgentsWire.maxTitleChars)
        self.pluginID = pluginID
        self.providerID = providerID
        self.sessionID = sessionID
        self.title = ArchivedAgentsWire.bounded(title, limit: ArchivedAgentsWire.maxTitleChars)
        self.projectPath = projectPath
        self.gitBranch = gitBranch.flatMap { ArchivedAgentsWire.normalizedOptional($0, limit: ArchivedAgentsWire.maxTitleChars) }
        self.firstPromptPreview = firstPromptPreview.flatMap { ArchivedAgentsWire.normalizedOptional($0, limit: ArchivedAgentsWire.maxFirstPromptChars) }
        self.lastReplyPreview = lastReplyPreview.flatMap { ArchivedAgentsWire.normalizedOptional($0, limit: ArchivedAgentsWire.maxLastReplyChars) }
        self.note = note.flatMap { ArchivedAgentsWire.normalizedOptional($0, limit: ArchivedAgentsWire.maxNoteChars) }
        self.forkedFromTitle = forkedFromTitle.flatMap { ArchivedAgentsWire.normalizedOptional($0, limit: ArchivedAgentsWire.maxTitleChars) }
        self.forkedFromSessionID = forkedFromSessionID.flatMap { $0.isEmpty ? nil : $0 }
        self.isPinned = isPinned
        self.archivedAt = archivedAt
        self.lastActiveAt = lastActiveAt
        self.canResume = canResume
        self.canFork = canFork
    }

    /// Last directory component of `projectPath` for compact display.
    public var projectFolderName: String {
        let name = URL(fileURLWithPath: projectPath).lastPathComponent
        return name.isEmpty ? projectPath : name
    }

    /// Multi-word case-insensitive AND match across displayable metadata and previews.
    public func matches(query: String) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let fields: [String] = [
            title,
            roomName,
            pluginID,
            providerID,
            gitBranch,
            projectPath,
            note,
            firstPromptPreview,
            lastReplyPreview,
            forkedFromTitle,
        ].compactMap { $0 }
        return words.allSatisfy { word in
            let token = String(word)
            return fields.contains { $0.localizedStandardContains(token) }
        }
    }
}

public struct ArchivedAgentsPage: Codable, Equatable, Sendable {
    public let revision: UUID
    public let entries: [ArchivedAgentTabSummary]
    public let offset: Int
    public let totalCount: Int
    public let hasMore: Bool

    public init(
        revision: UUID,
        entries: [ArchivedAgentTabSummary],
        offset: Int,
        totalCount: Int,
        hasMore: Bool
    ) {
        self.revision = revision
        self.entries = entries
        self.offset = offset
        self.totalCount = totalCount
        self.hasMore = hasMore
    }
}

public struct ArchivedAgentLaunchResult: Codable, Equatable, Sendable {
    public let roomID: UUID
    public let roomName: String
    public let windowID: String
    public let paneID: String
    public let alreadyRunning: Bool
    public let restoredHiddenRoom: Bool

    public init(
        roomID: UUID,
        roomName: String,
        windowID: String,
        paneID: String,
        alreadyRunning: Bool = false,
        restoredHiddenRoom: Bool = false
    ) {
        self.roomID = roomID
        self.roomName = roomName
        self.windowID = windowID
        self.paneID = paneID
        self.alreadyRunning = alreadyRunning
        self.restoredHiddenRoom = restoredHiddenRoom
    }
}

public struct ManageArchivedAgents: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public enum Operation: Codable, Equatable, Sendable {
        case list(roomID: UUID, offset: Int, limit: Int)
        case search(query: String, limit: Int)
        case setPinned(roomID: UUID, id: UUID, pinned: Bool)
        case setNote(roomID: UUID, id: UUID, note: String?)
        case delete(roomID: UUID, id: UUID)
        case resume(roomID: UUID, id: UUID, requestID: UUID)
        case fork(roomID: UUID, id: UUID, requestID: UUID)

        public var isMutation: Bool {
            switch self {
            case .list,
                 .search:
                false
            case .setPinned,
                 .setNote,
                 .delete,
                 .resume,
                 .fork:
                true
            }
        }
    }

    public let operation: Operation

    public init(operation: Operation) {
        self.operation = operation
    }

    public var commandType: CommandType {
        .manageArchivedAgents(self)
    }
}

public enum ArchivedAgentsReply: Codable, Equatable, Sendable {
    case page(ArchivedAgentsPage)
    case searchResults(revision: UUID, entries: [ArchivedAgentTabSummary])
    case updated(revision: UUID, entry: ArchivedAgentTabSummary?)
    case launched(ArchivedAgentLaunchResult)
}

public enum ArchivedAgentsWire {
    public static let maxTitleChars = 200
    public static let maxFirstPromptChars = 300
    public static let maxLastReplyChars = 600
    public static let maxNoteChars = 500
    public static let maxSearchQueryChars = 200
    public static let maxUnpinnedPerRoom = 100
    public static let defaultPageLimit = 40
    public static let maxPageLimit = 50
    public static let maxSearchLimit = 50
    public static let maximumMessageBytes = 448 * 1_024

    public static func isSkippableArchiveCloseError(message: String) -> Bool {
        message.contains("Could not save archived Agent tab")
            || message.contains("Saved archived Agent tabs")
            || message.contains("Could not verify conversation history before closing")
            || message.contains("Archiving timed out before closing")
    }

    public static func bounded(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit))
    }

    public static func normalizedOptional(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit))
    }

    public static func validate(_ request: ManageArchivedAgents) throws {
        switch request.operation {
        case let .list(_, offset, limit):
            guard offset >= 0, (1...maxPageLimit).contains(limit) else {
                throw Failure("Invalid archived agents page bounds.")
            }
        case let .search(query, limit):
            guard query.count <= maxSearchQueryChars, (1...maxSearchLimit).contains(limit) else {
                throw Failure("Invalid archived agents search request.")
            }
        case let .setNote(_, _, note):
            if let note, note.trimmingCharacters(in: .whitespacesAndNewlines).count > maxNoteChars {
                throw Failure("Archive notes must be \(maxNoteChars) characters or fewer.")
            }
        case .setPinned,
             .delete,
             .resume,
             .fork:
            break
        }
        let message = WebSocketMessage.command(.init(paneId: "", command: request.commandType))
        guard try RelayPayloadLimits.encodeFrame(message).count <= maximumMessageBytes else {
            throw Failure("Archived agents request exceeds Relay payload limit.")
        }
    }

    public struct Failure: Error, LocalizedError, Equatable, Sendable {
        public let message: String

        public init(_ message: String) {
            self.message = message
        }

        public var errorDescription: String? {
            message
        }
    }
}
