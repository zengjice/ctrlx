import Foundation

public enum RoomNoteStatus: String, Codable, CaseIterable, Sendable {
    case active
    case pendingAcceptance
    case done

    public var next: Self {
        switch self {
        case .active: .pendingAcceptance
        case .pendingAcceptance: .done
        case .done: .active
        }
    }

    /// Only `.pendingAcceptance` reverts to `.active`; `.done` already restores to `.active` via `.next`.
    public var previous: Self? {
        switch self {
        case .pendingAcceptance: .active
        case .active,
             .done: nil
        }
    }
}

public struct RoomNote: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var text: String
    public let createdAt: Date
    public var updatedAt: Date
    public var richContent: RoomNoteContent?
    public var completedAt: Date?
    public var pendingAcceptanceAt: Date?
    public var reminderDate: RoomNoteDate?
    public var pinnedAt: Date?

    public init(id: UUID, text: String, createdAt: Date, updatedAt: Date, richContent: RoomNoteContent? = nil, completedAt: Date? = nil, pendingAcceptanceAt: Date? = nil, reminderDate: RoomNoteDate? = nil, pinnedAt: Date? = nil) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.richContent = richContent
        self.completedAt = completedAt
        self.pendingAcceptanceAt = pendingAcceptanceAt
        self.reminderDate = reminderDate
        self.pinnedAt = pinnedAt
    }

    public var isCompleted: Bool {
        completedAt != nil
    }

    public var isPinned: Bool {
        !isCompleted && pinnedAt != nil
    }

    public var status: RoomNoteStatus {
        isCompleted ? .done : pendingAcceptanceAt == nil ? .active : .pendingAcceptance
    }

    public func isReminderDue(at now: Date, calendar: Calendar = .current) -> Bool {
        !isCompleted && reminderDate?.isDue(at: now, calendar: calendar) == true
    }

    public var content: RoomNoteContent {
        richContent ?? .init(text: text)
    }

    public var preview: String {
        String(text.prefix(600))
    }
}

/// Notes belong to a stable Host room, including rooms without terminals.
public struct ManageRoomNotes: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage
    public let roomID: UUID
    public let operation: Operation
    /// When true, updated Hosts may return the first catalog chunk directly on
    /// commit instead of `.acknowledged`, saving one network round-trip. Older
    /// Hosts ignore this field and reply `.acknowledged`.
    public let returnCatalog: Bool?
    /// Optional unified Room source key (e.g. from a self-hosted primary Host)
    /// allowing a non-primary paired Host to retain and serve promoted Room Notes
    /// after all terminals in that physical session exit. Older Hosts ignore this field.
    public let workspaceSourceKey: String?
    /// Explicit promotion flag set only while promoting a remote live session so the
    /// remote Host records durable external ownership without confusing ordinary Room
    /// source tags for promotion grants (#11).
    public let pinExternalWorkspaceSource: Bool?

    public enum Operation: Codable, Sendable, Equatable {
        case list
        case catalog(offset: Int, revision: UUID?)
        case content(id: UUID, contentID: String, offset: Int)
        case thumbnail(id: UUID, imageID: String)
        case synchronize(knownContentIDs: [UUID: String])
        case readChanges(offset: Int, revision: UUID, snapshotID: UUID)
        case read(offset: Int, revision: UUID)
        case importChunk(transferID: UUID, offset: Int, total: Int, data: Data)
        case save(id: UUID, text: String, expectedText: String?)
        case saveContent(id: UUID, content: RoomNoteContent, expectedContent: RoomNoteContent?)
        case savePatch(id: UUID, patch: RoomNoteContentPatch, expectedContentID: String?)
        case writeChunk(transferID: UUID, offset: Int, total: Int, data: Data)
        case setCompleted(id: UUID, completed: Bool)
        case setStatus(id: UUID, status: RoomNoteStatus)
        case setReminderDate(id: UUID, date: RoomNoteDate?, expectedDate: RoomNoteDate?)
        case setPinned(id: UUID, pinned: Bool)
        case delete(id: UUID)
        case importLegacy([RoomNote])
        /// Explicitly pins a live session's Notes for cross-Host promotion so older Hosts
        /// cannot silently treat `.list` as a successful pin (#11).
        /// Optional `pinID` identifies a single promotion attempt so delayed rollbacks from
        /// another device or an earlier failed attempt can never remove a newer attempt's pin.
        case pinPromotionSource(sourceKey: String, pinID: UUID? = nil)
        /// Explicitly rolls back a newly created promotion pin if Room creation definitively
        /// failed (#11).
        case unpinPromotionSource(sourceKey: String, pinID: UUID? = nil)

        public var isMutation: Bool {
            switch self {
            case .list,
                 .catalog,
                 .content,
                 .thumbnail,
                 .synchronize,
                 .readChanges,
                 .read: false
            case .importChunk,
                 .save,
                 .saveContent,
                 .savePatch,
                 .writeChunk,
                 .setCompleted,
                 .setStatus,
                 .setReminderDate,
                 .setPinned,
                 .delete,
                 .importLegacy,
                 .pinPromotionSource,
                 .unpinPromotionSource: true
            }
        }
    }

    public init(
        roomID: UUID,
        operation: Operation,
        returnCatalog: Bool? = nil,
        workspaceSourceKey: String? = nil,
        pinExternalWorkspaceSource: Bool? = nil
    ) {
        self.roomID = roomID
        self.operation = operation
        self.returnCatalog = returnCatalog
        self.workspaceSourceKey = workspaceSourceKey
        self.pinExternalWorkspaceSource = pinExternalWorkspaceSource
    }

    public var commandType: CommandType {
        .manageRoomNotes(self)
    }
}

/// Data is a slice of one JSON-encoded note collection, so even an existing large
/// note can be read without truncating its text or increasing Relay limits.
public struct RoomNotesChunk: Codable, Sendable, Equatable {
    public let revision: UUID
    public let offset: Int
    public let total: Int
    public let data: Data
    public let snapshotID: UUID?

    public init(revision: UUID, offset: Int, total: Int, data: Data, snapshotID: UUID? = nil) {
        self.revision = revision
        self.offset = offset
        self.total = total
        self.data = data
        self.snapshotID = snapshotID
    }
}

public enum RoomNotesReply: Codable, Sendable, Equatable {
    case chunk(RoomNotesChunk)
    case acknowledged
    case thumbnail(imageID: String, image: RoomNoteImage?)
    /// Confirms `.pinPromotionSource` persisted protection on a Workspace-Rooms-capable Host.
    /// `created == true` indicates this call newly established the pin (eligible for rollback
    /// on definitive promotion failure); `false` means the pin already existed (#11).
    case promotionPin(created: Bool)
}

public enum RoomNotesWire {
    public static let chunkBytes = 256 * 1_024
    /// Leaves room for encryption and the legacy JSON/Base64 envelope.
    public static let maximumMessageBytes = 512 * 1_024
    public static let maximumContentWriteBytes = 40 * 1_024 * 1_024
    public static let maximumKnownContentIDs = 2_048

    public static func validate(_ request: ManageRoomNotes) throws {
        if fitsWithoutEncoding(request) {
            return
        }
        let message = WebSocketMessage.command(.init(paneId: "", command: request.commandType))
        guard try RelayPayloadLimits.encodeFrame(message).count <= maximumMessageBytes else {
            throw Failure("This note is too large to save from a Viewer. Its draft has been kept; shorten it or edit it on the Host.")
        }
    }

    private static func fitsWithoutEncoding(_ request: ManageRoomNotes) -> Bool {
        let maxTextBytes = maximumMessageBytes / 6 - 2_048
        return switch request.operation {
        case .list,
             .catalog,
             .read,
             .readChanges,
             .setCompleted,
             .setStatus,
             .setReminderDate,
             .setPinned,
             .delete:
            true
        case let .content(_, contentID, _):
            contentID.utf8.count <= maxTextBytes
        case let .thumbnail(_, imageID):
            imageID.utf8.count <= maxTextBytes
        case let .pinPromotionSource(sourceKey, _),
             let .unpinPromotionSource(sourceKey, _):
            sourceKey.utf8.count <= maxTextBytes
        case let .writeChunk(_, _, _, data),
             let .importChunk(_, _, _, data):
            data.count <= chunkBytes
        case let .save(_, text, expectedText):
            text.utf8.count <= maxTextBytes && (expectedText?.utf8.count ?? 0) <= maxTextBytes - text.utf8.count
        case .synchronize,
             .saveContent,
             .savePatch,
             .importLegacy:
            false
        }
    }

    public static func encode(_ notes: [RoomNote]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // A reader may resume after another reader evicts the cached snapshot.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(notes)
    }

    public static func decode(_ data: Data) throws -> [RoomNote] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([RoomNote].self, from: data)
    }

    public struct Failure: Error, LocalizedError {
        public let message: String
        public init(_ message: String) {
            self.message = message
        }

        public var errorDescription: String? {
            message
        }
    }
}

public extension CommandType {
    /// Keep content-bearing notes and clipboard payloads out of diagnostics.
    var diagnosticDescription: String {
        switch self {
        case let .manageRoomNotes(request):
            let operation = switch request.operation {
            case .list: "list"
            case .catalog: "catalog"
            case .content: "content"
            case .thumbnail: "thumbnail"
            case .synchronize: "synchronize"
            case .readChanges: "readChanges"
            case .read: "read"
            case .save: "save"
            case .saveContent: "saveContent"
            case .savePatch: "savePatch"
            case .writeChunk: "writeChunk"
            case .setCompleted: "setCompleted"
            case .setStatus: "setStatus"
            case .setReminderDate: "setReminderDate"
            case .setPinned: "setPinned"
            case .delete: "delete"
            case .importLegacy: "importLegacy"
            case .importChunk: "importChunk"
            case .pinPromotionSource: "pinPromotionSource"
            case .unpinPromotionSource: "unpinPromotionSource"
            }
            return "manageRoomNotes.\(operation) roomID=\(request.roomID.uuidString)"
        case let .manageArchivedAgents(request):
            switch request.operation {
            case let .list(roomID, offset, limit):
                return "manageArchivedAgents.list roomID=\(roomID.uuidString) offset=\(offset) limit=\(limit)"
            case let .search(_, limit):
                return "manageArchivedAgents.search limit=\(limit)"
            case let .setPinned(roomID, id, pinned):
                return "manageArchivedAgents.setPinned roomID=\(roomID.uuidString) id=\(id.uuidString) pinned=\(pinned)"
            case let .setNote(roomID, id, note):
                return "manageArchivedAgents.setNote roomID=\(roomID.uuidString) id=\(id.uuidString) hasNote=\(note?.isEmpty == false)"
            case let .delete(roomID, id):
                return "manageArchivedAgents.delete roomID=\(roomID.uuidString) id=\(id.uuidString)"
            case let .resume(roomID, id, _):
                return "manageArchivedAgents.resume roomID=\(roomID.uuidString) id=\(id.uuidString)"
            case let .fork(roomID, id, _):
                return "manageArchivedAgents.fork roomID=\(roomID.uuidString) id=\(id.uuidString)"
            }
        case let .killTmuxWindow(request):
            return "killTmuxWindow windowId=\(request.windowId) skipArchive=\(request.skipArchive == true) hasNote=\(request.archiveNote?.isEmpty == false)"
        case let .killTmuxSession(request):
            return "killTmuxSession skipArchive=\(request.skipArchive == true) hasNote=\(request.archiveNote?.isEmpty == false)"
        case let .closeTerminalTab(request):
            return "closeTerminalTab scope=\(request.scope.rawValue) windowID=\(request.windowID) skipArchive=\(request.skipArchive == true) hasNote=\(request.archiveNote?.isEmpty == false)"
        case .pasteTerminalText: return "pasteTerminalText"
        case let .sendDroppedFiles(request): return "sendDroppedFiles count=\(request.files.count)"
        default: return String(describing: self)
        }
    }
}
