import CtrlxNetworking
import Foundation

/// Candidate Mac Host eligible to store durable `RoomNotes` for a unified `WorkspaceRoom`.
public struct WorkspaceRoomNotesHostOption: Identifiable, Equatable, Hashable, Sendable {
    public let hostID: UUID
    /// `nil` for the local Mac Host, or the remote Host's `pairID`.
    public let pairID: String?
    public let displayName: String

    public var id: UUID {
        hostID
    }

    public init(hostID: UUID, pairID: String?, displayName: String) {
        self.hostID = hostID
        self.pairID = pairID
        self.displayName = displayName
    }
}

/// Deterministic resolution for opening or writing `RoomNotes` on a unified `WorkspaceRoom`.
///
/// Rules:
/// - Once `room.notesHostID` is set, Notes NEVER silently switch to another Host.
///   If that Host is offline or unpaired, resolution returns `.unavailable`.
/// - When `room.notesHostID` is `nil` (newly created Room):
///   - Read-only viewing (`forWrite == false`) returns `.unclaimedEmpty` and NEVER locks a Host.
///   - On first write (`forWrite == true`):
///     - Read-only / offline cache cannot fix a storage Host (`.unavailable`).
///     - Exactly 1 eligible available Mac Host -> `.autoClaim(option)` (fixed on first write).
///     - 2+ eligible available Mac Hosts -> `.needsHostSelection(options)` (user picks once; fixed thereafter).
///     - 0 eligible available Mac Hosts -> `.unavailable`.
public enum WorkspaceRoomNotesResolution: Equatable, Sendable {
    case ready(WorkspaceRoomNotesHostOption)
    case unclaimedEmpty
    case autoClaim(WorkspaceRoomNotesHostOption)
    case needsHostSelection([WorkspaceRoomNotesHostOption])
    case unavailable(String)
}

public enum WorkspaceRoomNotesPolicy {
    public static func resolve(
        room: WorkspaceRoom,
        availableHosts: [WorkspaceRoomNotesHostOption],
        knownHostNamesByID: [UUID: String] = [:],
        canMutate: Bool,
        forWrite: Bool = true
    ) -> WorkspaceRoomNotesResolution {
        if let fixedHostID = room.notesHostID {
            if let match = availableHosts.first(where: { $0.hostID == fixedHostID }) {
                return .ready(match)
            }
            let name = knownHostNamesByID[fixedHostID] ?? "its storage Host"
            return .unavailable(
                "Notes for “\(room.name)” are stored on \(name), which is currently offline or unavailable on this device. Reconnect \(name) to access Notes."
            )
        }

        if !forWrite {
            return .unclaimedEmpty
        }

        guard canMutate else {
            return .unavailable(
                "Rooms are read-only while offline. Reconnect to choose a Notes storage Host for “\(room.name)”."
            )
        }

        switch availableHosts.count {
        case 0:
            return .unavailable(
                "No online Mac Host supporting Rooms is available to store Notes for “\(room.name)”."
            )
        case 1:
            return .autoClaim(availableHosts[0])
        default:
            return .needsHostSelection(availableHosts)
        }
    }
}
