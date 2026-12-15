import Foundation

/// A Host advertises only unambiguous sources and ordinary destination rooms.
/// An absent catalog also gates the command on older peers.
public struct AgentTabMoveCatalog: Codable, Equatable, Sendable {
    public let paneIDs: Set<UUID>
    public let roomIDs: Set<UUID>
    public let disappearingRoomIDs: Set<UUID>

    public init(paneIDs: Set<UUID>, roomIDs: Set<UUID>, disappearingRoomIDs: Set<UUID>) {
        self.paneIDs = paneIDs
        self.roomIDs = roomIDs
        self.disappearingRoomIDs = disappearingRoomIDs
    }

    public func allows(_ request: MoveAgentTab) -> Bool {
        guard paneIDs.contains(request.source.paneID), roomIDs.contains(request.source.sessionID) else { return false }
        switch request.destination {
        case let .room(id): return id != request.source.sessionID && roomIDs.contains(id)
        case .newRoom: return true
        }
    }
}

public struct MoveAgentTab: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public enum Destination: Codable, Equatable, Sendable {
        case room(UUID)
        case newRoom(String)
    }

    public let hostID: UUID
    public let paneID: String
    public let source: WorkspacePaneIdentity
    public let destination: Destination

    public init(hostID: UUID, paneID: String, source: WorkspacePaneIdentity, destination: Destination) {
        self.hostID = hostID
        self.paneID = paneID
        self.source = source
        self.destination = destination
    }

    public var commandType: CommandType {
        .moveAgentTab(self)
    }
}
