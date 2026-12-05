import CtrlxNetworking
import Foundation

/// The editor talks to the owning Host; it never stores a second Viewer archive.
@MainActor
public struct RoomNotesAccess {
    public let isAvailable: () -> Bool
    public let revision: () -> UUID?
    public let supportsImages: () -> Bool
    public let supportsCompletion: () -> Bool
    public let supportsStatus: () -> Bool
    public let perform: (ManageRoomNotes.Operation) async throws -> [RoomNote]

    public init(revision: @escaping () -> UUID?, isAvailable: @escaping () -> Bool = { true }, supportsImages: @escaping () -> Bool = { true }, supportsCompletion: @escaping () -> Bool = { true }, supportsStatus: @escaping () -> Bool = { true }, perform: @escaping (ManageRoomNotes.Operation) async throws -> [RoomNote]) {
        self.isAvailable = isAvailable
        self.revision = revision
        self.perform = perform
        self.supportsImages = supportsImages
        self.supportsCompletion = supportsCompletion
        self.supportsStatus = supportsStatus
    }
}

public extension RoomNotesAccess {
    static func remote(
        roomID: UUID,
        revision: @escaping () -> UUID?,
        supportsImages: @escaping () -> Bool = { true },
        supportsCompletion: @escaping () -> Bool = { true },
        supportsStatus: @escaping () -> Bool = { false },
        request: @escaping (ManageRoomNotes) async throws -> RoomNotesReply
    ) -> Self {
        let send: (ManageRoomNotes.Operation) async throws -> RoomNotesReply = { operation in
            try Task.checkCancellation()
            let command = ManageRoomNotes(roomID: roomID, operation: operation)
            try RoomNotesWire.validate(command)
            return try await request(command)
        }
        let read: () async throws -> [RoomNote] = {
            var reply = try await send(.list)
            var data = Data()
            var snapshotRevision: UUID?
            var total: Int?
            while case let .chunk(chunk) = reply {
                guard
                    chunk.offset == data.count, chunk.total > 0,
                    total == nil || total == chunk.total,
                    snapshotRevision == nil || snapshotRevision == chunk.revision,
                    !chunk.data.isEmpty, chunk.data.count <= RoomNotesWire.chunkBytes,
                    chunk.offset <= chunk.total, chunk.data.count <= chunk.total - chunk.offset else {
                    throw RoomNotesWire.Failure("The Host returned an invalid notes page. Refresh Notes to try again.")
                }
                snapshotRevision = chunk.revision
                total = chunk.total
                data.append(chunk.data)
                if data.count == chunk.total {
                    return try RoomNotesWire.decode(data)
                }
                reply = try await send(.read(offset: data.count, revision: chunk.revision))
            }
            throw RoomNotesWire.Failure("The Host did not return Room notes.")
        }
        return .init(revision: revision, supportsImages: supportsImages, supportsCompletion: supportsCompletion, supportsStatus: supportsStatus) { operation in
            if case .setStatus = operation, !supportsStatus() {
                throw RoomNotesWire.Failure("Update the Host Mac to use pending acceptance for Room notes.")
            }
            if case .setCompleted = operation, !supportsCompletion() {
                throw RoomNotesWire.Failure("Update the Host Mac to complete Room notes.")
            }
            switch operation {
            case .list: return try await read()
            case let .saveContent(_, content, _):
                guard supportsImages() else { throw RoomNotesWire.Failure("Update the Host Mac to use images in Room notes.") }
                try content.validate()
                let data = try JSONEncoder().encode(operation)
                guard data.count <= RoomNotesWire.maximumContentWriteBytes else { throw RoomNotesWire.Failure("This note is too large to save. Its draft has been kept.") }
                let transferID = UUID()
                var offset = 0
                while offset < data.count {
                    let end = min(data.count, offset + RoomNotesWire.chunkBytes)
                    guard case .acknowledged = try await send(.writeChunk(transferID: transferID, offset: offset, total: data.count, data: data.subdata(in: offset..<end))) else {
                        throw RoomNotesWire.Failure("The Host did not confirm the note change.")
                    }
                    offset = end
                }
            case let .importLegacy(notes):
                guard supportsStatus() || notes.allSatisfy({ $0.pendingAcceptanceAt == nil }) else {
                    throw RoomNotesWire.Failure("Update the Host Mac to import notes pending acceptance. Local notes have been kept.")
                }
                let data = try RoomNotesWire.encode(notes)
                let transferID = UUID()
                var offset = 0
                while offset < data.count {
                    let end = min(data.count, offset + RoomNotesWire.chunkBytes)
                    guard case .acknowledged = try await send(.importChunk(transferID: transferID, offset: offset, total: data.count, data: data.subdata(in: offset..<end))) else {
                        throw RoomNotesWire.Failure("The Host did not confirm the notes transfer. Local notes have been kept.")
                    }
                    offset = end
                }
            case .save,
                 .setCompleted,
                 .setStatus,
                 .delete:
                guard case .acknowledged = try await send(operation) else {
                    throw RoomNotesWire.Failure("The Host did not confirm the note change.")
                }
            case .read,
                 .writeChunk,
                 .importChunk:
                throw RoomNotesWire.Failure("Open the notes list to read or transfer notes.")
            }
            return try await read()
        }
    }
}

public extension ViewerRelayClient {
    func roomNotesAccess(roomID: UUID) -> RoomNotesAccess {
        .remote(roomID: roomID, revision: { self.roomNotesRevision }, supportsImages: { self.hostSupportsRoomNoteImages }, supportsCompletion: { self.hostSupportsRoomNoteCompletion }, supportsStatus: { self.hostSupportsRoomNoteStatus }) { request in
            let response = try await self.sendCommand(request, paneId: "").get()
            guard response.success, let reply = response.roomNotes else {
                throw ViewerRelayClientError.commandFailed(response.error ?? "The Host did not return Room notes.")
            }
            return reply
        }
    }
}
