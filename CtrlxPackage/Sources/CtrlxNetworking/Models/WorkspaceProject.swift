import Foundation

/// Wire constants and validation limits shared by Relay HTTP `/api/projects`,
/// self-hosted Primary Host E2EE `ManageWorkspaceProjects`, and Apple clients.
public enum WorkspaceProjectWire {
    public static let version = 1
    public static let maxProjectsPerAccount = 100
    public static let maxMembersPerProject = 128
    public static let maxTotalMembersPerAccount = 512
    public static let maxNameUTF8Bytes = 128
    public static let maxEmojiUTF8Bytes = 32
    public static let maxColorUTF8Bytes = 32
    public static let maxEncodedBytes = 256 * 1_024

    public static func validateName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WorkspaceProjectError(code: .invalidInput, message: "Project name cannot be empty.")
        }
        guard
            trimmed.utf8.count <= maxNameUTF8Bytes,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkspaceProjectError(code: .invalidInput, message: "Project name is too long or contains invalid control characters.")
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
            throw WorkspaceProjectError(code: .invalidInput, message: "Project emoji is too long or invalid.")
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
            throw WorkspaceProjectError(code: .invalidInput, message: "Project color is too long or invalid.")
        }
        return trimmed
    }
}

public enum WorkspaceProjectErrorCode: String, Codable, Equatable, Sendable {
    case conflict
    case notFound
    case invalidInput
    case limitExceeded
    case unsupported
    case unauthorized
    case offline
    case unavailable
}

public struct WorkspaceProjectError: Error, LocalizedError, Codable, Equatable, Sendable {
    public let code: WorkspaceProjectErrorCode
    public let message: String

    public init(code: WorkspaceProjectErrorCode, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

/// Logical membership binding one durable Agent pane `(hostID, paneID)` into a Project.
/// Each `(hostID, paneID)` belongs to at most one Project within an account/store.
public struct WorkspaceProjectMember: Codable, Equatable, Hashable, Sendable, Identifiable {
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

/// Account-scoped (or self-hosted Primary Host-scoped) virtual cross-Host workspace
/// aggregating Agents across multiple Hosts.
public struct WorkspaceProject: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    public var emoji: String?
    public var color: String?
    public var sortOrder: Int
    public var revision: Int
    public let createdAt: Date
    public var updatedAt: Date
    public var members: [WorkspaceProjectMember]

    public init(
        id: UUID = UUID(),
        name: String,
        emoji: String? = nil,
        color: String? = nil,
        sortOrder: Int = 0,
        revision: Int = 1,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        members: [WorkspaceProjectMember] = []
    ) {
        self.id = id
        self.name = name
        self.emoji = emoji
        self.color = color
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

/// Complete authoritative Project list + members for an account (or Primary Host store).
public struct WorkspaceProjectsSnapshot: Codable, Equatable, Sendable {
    public let accountID: String?
    public let revision: Int
    public let projects: [WorkspaceProject]

    public init(
        accountID: String? = nil,
        revision: Int = 0,
        projects: [WorkspaceProject] = []
    ) {
        self.accountID = accountID
        self.revision = revision
        self.projects = projects
    }

    public func project(containing agentID: AgentID) -> WorkspaceProject? {
        projects.first { $0.contains(agentID: agentID) }
    }

    public func project(id: UUID) -> WorkspaceProject? {
        projects.first { $0.id == id }
    }
}

/// Lightweight free control-plane hint pushed over Relay WebSocket to connected
/// devices under the same account when project metadata changes. Contains zero
/// workspace/terminal/business payload.
public struct WorkspaceProjectsChangeNotification: Codable, Equatable, Sendable {
    public let revision: Int

    public init(revision: Int) {
        self.revision = revision
    }
}

// MARK: - API / RPC Payloads

public struct CreateWorkspaceProjectRequest: Codable, Equatable, Sendable {
    public let id: UUID?
    public let name: String
    public let emoji: String?
    public let color: String?
    public let sortOrder: Int?

    public init(
        id: UUID? = nil,
        name: String,
        emoji: String? = nil,
        color: String? = nil,
        sortOrder: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.emoji = emoji
        self.color = color
        self.sortOrder = sortOrder
    }
}

public struct UpdateWorkspaceProjectRequest: Codable, Equatable, Sendable {
    public let name: String?
    public let emoji: String?
    public let clearEmoji: Bool?
    public let color: String?
    public let clearColor: Bool?
    public let sortOrder: Int?
    public let expectedRevision: Int

    public init(
        name: String? = nil,
        emoji: String? = nil,
        clearEmoji: Bool? = nil,
        color: String? = nil,
        clearColor: Bool? = nil,
        sortOrder: Int? = nil,
        expectedRevision: Int
    ) {
        self.name = name
        self.emoji = emoji
        self.clearEmoji = clearEmoji
        self.color = color
        self.clearColor = clearColor
        self.sortOrder = sortOrder
        self.expectedRevision = expectedRevision
    }
}

/// Atomically assigns, moves, or unassigns `(hostID, paneID)` in one transaction.
/// When `hasExpectedSourceProject` is true, the transaction verifies that the member's
/// current project matches `expectedSourceProjectID` (and optional revisions) before mutating.
public struct AssignWorkspaceProjectMemberRequest: Codable, Equatable, Sendable {
    public let hostID: UUID
    public let paneID: UUID
    /// `nil` removes the member from any Project (returns to Unassigned; never kills the Agent).
    public let targetProjectID: UUID?
    public let expectedSourceProjectID: UUID?
    public let hasExpectedSourceProject: Bool
    public let expectedSourceRevision: Int?
    public let expectedTargetRevision: Int?
    public let sortOrder: Int?

    public init(
        hostID: UUID,
        paneID: UUID,
        targetProjectID: UUID?,
        expectedSourceProjectID: UUID? = nil,
        hasExpectedSourceProject: Bool = false,
        expectedSourceRevision: Int? = nil,
        expectedTargetRevision: Int? = nil,
        sortOrder: Int? = nil
    ) {
        self.hostID = hostID
        self.paneID = paneID
        self.targetProjectID = targetProjectID
        self.expectedSourceProjectID = expectedSourceProjectID
        self.hasExpectedSourceProject = hasExpectedSourceProject
        self.expectedSourceRevision = expectedSourceRevision
        self.expectedTargetRevision = expectedTargetRevision
        self.sortOrder = sortOrder
    }
}

public struct ReorderWorkspaceProjectsRequest: Codable, Equatable, Sendable {
    public let orderedProjectIDs: [UUID]
    public let expectedSnapshotRevision: Int?

    public init(
        orderedProjectIDs: [UUID],
        expectedSnapshotRevision: Int? = nil
    ) {
        self.orderedProjectIDs = orderedProjectIDs
        self.expectedSnapshotRevision = expectedSnapshotRevision
    }
}

public struct WorkspaceProjectsResponse: Codable, Equatable, Sendable {
    public let hostID: UUID?
    public let snapshot: WorkspaceProjectsSnapshot
    public let project: WorkspaceProject?
    public let error: WorkspaceProjectError?

    public init(
        hostID: UUID? = nil,
        snapshot: WorkspaceProjectsSnapshot = .init(),
        project: WorkspaceProject? = nil,
        error: WorkspaceProjectError? = nil
    ) {
        self.hostID = hostID
        self.snapshot = snapshot
        self.project = project
        self.error = error
    }
}

/// E2EE command used in self-hosted `open` Relay mode (or local Host storage)
/// so paired devices manage Projects through a designated Primary Mac Host.
public struct ManageWorkspaceProjects: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public enum Operation: Codable, Equatable, Sendable {
        case list
        case create(CreateWorkspaceProjectRequest)
        case update(projectID: UUID, UpdateWorkspaceProjectRequest)
        case delete(projectID: UUID, expectedRevision: Int?)
        case assignMember(AssignWorkspaceProjectMemberRequest)
        case reorder(ReorderWorkspaceProjectsRequest)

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
        version: Int = WorkspaceProjectWire.version
    ) {
        self.version = version
        self.expectedHostID = expectedHostID
        self.operation = operation
    }

    public var commandType: CommandType {
        .manageWorkspaceProjects(self)
    }
}
