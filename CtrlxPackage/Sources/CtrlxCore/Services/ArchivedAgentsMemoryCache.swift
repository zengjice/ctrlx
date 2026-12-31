import CtrlxNetworking
import Foundation
import Observation

/// Bounded, connection-local cache for archived Agent tab pages on a Viewer.
/// Never acts as a second persistent archive; the owning Host remains authoritative.
@MainActor
@Observable
final public class ArchivedAgentsMemoryCache {
    /// Increments whenever cached pages are written, invalidated, or reset so UI badges
    /// and open sheets refresh reactively without extra network requests.
    public private(set) var catalogVersion = 0

    @ObservationIgnored private static let maximumRooms = 32

    private struct Entry {
        package let roomID: UUID
        package let page: ArchivedAgentsPage
    }

    @ObservationIgnored private var pages: [Entry] = []
    @ObservationIgnored package private(set) var epoch = UUID()

    public init() { }

    /// Non-mutating cached count lookup for reactive toolbar badges.
    public func peekCount(roomID: UUID, revision: UUID?) -> Int? {
        _ = catalogVersion
        guard let revision else { return nil }
        return pages.first(where: { $0.roomID == roomID && $0.page.revision == revision })?.page.totalCount
    }

    package func page(roomID: UUID, revision: UUID?) -> ArchivedAgentsPage? {
        guard let revision, let index = pages.firstIndex(where: { $0.roomID == roomID && $0.page.revision == revision }) else {
            return nil
        }
        let entry = pages.remove(at: index)
        pages.append(entry)
        return entry.page
    }

    package func rememberPage(_ page: ArchivedAgentsPage, roomID: UUID) {
        if page.offset == 0 {
            pages.removeAll { $0.roomID == roomID }
            while pages.count >= Self.maximumRooms {
                pages.removeFirst()
            }
            pages.append(.init(roomID: roomID, page: page))
            catalogVersion &+= 1
            return
        }

        guard let index = pages.firstIndex(where: { $0.roomID == roomID && $0.page.revision == page.revision }) else {
            return
        }
        let existing = pages.remove(at: index).page
        var merged = existing.entries
        let seenIDs = Set(merged.map(\.id))
        for item in page.entries where !seenIDs.contains(item.id) {
            merged.append(item)
        }
        let combined = ArchivedAgentsPage(
            revision: page.revision,
            entries: merged,
            offset: 0,
            totalCount: page.totalCount,
            hasMore: page.hasMore
        )
        pages.append(.init(roomID: roomID, page: combined))
        catalogVersion &+= 1
    }

    package func invalidate(roomID: UUID) {
        let before = pages.count
        pages.removeAll { $0.roomID == roomID }
        if pages.count != before {
            catalogVersion &+= 1
        }
    }

    package func check(_ epoch: UUID) throws {
        try Task.checkCancellation()
        guard self.epoch == epoch else { throw ViewerRelayClientError.notConnected }
    }

    package func reset() {
        epoch = UUID()
        let hadEntries = !pages.isEmpty
        pages.removeAll()
        if hadEntries {
            catalogVersion &+= 1
        }
    }
}
