import CtrlxCore
import CtrlxNetworking
import Foundation

/// Hashing, image decoding and JSON encoding must not block terminal input on the UI actor.
package actor RoomNotesReadCache {
    package struct Diagnostics: Equatable, Sendable {
        package let identityScopeCount: Int
        package let identityNoteCount: Int
        package let cachedEntryCount: Int
        package let cachedEntryBytes: Int
        package let identityDigestComputations: Int
    }

    private struct Entry {
        package let key: String
        package let cacheRevision: UUID?
        package let contentToken: UUID?
        package let data: Data
        package var bytes: Int {
            data.count
        }
    }

    private struct IdentityEntry {
        package let contentToken: UUID
        package let contentID: String
        package let imageID: String?
    }

    private static let maximumIdentityScopes = 64

    private var entries: [Entry] = []
    private var identitiesByScope: [RoomNoteScope: [UUID: IdentityEntry]] = [:]
    private var identityScopeOrder: [RoomNoteScope] = []
    private var identityDigestComputations = 0

    package var diagnostics: Diagnostics {
        .init(
            identityScopeCount: identitiesByScope.count,
            identityNoteCount: identitiesByScope.values.reduce(0) { $0 + $1.count },
            cachedEntryCount: entries.count,
            cachedEntryBytes: entries.reduce(0) { $0 + $1.bytes },
            identityDigestComputations: identityDigestComputations
        )
    }

    package func summaries(
        for notes: [RoomNote],
        scope: RoomNoteScope,
        contentTokens: [UUID: UUID]
    ) -> [RoomNoteSummary] {
        let roomCache = identitiesByScope[scope] ?? [:]
        var nextCache: [UUID: IdentityEntry] = [:]
        nextCache.reserveCapacity(notes.count)
        let result = notes.map { note -> RoomNoteSummary in
            let token = contentTokens[note.id]
            if let token, let cached = roomCache[note.id], cached.contentToken == token {
                nextCache[note.id] = cached
                return RoomNoteSummary(note, contentID: cached.contentID, imageID: cached.imageID)
            }
            identityDigestComputations += 1
            let identity = note.content.summaryIdentity()
            if let token {
                nextCache[note.id] = .init(
                    contentToken: token,
                    contentID: identity.contentID,
                    imageID: identity.imageID
                )
            }
            return RoomNoteSummary(note, contentID: identity.contentID, imageID: identity.imageID)
        }
        storeIdentities(nextCache, for: scope)
        return result
    }

    package func catalog(
        _ notes: [RoomNote],
        scope: RoomNoteScope,
        cacheRevision: UUID,
        contentTokens: [UUID: UUID]
    ) throws -> Data {
        let key = "catalog:\(scope.hostID ?? "local"):\(scope.roomID):\(cacheRevision)"
        if let cached = cached(key) {
            return cached.data
        }
        let data = try encoder().encode(summaries(for: notes, scope: scope, contentTokens: contentTokens))
        store(.init(key: key, cacheRevision: cacheRevision, contentToken: nil, data: data))
        return data
    }

    package func verifyContent(
        _ content: RoomNoteContent,
        id: String,
        noteID: UUID,
        scope: RoomNoteScope,
        contentToken: UUID?
    ) -> Bool {
        if
            let contentToken,
            let cached = identitiesByScope[scope]?[noteID],
            cached.contentToken == contentToken {
            return cached.contentID == id
        }
        return content.contentID == id
    }

    package func verifyImage(
        _ image: RoomNoteImage,
        id: String,
        noteID: UUID,
        scope: RoomNoteScope,
        contentToken: UUID?
    ) -> Bool {
        if
            let contentToken,
            let cached = identitiesByScope[scope]?[noteID],
            cached.contentToken == contentToken {
            return cached.imageID == id
        }
        return image.contentID == id
    }

    package func content(
        _ content: RoomNoteContent,
        id: String,
        noteID: UUID,
        scope: RoomNoteScope,
        contentToken: UUID?
    ) throws -> Data {
        let key = "content:\(contentToken?.uuidString ?? "anon"):\(id)"
        if let contentToken, let cached = cached(key), cached.contentToken == contentToken {
            return cached.data
        }
        guard verifyContent(content, id: id, noteID: noteID, scope: scope, contentToken: contentToken) else {
            throw RoomNotesWire.Failure("This note changed. Reopen it from the notes list.")
        }
        let data = try encoder().encode(content)
        store(.init(key: key, cacheRevision: nil, contentToken: contentToken, data: data))
        return data
    }

    package func thumbnail(
        _ image: RoomNoteImage,
        id: String,
        noteID: UUID,
        scope: RoomNoteScope,
        contentToken: UUID?
    ) async throws -> RoomNoteImage? {
        let key = "thumbnail:\(id)"
        guard verifyImage(image, id: id, noteID: noteID, scope: scope, contentToken: contentToken) else {
            throw RoomNotesWire.Failure("This note image changed. Refresh Notes to try again.")
        }
        if let cached = cached(key) {
            return cached.data.isEmpty ? nil : .init(data: cached.data, format: .jpeg)
        }
        let data = await image.makePreview()?.data ?? Data()
        try Task.checkCancellation()
        store(.init(key: key, cacheRevision: nil, contentToken: nil, data: data))
        return data.isEmpty ? nil : .init(data: data, format: .jpeg)
    }

    package func evict(
        staleTokensByScope: [RoomNoteScope: Set<UUID>],
        staleRevisions: Set<UUID>
    ) {
        var allStaleTokens: Set<UUID> = []
        for (scope, staleTokens) in staleTokensByScope where !staleTokens.isEmpty {
            allStaleTokens.formUnion(staleTokens)
            guard var roomCache = identitiesByScope[scope] else { continue }
            roomCache = roomCache.filter { !staleTokens.contains($0.value.contentToken) }
            if roomCache.isEmpty {
                identitiesByScope.removeValue(forKey: scope)
                identityScopeOrder.removeAll { $0 == scope }
            } else {
                identitiesByScope[scope] = roomCache
            }
        }
        guard !allStaleTokens.isEmpty || !staleRevisions.isEmpty else { return }
        entries.removeAll { entry in
            if let cacheRevision = entry.cacheRevision, staleRevisions.contains(cacheRevision) {
                return true
            }
            if let contentToken = entry.contentToken, allStaleTokens.contains(contentToken) {
                return true
            }
            return false
        }
    }

    package func clear() {
        entries.removeAll()
        identitiesByScope.removeAll()
        identityScopeOrder.removeAll()
    }

    private func storeIdentities(_ cache: [UUID: IdentityEntry], for scope: RoomNoteScope) {
        identityScopeOrder.removeAll { $0 == scope }
        if cache.isEmpty {
            identitiesByScope.removeValue(forKey: scope)
            return
        }
        identitiesByScope[scope] = cache
        identityScopeOrder.append(scope)
        while identityScopeOrder.count > Self.maximumIdentityScopes {
            let evicted = identityScopeOrder.removeFirst()
            identitiesByScope.removeValue(forKey: evicted)
        }
    }

    private func cached(_ key: String) -> Entry? {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry
    }

    private func store(_ entry: Entry) {
        let budget = 64 * 1_024 * 1_024
        entries.removeAll { $0.key == entry.key }
        guard entry.bytes <= budget else { return }
        while !entries.isEmpty, entries.count >= 32 || entries.reduce(0, { $0 + $1.bytes }) + entry.bytes > budget {
            entries.removeFirst()
        }
        entries.append(entry)
    }

    private func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
