import CtrlxNetworking
import Dependencies
import Foundation
import Observation
import SwiftUI

/// The editor talks to the owning Host; it never stores a second Viewer archive.
@MainActor
public struct RoomNotesAccess {
    public let isAvailable: () -> Bool
    public let revision: () -> UUID?
    public let supportsImages: () -> Bool
    public let supportsCompletion: () -> Bool
    public let supportsStatus: () -> Bool
    public let supportsDates: () -> Bool
    public let supportsPinning: () -> Bool
    public typealias LoadedNotes = (notes: [RoomNote], revision: UUID?)
    public typealias LoadedCatalog = (notes: [RoomNoteSummary], revision: UUID?)
    public let cachedCatalog: () -> LoadedCatalog?
    public let invalidateCatalog: () -> Void
    public let load: (ManageRoomNotes.Operation) async throws -> LoadedCatalog
    public let loadBatch: (([ManageRoomNotes.Operation]) async throws -> LoadedCatalog)?
    public let content: (RoomNoteSummary) async throws -> RoomNote
    public let thumbnail: (RoomNoteSummary) async throws -> RoomNoteImage?
    public let perform: (ManageRoomNotes.Operation) async throws -> [RoomNote]
    public let update: (ManageRoomNotes.Operation, [RoomNote]) async throws -> LoadedNotes

    public init(revision: @escaping () -> UUID?, isAvailable: @escaping () -> Bool = { true }, supportsImages: @escaping () -> Bool = { true }, supportsCompletion: @escaping () -> Bool = { true }, supportsStatus: @escaping () -> Bool = { true }, supportsDates: @escaping () -> Bool = { true }, supportsPinning: @escaping () -> Bool = { true }, cachedCatalog: @escaping () -> LoadedCatalog? = { nil }, invalidateCatalog: @escaping () -> Void = { }, update: ((ManageRoomNotes.Operation, [RoomNote]) async throws -> LoadedNotes)? = nil, load: ((ManageRoomNotes.Operation) async throws -> LoadedCatalog)? = nil, loadBatch: (([ManageRoomNotes.Operation]) async throws -> LoadedCatalog)? = nil, content: ((RoomNoteSummary) async throws -> RoomNote)? = nil, thumbnail: ((RoomNoteSummary) async throws -> RoomNoteImage?)? = nil, perform: @escaping (ManageRoomNotes.Operation) async throws -> [RoomNote]) {
        self.isAvailable = isAvailable
        self.revision = revision
        self.cachedCatalog = cachedCatalog
        self.invalidateCatalog = invalidateCatalog
        self.perform = perform
        self.loadBatch = loadBatch
        let update = update ?? { operation, _ in try (await perform(operation), nil) }
        self.update = update
        let cache = RoomNotesMemoryCache(), roomID = UUID()
        self.load = load ?? { operation in
            let epoch = cache.epoch
            let loaded = try await update(operation, cache.known(roomID: roomID))
            try await cache.remember(loaded.notes, roomID: roomID, epoch: epoch)
            let summaries = await RoomNotesCoding.summaries(loaded.notes)
            try cache.check(epoch)
            cache.reconcile(summaries, roomID: roomID)
            return (summaries, loaded.revision)
        }
        let readContent: (RoomNoteSummary) async throws -> RoomNote = content ?? { summary in
            if let note = cache.note(summary, roomID: roomID) {
                return note
            }
            guard
                let note = try await perform(.list).first(where: { $0.id == summary.id }),
                await RoomNotesCoding.summaries([note]).first?.contentID == summary.contentID else {
                throw RoomNotesWire.Failure("This note changed. Reopen it from the notes list.")
            }
            return summary.restoring(note.content)
        }
        self.content = readContent
        self.thumbnail = thumbnail ?? { summary in try await readContent(summary).content.images.first }
        self.supportsImages = supportsImages
        self.supportsCompletion = supportsCompletion
        self.supportsStatus = supportsStatus
        self.supportsDates = supportsDates
        self.supportsPinning = supportsPinning
    }
}

public extension RoomNotesAccess {
    static func remote(
        roomID: UUID,
        revision: @escaping () -> UUID?,
        supportsImages: @escaping () -> Bool = { true },
        supportsCompletion: @escaping () -> Bool = { true },
        supportsStatus: @escaping () -> Bool = { false },
        supportsDates: @escaping () -> Bool = { false },
        supportsPinning: @escaping () -> Bool = { false },
        supportsSync: @escaping () -> Bool = { false },
        supportsCatalog: @escaping () -> Bool = { false },
        workspaceSourceKey: String? = nil,
        cache: RoomNotesMemoryCache? = nil,
        request: @escaping (ManageRoomNotes) async throws -> RoomNotesReply
    ) -> Self {
        let cache = cache ?? RoomNotesMemoryCache()
        @Dependency(RoomNoteThumbnailClient.self) var thumbnails
        let send: @MainActor (ManageRoomNotes.Operation, Bool?) async throws -> RoomNotesReply = { operation, returnCatalog in
            try Task.checkCancellation()
            let command = ManageRoomNotes(
                roomID: roomID,
                operation: operation,
                returnCatalog: returnCatalog,
                workspaceSourceKey: workspaceSourceKey
            )
            try RoomNotesWire.validate(command)
            return try await request(command)
        }
        let read: ([RoomNote]) async throws -> LoadedNotes = { known in
            let incremental = supportsSync()
            var reply = try await send(incremental ? await RoomNotesCoding.synchronize(known) : .list, nil)
            var data = Data()
            var snapshotRevision: UUID?
            var total: Int?
            var snapshotID: UUID?
            while case let .chunk(chunk) = reply {
                guard
                    chunk.offset == data.count, chunk.total > 0,
                    total == nil || total == chunk.total,
                    snapshotRevision == nil || snapshotRevision == chunk.revision,
                    !chunk.data.isEmpty, chunk.data.count <= RoomNotesWire.chunkBytes,
                    !incremental || chunk.snapshotID != nil && (snapshotID == nil || snapshotID == chunk.snapshotID),
                    chunk.offset <= chunk.total, chunk.data.count <= chunk.total - chunk.offset else {
                    throw RoomNotesWire.Failure("The Host returned an invalid notes page. Refresh Notes to try again.")
                }
                snapshotRevision = chunk.revision
                total = chunk.total
                snapshotID = chunk.snapshotID
                data.append(chunk.data)
                if data.count == chunk.total {
                    return try (await RoomNotesCoding.decode(data, incremental: incremental, known: known), chunk.revision)
                }
                if incremental, let snapshotID {
                    reply = try await send(.readChanges(offset: data.count, revision: chunk.revision, snapshotID: snapshotID), nil)
                } else {
                    reply = try await send(.read(offset: data.count, revision: chunk.revision), nil)
                }
            }
            throw RoomNotesWire.Failure("The Host did not return Room notes.")
        }
        let extractWriteReply: (RoomNotesReply, Bool, String) throws -> RoomNotesChunk? = { reply, allowCatalog, failure in
            switch reply {
            case .acknowledged:
                return nil
            case let .chunk(chunk) where allowCatalog:
                return chunk
            default:
                throw RoomNotesWire.Failure(failure)
            }
        }
        let write: (ManageRoomNotes.Operation, Bool) async throws -> RoomNotesChunk? = { operation, returnCatalog in
            let epoch = cache.epoch
            let writeSend: (ManageRoomNotes.Operation, Bool?) async throws -> RoomNotesReply = { operation, includeCatalog in
                try cache.check(epoch)
                let reply = try await send(operation, includeCatalog)
                try cache.check(epoch)
                return reply
            }
            if case .setStatus = operation, !supportsStatus() {
                throw RoomNotesWire.Failure("Update the Host Mac to use pending acceptance for Room notes.")
            }
            if case .setReminderDate = operation, !supportsDates() {
                throw RoomNotesWire.Failure("Update the Host Mac to set Room note reminder dates.")
            }
            if case .setPinned = operation, !supportsPinning() {
                throw RoomNotesWire.Failure("Update the Host Mac to pin Room notes.")
            }
            if case .setCompleted = operation, !supportsCompletion() {
                throw RoomNotesWire.Failure("Update the Host Mac to complete Room notes.")
            }
            switch operation {
            case .list,
                 .pinPromotionSource,
                 .unpinPromotionSource: return nil
            case .saveContent:
                guard supportsImages() else { throw RoomNotesWire.Failure("Update the Host Mac to use images in Room notes.") }
                let incremental = supportsSync()
                let data = try await RoomNotesCoding.encodeWrite(operation, incremental: incremental)
                guard data.count <= RoomNotesWire.maximumContentWriteBytes else { throw RoomNotesWire.Failure("This note is too large to save. Its draft has been kept.") }
                let transferID = UUID()
                var offset = 0
                var inlineCatalog: RoomNotesChunk?
                while offset < data.count {
                    guard !incremental || supportsSync() else { throw RoomNotesWire.Failure("The Host changed. Reconnect and save the note again.") }
                    let end = min(data.count, offset + RoomNotesWire.chunkBytes)
                    let isFinal = end == data.count
                    let reply = try await writeSend(
                        .writeChunk(transferID: transferID, offset: offset, total: data.count, data: data.subdata(in: offset..<end)),
                        returnCatalog && isFinal ? true : nil
                    )
                    inlineCatalog = try extractWriteReply(reply, returnCatalog && isFinal, "The Host did not confirm the note change.")
                    offset = end
                }
                return inlineCatalog
            case let .importLegacy(notes):
                guard supportsDates() || notes.allSatisfy({ $0.reminderDate == nil }) else {
                    throw RoomNotesWire.Failure("Update the Host Mac to import notes with reminder dates. Local notes have been kept.")
                }
                guard supportsStatus() || notes.allSatisfy({ $0.pendingAcceptanceAt == nil }) else {
                    throw RoomNotesWire.Failure("Update the Host Mac to import notes pending acceptance. Local notes have been kept.")
                }
                guard supportsPinning() || notes.allSatisfy({ $0.pinnedAt == nil }) else {
                    throw RoomNotesWire.Failure("Update the Host Mac to import pinned Room notes. Local notes have been kept.")
                }
                let data = try await RoomNotesCoding.encodeImport(notes)
                let transferID = UUID()
                var offset = 0
                var inlineCatalog: RoomNotesChunk?
                while offset < data.count {
                    let end = min(data.count, offset + RoomNotesWire.chunkBytes)
                    let isFinal = end == data.count
                    let reply = try await writeSend(
                        .importChunk(transferID: transferID, offset: offset, total: data.count, data: data.subdata(in: offset..<end)),
                        returnCatalog && isFinal ? true : nil
                    )
                    inlineCatalog = try extractWriteReply(reply, returnCatalog && isFinal, "The Host did not confirm the notes transfer. Local notes have been kept.")
                    offset = end
                }
                return inlineCatalog
            case .save,
                 .setCompleted,
                 .setStatus,
                 .setReminderDate,
                 .setPinned,
                 .delete:
                let reply = try await writeSend(operation, returnCatalog ? true : nil)
                return try extractWriteReply(reply, returnCatalog, "The Host did not confirm the note change.")
            case .catalog,
                 .content,
                 .thumbnail,
                 .read,
                 .synchronize,
                 .readChanges,
                 .savePatch,
                 .writeChunk,
                 .importChunk:
                throw RoomNotesWire.Failure("Open the notes list to read or transfer notes.")
            }
        }
        let process: (ManageRoomNotes.Operation, [RoomNote]) async throws -> LoadedNotes = { operation, known in
            _ = try await write(operation, false)
            return try await read(await RoomNotesCoding.candidates(after: operation, known: known))
        }
        let load: (ManageRoomNotes.Operation) async throws -> LoadedCatalog = { operation in
            let epoch = cache.epoch
            if
                case .list = operation, supportsCatalog(),
                let currentRevision = revision(),
                let cached = cache.catalog(roomID: roomID, revision: currentRevision) {
                return (cached, currentRevision)
            }
            let known = cache.known(roomID: roomID)
            let summaries: [RoomNoteSummary]
            let version: UUID?
            if supportsCatalog() {
                let inlineFirst = try await write(operation, true)
                try cache.check(epoch)
                if operation.isMutation {
                    cache.invalidateCatalog(roomID: roomID)
                }
                let pages = try await RoomNotesPages.read(first: inlineFirst, checkRevision: true) { offset, revision in
                    try cache.check(epoch)
                    return try await send(.catalog(offset: offset, revision: revision), nil)
                }
                summaries = try await RoomNotesCoding.catalog(pages.data)
                version = pages.revision
                let candidates = await RoomNotesCoding.candidates(after: operation, known: known)
                try await cache.remember(candidates, roomID: roomID, epoch: epoch)
            } else {
                let loaded = try await process(operation, known)
                summaries = await RoomNotesCoding.summaries(loaded.notes)
                version = loaded.revision
                try await cache.remember(loaded.notes, roomID: roomID, epoch: epoch)
                try await cache.preparePreviews(loaded.notes, summaries: summaries, roomID: roomID, epoch: epoch)
            }
            try cache.check(epoch)
            cache.reconcile(summaries, roomID: roomID)
            cache.rememberCatalog(summaries, roomID: roomID, revision: version)
            return (summaries, version)
        }
        let cachedCatalog: () -> LoadedCatalog? = {
            guard
                supportsCatalog(),
                let currentRevision = revision(),
                let summaries = cache.catalog(roomID: roomID, revision: currentRevision) else { return nil }
            return (summaries, currentRevision)
        }
        let invalidateCatalog: () -> Void = {
            cache.invalidateCatalog(roomID: roomID)
        }
        let content: (RoomNoteSummary) async throws -> RoomNote = { summary in
            let epoch = cache.epoch
            if let cached = cache.note(summary, roomID: roomID) {
                return cached
            }
            let note: RoomNote
            if supportsCatalog() {
                let pages = try await RoomNotesPages.read(checkRevision: false) { offset, _ in
                    try cache.check(epoch)
                    return try await send(.content(id: summary.id, contentID: summary.contentID, offset: offset), nil)
                }
                note = try await RoomNotesCoding.content(pages.data, summary: summary)
            } else {
                let loaded = try await read(cache.known(roomID: roomID))
                guard
                    let found = loaded.notes.first(where: { $0.id == summary.id }),
                    await RoomNotesCoding.summaries([found]).first?.contentID == summary.contentID else {
                    throw RoomNotesWire.Failure("This note changed. Reopen it from the notes list.")
                }
                note = summary.restoring(found.content)
            }
            try await cache.remember([note], roomID: roomID, epoch: epoch)
            return note
        }
        let thumbnail: (RoomNoteSummary) async throws -> RoomNoteImage? = { summary in
            guard let imageID = summary.imageID else { return nil }
            let epoch = cache.epoch
            let preview = cache.preview(summary, roomID: roomID)
            if preview.cached {
                return preview.image
            }
            return try await cache.withThumbnailSlot {
                try cache.check(epoch)
                let latest = cache.preview(summary, roomID: roomID)
                if latest.cached {
                    return latest.image
                }
                let image: RoomNoteImage?
                if supportsCatalog() {
                    guard
                        case let .thumbnail(returnedID, returnedImage) = try await send(.thumbnail(id: summary.id, imageID: imageID), nil),
                        returnedID == imageID, (returnedImage?.data.count ?? 0) <= 96 * 1_024 else {
                        throw RoomNotesWire.Failure("The Host returned an invalid note preview.")
                    }
                    image = returnedImage
                } else {
                    if let original = try await content(summary).content.images.first {
                        image = await thumbnails.preview(original)
                    } else {
                        image = nil
                    }
                }
                try cache.check(epoch)
                cache.rememberPreview(image, summary: summary, roomID: roomID)
                return image
            }
        }
        return .init(revision: revision, supportsImages: supportsImages, supportsCompletion: supportsCompletion, supportsStatus: supportsStatus, supportsDates: supportsDates, supportsPinning: supportsPinning, cachedCatalog: cachedCatalog, invalidateCatalog: invalidateCatalog, update: process, load: load, content: content, thumbnail: thumbnail) { operation in
            try await process(operation, []).notes
        }
    }
}

public extension ViewerRelayClient {
    func roomNotesAccess(roomID: UUID, workspaceSourceKey: String? = nil) -> RoomNotesAccess {
        .remote(roomID: roomID, revision: { self.roomNotesRevision }, supportsImages: { self.hostSupportsRoomNoteImages }, supportsCompletion: { self.hostSupportsRoomNoteCompletion }, supportsStatus: { self.hostSupportsRoomNoteStatus }, supportsDates: { self.hostSupportsRoomNoteDates }, supportsPinning: { self.hostSupportsRoomNotePinning }, supportsSync: { self.hostSupportsRoomNoteSync }, supportsCatalog: { self.hostSupportsRoomNoteCatalog }, workspaceSourceKey: workspaceSourceKey, cache: roomNotesCache) { request in
            let timeout: TimeInterval = if case .thumbnail = request.operation {
                20
            } else {
                60
            }
            let response = try await self.sendCommand(request, paneId: "", timeout: timeout).get()
            guard response.success, let reply = response.roomNotes else {
                throw ViewerRelayClientError.commandFailed(response.error ?? "The Host did not return Room notes.")
            }
            return reply
        }
    }
}

public extension ViewerConnectionManager {
    /// Live-lookup wrapper so presenting `RoomNotesView` never depends on a
    /// structural `if/else` branch around the Host connection: if the Host is
    /// unpaired while editing, the sheet stays mounted, preserves the draft,
    /// rejects submissions, and leaves Copy/Discard available.
    func liveRoomNotesAccess(hostID: String, roomID: UUID, workspaceSourceKey: String? = nil) -> RoomNotesAccess {
        let unpairedMessage = "This Host is no longer paired. Copy your note before discarding or closing."
        let current: @MainActor () throws -> RoomNotesAccess = { [weak self] in
            guard let client = self?.connection(for: hostID)?.relayClient else {
                throw RoomNotesWire.Failure(unpairedMessage)
            }
            return client.roomNotesAccess(roomID: roomID, workspaceSourceKey: workspaceSourceKey)
        }
        return RoomNotesAccess(
            revision: { [weak self] in self?.connection(for: hostID)?.relayClient.roomNotesRevision },
            supportsImages: { [weak self] in self?.connection(for: hostID)?.relayClient.hostSupportsRoomNoteImages ?? false },
            supportsCompletion: { [weak self] in self?.connection(for: hostID)?.relayClient.hostSupportsRoomNoteCompletion ?? false },
            supportsStatus: { [weak self] in self?.connection(for: hostID)?.relayClient.hostSupportsRoomNoteStatus ?? false },
            supportsDates: { [weak self] in self?.connection(for: hostID)?.relayClient.hostSupportsRoomNoteDates ?? false },
            supportsPinning: { [weak self] in self?.connection(for: hostID)?.relayClient.hostSupportsRoomNotePinning ?? false },
            cachedCatalog: { [weak self] in self?.connection(for: hostID)?.relayClient.roomNotesAccess(roomID: roomID, workspaceSourceKey: workspaceSourceKey).cachedCatalog() },
            invalidateCatalog: { [weak self] in self?.connection(for: hostID)?.relayClient.roomNotesAccess(roomID: roomID, workspaceSourceKey: workspaceSourceKey).invalidateCatalog() },
            update: { operation, known in try await current().update(operation, known) },
            load: { operation in try await current().load(operation) },
            content: { summary in try await current().content(summary) },
            thumbnail: { summary in try await current().thumbnail(summary) },
            perform: { operation in try await current().perform(operation) }
        )
    }
}

/// Root-level sheet coordinator for iOS Room Notes so unpairing even the last
/// paired Host swaps the underlying root view without tearing down an active
/// note editor and losing its unsaved draft.
@Observable
@MainActor
final public class RoomNotesSheetPresenter {
    public struct Presentation: Identifiable {
        public let id = UUID()
        public let access: RoomNotesAccess
        public let title: String
        public let newNote: Bool
        public let autoEnterNewWhenEmpty: Bool
        public let terminalSender: RoomNoteTerminalSender?

        public init(
            access: RoomNotesAccess,
            title: String,
            newNote: Bool,
            autoEnterNewWhenEmpty: Bool = true,
            terminalSender: RoomNoteTerminalSender? = nil
        ) {
            self.access = access
            self.title = title
            self.newNote = newNote
            self.autoEnterNewWhenEmpty = autoEnterNewWhenEmpty
            self.terminalSender = terminalSender
        }
    }

    public struct PendingHostChoice: Identifiable {
        public let id = UUID()
        public let roomName: String
        public let options: [WorkspaceRoomNotesHostOption]
        private let finish: (WorkspaceRoomNotesHostOption?) -> Void

        public init(
            roomName: String,
            options: [WorkspaceRoomNotesHostOption],
            finish: @escaping (WorkspaceRoomNotesHostOption?) -> Void
        ) {
            self.roomName = roomName
            self.options = options
            self.finish = finish
        }

        public func resolve(_ option: WorkspaceRoomNotesHostOption?) {
            finish(option)
        }
    }

    public var presentation: Presentation?
    public var pendingHostChoice: PendingHostChoice?

    public var isPresented: Bool {
        presentation != nil
    }

    public init() { }

    public func present(_ presentation: Presentation) {
        self.presentation = presentation
    }

    public func dismiss() {
        let choice = pendingHostChoice
        pendingHostChoice = nil
        choice?.resolve(nil)
        presentation = nil
    }

    public func chooseHost(
        roomName: String,
        options: [WorkspaceRoomNotesHostOption]
    ) async -> WorkspaceRoomNotesHostOption? {
        await withCheckedContinuation { continuation in
            var resumed = false
            pendingHostChoice = PendingHostChoice(roomName: roomName, options: options) { [weak self] selected in
                guard !resumed else { return }
                resumed = true
                self?.pendingHostChoice = nil
                continuation.resume(returning: selected)
            }
        }
    }
}

public extension RoomNotesAccess {
    static func isWriteOperation(_ operation: ManageRoomNotes.Operation) -> Bool {
        switch operation {
        case .save,
             .saveContent,
             .savePatch,
             .writeChunk,
             .setCompleted,
             .setStatus,
             .setReminderDate,
             .setPinned,
             .delete,
             .importChunk,
             .importLegacy:
            true
        case .list,
             .catalog,
             .content,
             .thumbnail,
             .synchronize,
             .readChanges,
             .read,
             .pinPromotionSource,
             .unpinPromotionSource:
            false
        }
    }

    /// Wraps a unified `WorkspaceRoom` whose `notesHostID` may still be `nil`.
    /// Read operations return empty immediately without claiming or locking any Host;
    /// `resolveForFirstWrite` runs ONLY when the first real write mutation executes.
    static func deferredWorkspaceRoom(
        currentFixedAccess: @escaping @MainActor () -> RoomNotesAccess?,
        resolveForFirstWrite: @escaping @MainActor () async throws -> RoomNotesAccess
    ) -> Self {
        let emptyRevision = UUID()
        func resolve(for operation: ManageRoomNotes.Operation) async throws -> RoomNotesAccess? {
            if let existing = currentFixedAccess() {
                return existing
            }
            guard isWriteOperation(operation) else {
                return nil
            }
            return try await resolveForFirstWrite()
        }
        return RoomNotesAccess(
            revision: { currentFixedAccess()?.revision() ?? emptyRevision },
            isAvailable: { currentFixedAccess()?.isAvailable() ?? true },
            supportsImages: { currentFixedAccess()?.supportsImages() ?? true },
            supportsCompletion: { currentFixedAccess()?.supportsCompletion() ?? true },
            supportsStatus: { currentFixedAccess()?.supportsStatus() ?? true },
            supportsDates: { currentFixedAccess()?.supportsDates() ?? true },
            supportsPinning: { currentFixedAccess()?.supportsPinning() ?? true },
            cachedCatalog: { currentFixedAccess()?.cachedCatalog() },
            invalidateCatalog: { currentFixedAccess()?.invalidateCatalog() },
            update: { operation, known in
                guard let access = try await resolve(for: operation) else {
                    return ([], emptyRevision)
                }
                return try await access.update(operation, known)
            },
            load: { operation in
                guard let access = try await resolve(for: operation) else {
                    return ([], emptyRevision)
                }
                return try await access.load(operation)
            },
            loadBatch: { operations in
                let needsWrite = operations.contains(where: isWriteOperation)
                let access: RoomNotesAccess? = if let existing = currentFixedAccess() {
                    existing
                } else if needsWrite {
                    try await resolveForFirstWrite()
                } else {
                    nil
                }
                guard let access else {
                    return ([], emptyRevision)
                }
                if let batch = access.loadBatch {
                    return try await batch(operations)
                }
                var latest: LoadedCatalog = ([], nil)
                for op in operations {
                    latest = try await access.load(op)
                }
                return latest
            },
            content: { summary in
                guard let access = currentFixedAccess() else {
                    throw RoomNotesWire.Failure("This note is no longer available.")
                }
                return try await access.content(summary)
            },
            thumbnail: { summary in
                guard let access = currentFixedAccess() else { return nil }
                return try await access.thumbnail(summary)
            },
            perform: { operation in
                guard let access = try await resolve(for: operation) else {
                    return []
                }
                return try await access.perform(operation)
            }
        )
    }
}

public extension EnvironmentValues {
    @Entry var roomNotesSheetPresenter: RoomNotesSheetPresenter?
}
