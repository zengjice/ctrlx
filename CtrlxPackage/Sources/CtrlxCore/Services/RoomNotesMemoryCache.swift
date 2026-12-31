import CtrlxNetworking
import Dependencies
import Foundation
import Observation

/// A bounded, connection-local cache, never a second persistent notes archive.
@MainActor
@Observable
final public class RoomNotesMemoryCache {
    /// Increments whenever cached Room note catalogs are written, invalidated, or reset
    /// so toolbar badges refresh reactively without extra network requests.
    public private(set) var catalogVersion = 0

    @ObservationIgnored private static let maximumBodies = 32
    @ObservationIgnored private static let maximumPreviews = 64
    @ObservationIgnored private static let maximumCatalogs = 32
    @ObservationIgnored private static let maximumConcurrentThumbnails = 2
    private struct Body {
        package let roomID: UUID
        package let note: RoomNote
        package let contentID: String
        package var bytes: Int {
            note.text.utf8.count + note.content.images.reduce(0) { $0 + $1.data.count }
        }
    }

    private struct Preview {
        package let roomID: UUID
        package let id: UUID
        package let imageID: String
        package let image: RoomNoteImage?
    }

    private struct Catalog {
        package let roomID: UUID
        package let revision: UUID
        package let summaries: [RoomNoteSummary]
    }

    private struct ThumbnailWaiter {
        package let id: UUID
        package let continuation: CheckedContinuation<Void, any Error>
    }

    @ObservationIgnored private var bodies: [Body] = []
    @ObservationIgnored private var previews: [Preview] = []
    @ObservationIgnored private var catalogs: [Catalog] = []
    @ObservationIgnored private var activeThumbnails: Set<UUID> = []
    @ObservationIgnored private var thumbnailWaiters: [ThumbnailWaiter] = []
    @ObservationIgnored package private(set) var epoch = UUID()
    @ObservationIgnored @Dependency(RoomNoteThumbnailClient.self) private var thumbnails

    public init() { }

    /// Non-mutating catalog lookup for reactive badge rendering.
    public func peekCatalog(roomID: UUID, revision: UUID?) -> [RoomNoteSummary]? {
        _ = catalogVersion
        guard let revision else { return nil }
        return catalogs.first(where: { $0.roomID == roomID && $0.revision == revision })?.summaries
    }

    package func catalog(roomID: UUID, revision: UUID?) -> [RoomNoteSummary]? {
        guard let revision, let index = catalogs.firstIndex(where: { $0.roomID == roomID && $0.revision == revision }) else {
            return nil
        }
        let entry = catalogs.remove(at: index)
        catalogs.append(entry)
        return entry.summaries
    }

    package func rememberCatalog(_ summaries: [RoomNoteSummary], roomID: UUID, revision: UUID?) {
        guard let revision else { return }
        catalogs.removeAll { $0.roomID == roomID }
        while catalogs.count >= Self.maximumCatalogs {
            catalogs.removeFirst()
        }
        catalogs.append(.init(roomID: roomID, revision: revision, summaries: summaries))
        catalogVersion &+= 1
    }

    package func invalidateCatalog(roomID: UUID) {
        let before = catalogs.count
        catalogs.removeAll { $0.roomID == roomID }
        if catalogs.count != before {
            catalogVersion &+= 1
        }
    }

    package func withThumbnailSlot<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
        let expectedEpoch = epoch
        let slotID = UUID()
        try await acquireThumbnailSlot(slotID)
        defer { releaseThumbnailSlot(slotID) }
        try check(expectedEpoch)
        return try await operation()
    }

    private func acquireThumbnailSlot(_ id: UUID) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if activeThumbnails.count < Self.maximumConcurrentThumbnails {
                    activeThumbnails.insert(id)
                    continuation.resume()
                } else {
                    thumbnailWaiters.append(.init(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelThumbnailWaiter(id) }
        }
    }

    private func releaseThumbnailSlot(_ id: UUID) {
        guard activeThumbnails.remove(id) != nil else { return }
        while activeThumbnails.count < Self.maximumConcurrentThumbnails, !thumbnailWaiters.isEmpty {
            let next = thumbnailWaiters.removeFirst()
            activeThumbnails.insert(next.id)
            next.continuation.resume()
        }
    }

    private func cancelThumbnailWaiter(_ id: UUID) {
        guard let index = thumbnailWaiters.firstIndex(where: { $0.id == id }) else { return }
        thumbnailWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    package func note(_ summary: RoomNoteSummary, roomID: UUID) -> RoomNote? {
        guard let index = bodies.firstIndex(where: { $0.roomID == roomID && $0.note.id == summary.id && $0.contentID == summary.contentID }) else { return nil }
        let body = bodies.remove(at: index)
        bodies.append(body)
        return summary.restoring(body.note.content)
    }

    package func known(roomID: UUID) -> [RoomNote] {
        bodies.filter { $0.roomID == roomID }.map(\.note)
    }

    package func remember(_ notes: [RoomNote], roomID: UUID, epoch: UUID) async throws {
        let changed = notes.filter { note in !bodies.contains { $0.roomID == roomID && $0.note.id == note.id && $0.note.content == note.content } }
        let prepared = await RoomNotesCoding.summaries(changed)
        try check(epoch)
        // Host lists start with the newest notes. Admit them last so batch
        // eviction favors the front of the list.
        for (note, summary) in zip(changed, prepared).reversed() {
            bodies.removeAll { $0.roomID == roomID && $0.note.id == note.id }
            let entry = Body(roomID: roomID, note: note, contentID: summary.contentID)
            let budget = 64 * 1_024 * 1_024
            guard entry.bytes <= budget else { continue }
            while !bodies.isEmpty, bodies.count >= Self.maximumBodies || bodies.reduce(0, { $0 + $1.bytes }) + entry.bytes > budget {
                bodies.removeFirst()
            }
            bodies.append(entry)
        }
    }

    package func preview(_ summary: RoomNoteSummary, roomID: UUID) -> (image: RoomNoteImage?, cached: Bool) {
        guard let index = previews.firstIndex(where: { $0.roomID == roomID && $0.id == summary.id && $0.imageID == summary.imageID }) else { return (nil, false) }
        let entry = previews.remove(at: index)
        previews.append(entry)
        return (entry.image, true)
    }

    /// Preserve small previews before releasing legacy bodies. Interleave the
    /// Active and Done list fronts so either filter can use the bounded cache.
    package func preparePreviews(_ notes: [RoomNote], summaries: [RoomNoteSummary], roomID: UUID, epoch: UUID) async throws {
        var active = zip(notes, summaries).lazy.filter { !$0.0.isCompleted && $0.1.imageID != nil }.makeIterator()
        var done = zip(notes, summaries).lazy.filter { $0.0.isCompleted && $0.1.imageID != nil }.makeIterator()
        for index in 0..<Self.maximumPreviews {
            let next = index.isMultiple(of: 2) ? (active.next() ?? done.next()) : (done.next() ?? active.next())
            guard let (note, summary) = next, let image = note.content.images.first else { break }
            guard
                !bodies.contains(where: { $0.roomID == roomID && $0.note.id == note.id && $0.contentID == summary.contentID }),
                !preview(summary, roomID: roomID).cached else { continue }
            let rendered = await thumbnails.preview(image)
            try check(epoch)
            rememberPreview(rendered, summary: summary, roomID: roomID)
        }
    }

    package func rememberPreview(_ image: RoomNoteImage?, summary: RoomNoteSummary, roomID: UUID) {
        guard let imageID = summary.imageID else { return }
        previews.removeAll { $0.roomID == roomID && $0.id == summary.id }
        guard (image?.data.count ?? 0) <= 8 * 1_024 * 1_024 else { return }
        while !previews.isEmpty, previews.count >= Self.maximumPreviews || previews.reduce(0, { $0 + ($1.image?.data.count ?? 0) }) + (image?.data.count ?? 0) > 8 * 1_024 * 1_024 {
            previews.removeFirst()
        }
        previews.append(.init(roomID: roomID, id: summary.id, imageID: imageID, image: image))
    }

    package func reconcile(_ summaries: [RoomNoteSummary], roomID: UUID) {
        let versions = Dictionary(summaries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        bodies.removeAll { $0.roomID == roomID && versions[$0.note.id]?.contentID != $0.contentID }
        previews.removeAll { $0.roomID == roomID && versions[$0.id]?.imageID != $0.imageID }
    }

    package func check(_ epoch: UUID) throws {
        try Task.checkCancellation()
        guard self.epoch == epoch else { throw ViewerRelayClientError.notConnected }
    }

    package func reset() {
        epoch = UUID()
        bodies.removeAll()
        previews.removeAll()
        let hadCatalogs = !catalogs.isEmpty
        catalogs.removeAll()
        if hadCatalogs {
            catalogVersion &+= 1
        }
        activeThumbnails.removeAll()
        let waiters = thumbnailWaiters
        thumbnailWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(throwing: ViewerRelayClientError.notConnected)
        }
    }
}
