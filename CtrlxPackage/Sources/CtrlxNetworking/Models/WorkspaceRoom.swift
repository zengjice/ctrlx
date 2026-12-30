import Foundation

/// Wire constants and validation limits shared by Relay HTTP `/api/rooms`,
/// self-hosted Primary Host E2EE `ManageWorkspaceRooms`, and Apple clients.
public enum WorkspaceRoomWire {
    public static let version = 1
    public static let maxRoomsPerAccount = 100
    public static let maxMembersPerRoom = 128
    public static let maxTotalMembersPerAccount = 512
    public static let maxNameUTF8Bytes = 128
    public static let maxDescriptionUTF8Bytes = 256
    public static let maxEmojiUTF8Bytes = 32
    public static let maxColorUTF8Bytes = 32
    public static let maxEncodedBytes = 256 * 1_024

    public static func validateName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WorkspaceRoomError(code: .invalidInput, message: "Room name cannot be empty.")
        }
        guard
            trimmed.utf8.count <= maxNameUTF8Bytes,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkspaceRoomError(code: .invalidInput, message: "Room name is too long or contains invalid control characters.")
        }
        return trimmed
    }

    public static func validateOptionalDescription(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard
            trimmed.utf8.count <= maxDescriptionUTF8Bytes,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkspaceRoomError(code: .invalidInput, message: "Room description is too long or contains invalid control characters.")
        }
        return trimmed
    }

    public static func validateOptionalEmoji(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard
            trimmed.utf8.count <= maxEmojiUTF8Bytes,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkspaceRoomError(code: .invalidInput, message: "Room emoji is too long or invalid.")
        }
        return trimmed
    }

    public static func validateOptionalColor(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard
            trimmed.utf8.count <= maxColorUTF8Bytes,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkspaceRoomError(code: .invalidInput, message: "Room color is too long or invalid.")
        }
        return trimmed
    }
}

public enum WorkspaceRoomErrorCode: String, Codable, Equatable, Sendable {
    case conflict
    case notFound
    case invalidInput
    case limitExceeded
    case unsupported
    case unauthorized
    case offline
    case unavailable
}

public struct WorkspaceRoomError: Error, LocalizedError, Codable, Equatable, Sendable {
    public let code: WorkspaceRoomErrorCode
    public let message: String
    /// Local-only marker set when a client pre-flight check rejected a mutation before
    /// transmitting any RPC to Relay or a Primary Host. Excluded from wire coding.
    public let isBeforeSend: Bool

    private enum CodingKeys: String, CodingKey {
        case code
        case message
    }

    public init(code: WorkspaceRoomErrorCode, message: String, isBeforeSend: Bool = false) {
        self.code = code
        self.message = message
        self.isBeforeSend = isBeforeSend
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.code = try container.decode(WorkspaceRoomErrorCode.self, forKey: .code)
        self.message = try container.decode(String.self, forKey: .message)
        self.isBeforeSend = false
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.code == rhs.code && lhs.message == rhs.message
    }

    public var errorDescription: String? {
        message
    }
}

/// Logical membership binding one durable Agent pane `(hostID, paneID)` into a unified Room.
/// Each `(hostID, paneID)` belongs to at most one Room within an account/store.
public struct WorkspaceRoomMember: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let hostID: UUID
    public let paneID: UUID
    public var sortOrder: Int
    public let addedAt: Date

    public var agentID: AgentID {
        AgentID(hostID: hostID, paneID: paneID)
    }

    public var id: AgentID {
        agentID
    }

    public init(
        hostID: UUID,
        paneID: UUID,
        sortOrder: Int = 0,
        addedAt: Date = Date()
    ) {
        self.hostID = hostID
        self.paneID = paneID
        self.sortOrder = sortOrder
        self.addedAt = addedAt
    }
}

/// Initial member seed passed to `CreateWorkspaceRoomRequest` for atomic Room
/// creation or unassigned-session promotion.
public struct WorkspaceRoomInitialMember: Codable, Equatable, Hashable, Sendable {
    public let hostID: UUID
    public let paneID: UUID
    public let sortOrder: Int?
    /// Per-member override for reassigning an Agent that already belongs to another Room.
    /// When `nil`, falls back to `CreateWorkspaceRoomRequest.allowReassignExistingMembers`.
    /// Promotion passes `false` for existing unassigned session panes and `true` only for
    /// an explicitly dragged member so concurrently claimed panes are never stolen.
    public let allowReassign: Bool?

    public var agentID: AgentID {
        AgentID(hostID: hostID, paneID: paneID)
    }

    public init(hostID: UUID, paneID: UUID, sortOrder: Int? = nil, allowReassign: Bool? = nil) {
        self.hostID = hostID
        self.paneID = paneID
        self.sortOrder = sortOrder
        self.allowReassign = allowReassign
    }
}

/// Account-scoped (or self-hosted Primary Host-scoped) unified top-level Room workspace
/// aggregating Agents across one or multiple Hosts. Distinct from physical tmux `sessionID`
/// (except when an unassigned session is promoted in place so its existing `RoomNotes` remain attached).
public struct WorkspaceRoom: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    public var description: String?
    public var emoji: String?
    public var color: String?
    public var isPinned: Bool
    /// Host that durably stores `RoomNotes` for this Room (`AgentNotesStore`).
    /// Starts `nil` for newly created empty Rooms, is fixed on first Notes write under
    /// `expectedRevision`, and never switches silently once set.
    public var notesHostID: UUID?
    public var sortOrder: Int
    public var revision: Int
    public let createdAt: Date
    public var updatedAt: Date
    public var members: [WorkspaceRoomMember]

    public init(
        id: UUID = UUID(),
        name: String,
        description: String? = nil,
        emoji: String? = nil,
        color: String? = nil,
        isPinned: Bool = false,
        notesHostID: UUID? = nil,
        sortOrder: Int = 0,
        revision: Int = 1,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        members: [WorkspaceRoomMember] = []
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.emoji = emoji
        self.color = color
        self.isPinned = isPinned
        self.notesHostID = notesHostID
        self.sortOrder = sortOrder
        self.revision = revision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.members = members
    }

    public func contains(agentID: AgentID) -> Bool {
        members.contains { $0.agentID == agentID }
    }

    public func contains(hostID: UUID, paneID: UUID) -> Bool {
        members.contains { $0.hostID == hostID && $0.paneID == paneID }
    }
}

/// Complete authoritative Room list + members for an account (or Primary Host store).
public struct WorkspaceRoomsSnapshot: Codable, Equatable, Sendable {
    public let accountID: String?
    public let revision: Int
    public let rooms: [WorkspaceRoom]

    public init(
        accountID: String? = nil,
        revision: Int = 0,
        rooms: [WorkspaceRoom] = []
    ) {
        self.accountID = accountID
        self.revision = revision
        self.rooms = rooms
    }

    public func room(containing agentID: AgentID) -> WorkspaceRoom? {
        rooms.first { $0.contains(agentID: agentID) }
    }

    public func room(id: UUID) -> WorkspaceRoom? {
        rooms.first { $0.id == id }
    }

    public var claimedAgentIDs: Set<AgentID> {
        Set(rooms.flatMap { $0.members.map(\.agentID) })
    }
}

/// Lightweight free control-plane hint pushed over Relay WebSocket to connected
/// devices under the same account when Room metadata changes. Contains zero
/// workspace/terminal/business payload.
public struct WorkspaceRoomsChangeNotification: Codable, Equatable, Sendable {
    public let revision: Int

    public init(revision: Int) {
        self.revision = revision
    }
}

// MARK: - API / RPC Payloads

public struct CreateWorkspaceRoomRequest: Codable, Equatable, Sendable {
    public let id: UUID?
    public let name: String
    public let description: String?
    public let emoji: String?
    public let color: String?
    public let isPinned: Bool?
    public let notesHostID: UUID?
    public let sortOrder: Int?
    /// Optional members bound atomically during creation/promotion in one transaction.
    public let initialMembers: [WorkspaceRoomInitialMember]?
    /// When false (default), any initial member already owned by another Room fails with `.conflict`.
    /// When true, already-owned initial members are atomically moved into the newly created Room.
    public let allowReassignExistingMembers: Bool?

    public init(
        id: UUID? = nil,
        name: String,
        description: String? = nil,
        emoji: String? = nil,
        color: String? = nil,
        isPinned: Bool? = nil,
        notesHostID: UUID? = nil,
        sortOrder: Int? = nil,
        initialMembers: [WorkspaceRoomInitialMember]? = nil,
        allowReassignExistingMembers: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.emoji = emoji
        self.color = color
        self.isPinned = isPinned
        self.notesHostID = notesHostID
        self.sortOrder = sortOrder
        self.initialMembers = initialMembers
        self.allowReassignExistingMembers = allowReassignExistingMembers
    }
}

public struct UpdateWorkspaceRoomRequest: Codable, Equatable, Sendable {
    public let name: String?
    public let description: String?
    public let clearDescription: Bool?
    public let emoji: String?
    public let clearEmoji: Bool?
    public let color: String?
    public let clearColor: Bool?
    public let isPinned: Bool?
    /// First-write-only Notes storage Host selection. Succeeds only when the Room's
    /// current `notesHostID` is `nil` (or already equals this value) and `expectedRevision` matches.
    public let notesHostID: UUID?
    public let sortOrder: Int?
    public let expectedRevision: Int

    public init(
        name: String? = nil,
        description: String? = nil,
        clearDescription: Bool? = nil,
        emoji: String? = nil,
        clearEmoji: Bool? = nil,
        color: String? = nil,
        clearColor: Bool? = nil,
        isPinned: Bool? = nil,
        notesHostID: UUID? = nil,
        sortOrder: Int? = nil,
        expectedRevision: Int
    ) {
        self.name = name
        self.description = description
        self.clearDescription = clearDescription
        self.emoji = emoji
        self.clearEmoji = clearEmoji
        self.color = color
        self.clearColor = clearColor
        self.isPinned = isPinned
        self.notesHostID = notesHostID
        self.sortOrder = sortOrder
        self.expectedRevision = expectedRevision
    }
}

/// Atomically assigns, moves, or unassigns `(hostID, paneID)` in one transaction.
/// When `hasExpectedSourceRoom` is true, the transaction verifies that the member's
/// current Room matches `expectedSourceRoomID` (and optional revisions) before mutating.
public struct AssignWorkspaceRoomMemberRequest: Codable, Equatable, Sendable {
    public let hostID: UUID
    public let paneID: UUID
    /// `nil` removes the member from any Room (returns to Unassigned; never kills the Agent).
    public let targetRoomID: UUID?
    public let expectedSourceRoomID: UUID?
    public let hasExpectedSourceRoom: Bool
    public let expectedSourceRevision: Int?
    public let expectedTargetRevision: Int?
    public let sortOrder: Int?

    public init(
        hostID: UUID,
        paneID: UUID,
        targetRoomID: UUID?,
        expectedSourceRoomID: UUID? = nil,
        hasExpectedSourceRoom: Bool = false,
        expectedSourceRevision: Int? = nil,
        expectedTargetRevision: Int? = nil,
        sortOrder: Int? = nil
    ) {
        self.hostID = hostID
        self.paneID = paneID
        self.targetRoomID = targetRoomID
        self.expectedSourceRoomID = expectedSourceRoomID
        self.hasExpectedSourceRoom = hasExpectedSourceRoom
        self.expectedSourceRevision = expectedSourceRevision
        self.expectedTargetRevision = expectedTargetRevision
        self.sortOrder = sortOrder
    }
}

public struct ReorderWorkspaceRoomsRequest: Codable, Equatable, Sendable {
    public let orderedRoomIDs: [UUID]
    public let expectedSnapshotRevision: Int?

    public init(
        orderedRoomIDs: [UUID],
        expectedSnapshotRevision: Int? = nil
    ) {
        self.orderedRoomIDs = orderedRoomIDs
        self.expectedSnapshotRevision = expectedSnapshotRevision
    }
}

public struct WorkspaceRoomsResponse: Codable, Equatable, Sendable {
    public let hostID: UUID?
    public let snapshot: WorkspaceRoomsSnapshot
    public let room: WorkspaceRoom?
    public let error: WorkspaceRoomError?

    public init(
        hostID: UUID? = nil,
        snapshot: WorkspaceRoomsSnapshot = .init(),
        room: WorkspaceRoom? = nil,
        error: WorkspaceRoomError? = nil
    ) {
        self.hostID = hostID
        self.snapshot = snapshot
        self.room = room
        self.error = error
    }
}

/// E2EE command used in self-hosted `open` Relay mode (or local Host storage)
/// so paired devices manage unified Rooms through a designated Primary Mac Host.
public struct ManageWorkspaceRooms: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public enum Operation: Codable, Equatable, Sendable {
        case list
        case create(CreateWorkspaceRoomRequest)
        case update(roomID: UUID, UpdateWorkspaceRoomRequest)
        case delete(roomID: UUID, expectedRevision: Int?)
        case assignMember(AssignWorkspaceRoomMemberRequest)
        case reorder(ReorderWorkspaceRoomsRequest)

        public var isMutation: Bool {
            switch self {
            case .list:
                false
            case .create,
                 .update,
                 .delete,
                 .assignMember,
                 .reorder:
                true
            }
        }
    }

    public let version: Int
    public let expectedHostID: UUID?
    public let operation: Operation

    public init(
        _ operation: Operation,
        expectedHostID: UUID? = nil,
        version: Int = WorkspaceRoomWire.version
    ) {
        self.version = version
        self.expectedHostID = expectedHostID
        self.operation = operation
    }

    public var commandType: CommandType {
        .manageWorkspaceRooms(self)
    }
}
