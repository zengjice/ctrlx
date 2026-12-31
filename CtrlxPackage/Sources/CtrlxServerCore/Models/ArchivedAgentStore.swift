import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Observation

/// Host-private persisted record for an archived Agent tab.
/// `descriptor` stays strictly on the Host and is never serialized into Viewer summaries.
public struct ArchivedAgentRecord: Codable, Equatable, Identifiable, Sendable {
    public var summary: ArchivedAgentTabSummary
    public var descriptor: AgentResumeDescriptor
    /// Host-private title ownership marker (D6): `true` when the tab was
    /// eligible for automatic session title updates at archive time, `false`
    /// when locked/custom, `nil` for legacy pre-upgrade archives.
    public var autoFollowTitle: Bool?

    public var id: UUID {
        summary.id
    }

    public init(
        summary: ArchivedAgentTabSummary,
        descriptor: AgentResumeDescriptor,
        autoFollowTitle: Bool? = nil
    ) {
        self.summary = summary
        self.descriptor = descriptor
        self.autoFollowTitle = autoFollowTitle
    }
}

/// Unpublished archive batch staged before tmux closes a window/pane/session.
public struct PendingArchiveTransaction: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let targetKind: String
    public let targetPaneIDs: [UUID]
    public let serverID: String?
    public var records: [ArchivedAgentRecord]
    public var commitPending: Bool
    public let stagedAt: Date

    public init(
        id: UUID,
        targetKind: String,
        targetPaneIDs: [UUID],
        serverID: String?,
        records: [ArchivedAgentRecord],
        commitPending: Bool = false,
        stagedAt: Date
    ) {
        self.id = id
        self.targetKind = targetKind
        self.targetPaneIDs = targetPaneIDs
        self.serverID = serverID
        self.records = records
        self.commitPending = commitPending
        self.stagedAt = stagedAt
    }
}

/// Host-authoritative store for archived coding-agent tabs, keyed by stable Room UUID.
/// Supports two-phase close transactions so failed closes never leave ghost archives
/// and post-close commit failures retain crash-recoverable pending records.
@MainActor
@Observable
final package class ArchivedAgentStore {
    package static let currentSchemaVersion = 1

    private struct SchemaHeader: Decodable {
        package let version: Int
    }

    private struct ArchiveFile: Codable, Equatable, Sendable {
        package let version: Int
        package var records: [ArchivedAgentRecord]
        package var pendingTransactions: [PendingArchiveTransaction]
    }

    package enum StoreError: Error, LocalizedError, Equatable {
        case unreadableArchive(String)
        case persistenceFailed(String)
        case recordNotFound
        case invalidNote(String)

        package var errorDescription: String? {
            switch self {
            case let .unreadableArchive(message):
                message
            case let .persistenceFailed(message):
                "Could not save archived Agent tab: \(message)"
            case .recordNotFound:
                "This archived Agent tab no longer exists."
            case let .invalidNote(message):
                message
            }
        }
    }

    package private(set) var revision = UUID()
    package private(set) var isArchiveUnreadable = false
    package private(set) var issue: String?
    package private(set) var records: [ArchivedAgentRecord] = []
    package private(set) var pendingTransactions: [PendingArchiveTransaction] = []

    @ObservationIgnored package var onChange: (() -> Void)?
    @ObservationIgnored @Dependency(ArchivedAgentStorageClient.self) private var storage
    @ObservationIgnored @Dependency(\.date.now) private var now

    private let maxUnpinnedPerRoom: Int

    package init(maxUnpinnedPerRoom: Int = ArchivedAgentsWire.maxUnpinnedPerRoom) {
        self.maxUnpinnedPerRoom = max(1, maxUnpinnedPerRoom)
        loadFromDisk()
    }

    package var hasPendingRecoveryTransactions: Bool {
        !pendingTransactions.isEmpty
    }

    package func count(for roomID: UUID) -> Int {
        records.count { $0.summary.roomID == roomID }
    }

    package func record(roomID: UUID, id: UUID) -> ArchivedAgentRecord? {
        records.first { $0.summary.roomID == roomID && $0.summary.id == id }
    }

    package func allRecords() -> [ArchivedAgentRecord] {
        records
    }

    package func list(
        roomID: UUID,
        offset: Int = 0,
        limit: Int = ArchivedAgentsWire.defaultPageLimit,
        canResume: (String) -> Bool = { _ in true },
        canFork: (String) -> Bool = { _ in true }
    ) -> ArchivedAgentsPage {
        let clampedLimit = min(max(1, limit), ArchivedAgentsWire.maxPageLimit)
        let clampedOffset = max(0, offset)
        let roomEntries = sortedSummaries(
            from: records.filter { $0.summary.roomID == roomID },
            canResume: canResume,
            canFork: canFork
        )
        let total = roomEntries.count
        guard clampedOffset < total else {
            return ArchivedAgentsPage(revision: revision, entries: [], offset: clampedOffset, totalCount: total, hasMore: false)
        }
        let upper = min(total, clampedOffset + clampedLimit)
        let candidateSlice = Array(roomEntries[clampedOffset..<upper])
        let fitted = fitWithinPayloadBudget(candidateSlice, revision: revision, offset: clampedOffset, totalCount: total)
        let hasMore = clampedOffset + fitted.count < total
        return ArchivedAgentsPage(
            revision: revision,
            entries: fitted,
            offset: clampedOffset,
            totalCount: total,
            hasMore: hasMore
        )
    }

    package func search(
        query: String,
        limit: Int = ArchivedAgentsWire.maxSearchLimit,
        canResume: (String) -> Bool = { _ in true },
        canFork: (String) -> Bool = { _ in true }
    ) -> [ArchivedAgentTabSummary] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let clampedLimit = min(max(1, limit), ArchivedAgentsWire.maxSearchLimit)
        let matched = sortedSummaries(
            from: records.filter { $0.summary.matches(query: trimmed) },
            canResume: canResume,
            canFork: canFork
        )
        let prefix = Array(matched.prefix(clampedLimit))
        return fitSearchResultsWithinPayloadBudget(prefix, revision: revision)
    }

    // MARK: - Two-Phase Close Transactions

    /// Phase 1: durably stage pending archive records BEFORE closing tmux targets.
    /// Pending records are unpublished and never appear in `list` or `search`.
    package func stagePendingArchive(
        transactionID: UUID = UUID(),
        targetKind: String,
        targetPaneIDs: [UUID],
        serverID: String?,
        records incoming: [ArchivedAgentRecord]
    ) throws -> UUID {
        guard !incoming.isEmpty else { return transactionID }
        try ensureWritable()
        let transaction = PendingArchiveTransaction(
            id: transactionID,
            targetKind: targetKind,
            targetPaneIDs: targetPaneIDs,
            serverID: serverID,
            records: incoming,
            commitPending: false,
            stagedAt: now
        )
        var nextPending = pendingTransactions
        nextPending.removeAll { $0.id == transactionID }
        nextPending.append(transaction)
        try writeArchive(records: records, pendingTransactions: nextPending)
        pendingTransactions = nextPending
        return transactionID
    }

    /// Phase 2: promote a staged close transaction into published records AFTER tmux confirms closure.
    /// If disk persistence fails after tmux already closed, retains `commitPending = true` so
    /// recovery completes on the next write or Host restart without losing archived context.
    package func commitPendingArchive(transactionID: UUID) throws {
        guard let index = pendingTransactions.firstIndex(where: { $0.id == transactionID }) else { return }
        try ensureWritable()
        pendingTransactions[index].commitPending = true
        let staged = pendingTransactions[index].records
        var nextRecords = records
        var nextPending = pendingTransactions
        nextPending.remove(at: index)
        // Fold prior commitPending transactions in chronological order BEFORE the newer batch
        // so delayed retries never overwrite newer archives for the same conversation.
        foldDeferredCommitPending(from: &nextPending, into: &nextRecords)
        for record in staged {
            Self.upsert(record, into: &nextRecords, maxUnpinnedPerRoom: maxUnpinnedPerRoom)
        }
        do {
            try writeArchive(records: nextRecords, pendingTransactions: nextPending)
            records = nextRecords
            pendingTransactions = nextPending
            publishChange()
        } catch {
            // Keep pendingTransactions[index].commitPending == true in memory (and the Phase-1
            // pending transaction remains on disk) for deterministic recovery.
            throw error
        }
    }

    /// Aborts a staged close transaction when tmux close failed or was cancelled.
    package func rollbackPendingArchive(transactionID: UUID) {
        guard pendingTransactions.contains(where: { $0.id == transactionID }) else { return }
        guard !isArchiveUnreadable else { return }
        var nextPending = pendingTransactions
        nextPending.removeAll { $0.id == transactionID }
        do {
            try writeArchive(records: records, pendingTransactions: nextPending)
            pendingTransactions = nextPending
        } catch {
            // Leave on disk; startup reconciliation will verify live panes and discard if still alive.
        }
    }

    /// Reconciles surviving pending close transactions after restart or an uncertain close.
    /// - Commits transactions already marked `commitPending`.
    /// - When `isAuthoritativeSnapshot` is `true`, commits unconfirmed transactions whose
    ///   target panes are no longer live and discards those whose panes are still alive.
    /// - When `isAuthoritativeSnapshot` is `false`, keeps unconfirmed Phase-1 transactions
    ///   pending until an authoritative tmux snapshot arrives (preventing ghost archives).
    @discardableResult
    package func reconcilePendingTransactions(
        livePaneIDs: Set<UUID>,
        liveServerID: String?,
        isAuthoritativeSnapshot: Bool = true
    ) -> (committed: Int, rolledBack: Int) {
        guard !isArchiveUnreadable, !pendingTransactions.isEmpty else { return (0, 0) }
        var nextRecords = records
        var remaining: [PendingArchiveTransaction] = []
        var committed = 0
        var rolledBack = 0
        let ordered = pendingTransactions.sorted { lhs, rhs in
            if lhs.stagedAt != rhs.stagedAt {
                return lhs.stagedAt < rhs.stagedAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        for tx in ordered {
            if tx.commitPending {
                for record in tx.records {
                    Self.upsert(record, into: &nextRecords, maxUnpinnedPerRoom: maxUnpinnedPerRoom)
                }
                committed += 1
                continue
            }
            guard isAuthoritativeSnapshot else {
                remaining.append(tx)
                continue
            }
            let sameServer = tx.serverID != nil && tx.serverID == liveServerID
            let anyTargetStillAlive = sameServer && !tx.targetPaneIDs.isEmpty && tx.targetPaneIDs.contains { livePaneIDs.contains($0) }
            if !anyTargetStillAlive {
                for record in tx.records {
                    Self.upsert(record, into: &nextRecords, maxUnpinnedPerRoom: maxUnpinnedPerRoom)
                }
                committed += 1
            } else {
                rolledBack += 1
            }
        }
        guard committed > 0 || rolledBack > 0 else { return (0, 0) }
        do {
            try writeArchive(records: nextRecords, pendingTransactions: remaining)
            records = nextRecords
            pendingTransactions = remaining
            if committed > 0 {
                publishChange()
            }
            return (committed, rolledBack)
        } catch {
            // Keep commitPending set on transactions confirmed for commit, and preserve
            // undecided Phase-1 transactions untouched when the snapshot was non-authoritative.
            pendingTransactions = ordered.compactMap { tx in
                if tx.commitPending {
                    return tx
                }
                guard isAuthoritativeSnapshot else {
                    return tx
                }
                let sameServer = tx.serverID != nil && tx.serverID == liveServerID
                let anyTargetStillAlive = sameServer && !tx.targetPaneIDs.isEmpty && tx.targetPaneIDs.contains { livePaneIDs.contains($0) }
                if !anyTargetStillAlive {
                    var copy = tx
                    copy.commitPending = true
                    return copy
                }
                return nil
            }
            return (0, 0)
        }
    }

    /// Archives records for panes confirmed to have exited naturally (e.g. `exec agent` exited).
    @discardableResult
    package func archiveNaturalExit(_ incoming: [ArchivedAgentRecord]) -> Bool {
        guard !incoming.isEmpty, !isArchiveUnreadable else { return false }
        var nextRecords = records
        var nextPending = pendingTransactions
        foldDeferredCommitPending(from: &nextPending, into: &nextRecords)
        for record in incoming {
            Self.upsert(record, into: &nextRecords, maxUnpinnedPerRoom: maxUnpinnedPerRoom)
        }
        do {
            try writeArchive(records: nextRecords, pendingTransactions: nextPending)
            records = nextRecords
            pendingTransactions = nextPending
            publishChange()
            return true
        } catch {
            let fallback = PendingArchiveTransaction(
                id: UUID(),
                targetKind: "natural-exit",
                targetPaneIDs: [],
                serverID: nil,
                records: incoming,
                commitPending: true,
                stagedAt: now
            )
            pendingTransactions.append(fallback)
            return false
        }
    }

    @discardableResult
    private func foldDeferredCommitPending(
        from pending: inout [PendingArchiveTransaction],
        into records: inout [ArchivedAgentRecord]
    ) -> Bool {
        let deferred = pending
            .filter(\.commitPending)
            .sorted { lhs, rhs in
                if lhs.stagedAt != rhs.stagedAt {
                    return lhs.stagedAt < rhs.stagedAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        guard !deferred.isEmpty else { return false }
        for tx in deferred {
            for record in tx.records {
                Self.upsert(record, into: &records, maxUnpinnedPerRoom: maxUnpinnedPerRoom)
            }
        }
        pending.removeAll(where: \.commitPending)
        return true
    }

    // MARK: - User Mutations

    @discardableResult
    package func setPinned(roomID: UUID, id: UUID, pinned: Bool) throws -> ArchivedAgentTabSummary {
        try ensureWritable()
        var nextRecords = records
        var nextPending = pendingTransactions
        let hadDeferred = foldDeferredCommitPending(from: &nextPending, into: &nextRecords)
        guard let index = nextRecords.firstIndex(where: { $0.summary.roomID == roomID && $0.summary.id == id }) else {
            throw StoreError.recordNotFound
        }
        if nextRecords[index].summary.isPinned == pinned, !hadDeferred {
            return nextRecords[index].summary
        }
        nextRecords[index].summary.isPinned = pinned
        let updatedSummary = nextRecords[index].summary
        Self.enforceUnpinnedLimit(for: roomID, in: &nextRecords, maxUnpinnedPerRoom: maxUnpinnedPerRoom)
        try writeArchive(records: nextRecords, pendingTransactions: nextPending)
        records = nextRecords
        pendingTransactions = nextPending
        publishChange()
        return records.first(where: { $0.summary.roomID == roomID && $0.summary.id == id })?.summary ?? updatedSummary
    }

    @discardableResult
    package func setNote(roomID: UUID, id: UUID, note: String?) throws -> ArchivedAgentTabSummary {
        try ensureWritable()
        if let raw = note, raw.trimmingCharacters(in: .whitespacesAndNewlines).count > ArchivedAgentsWire.maxNoteChars {
            throw StoreError.invalidNote("Archive notes must be \(ArchivedAgentsWire.maxNoteChars) characters or fewer.")
        }
        var nextRecords = records
        var nextPending = pendingTransactions
        let hadDeferred = foldDeferredCommitPending(from: &nextPending, into: &nextRecords)
        guard let index = nextRecords.firstIndex(where: { $0.summary.roomID == roomID && $0.summary.id == id }) else {
            throw StoreError.recordNotFound
        }
        let normalized = ArchivedAgentsWire.normalizedOptional(note, limit: ArchivedAgentsWire.maxNoteChars)
        if nextRecords[index].summary.note == normalized, !hadDeferred {
            return nextRecords[index].summary
        }
        nextRecords[index].summary.note = normalized
        let updatedSummary = nextRecords[index].summary
        try writeArchive(records: nextRecords, pendingTransactions: nextPending)
        records = nextRecords
        pendingTransactions = nextPending
        publishChange()
        return updatedSummary
    }

    package func delete(roomID: UUID, id: UUID) throws {
        try ensureWritable()
        var nextRecords = records
        var nextPending = pendingTransactions
        foldDeferredCommitPending(from: &nextPending, into: &nextRecords)
        guard nextRecords.contains(where: { $0.summary.roomID == roomID && $0.summary.id == id }) else {
            throw StoreError.recordNotFound
        }
        nextRecords.removeAll { $0.summary.roomID == roomID && $0.summary.id == id }
        try writeArchive(records: nextRecords, pendingTransactions: nextPending)
        records = nextRecords
        pendingTransactions = nextPending
        publishChange()
    }

    /// Updates the stored `roomName` when a Room is renamed while preserving Room UUID isolation.
    package func updateRoomName(_ roomName: String, for roomID: UUID) {
        guard !isArchiveUnreadable, !roomName.isEmpty else { return }
        let bounded = ArchivedAgentsWire.bounded(roomName, limit: ArchivedAgentsWire.maxTitleChars)
        var nextRecords = records
        var nextPending = pendingTransactions
        let hadDeferred = foldDeferredCommitPending(from: &nextPending, into: &nextRecords)
        var changed = hadDeferred
        for index in nextRecords.indices where nextRecords[index].summary.roomID == roomID && nextRecords[index].summary.roomName != bounded {
            nextRecords[index].summary.roomName = bounded
            changed = true
        }
        for txIndex in nextPending.indices {
            for recordIndex in nextPending[txIndex].records.indices
                where nextPending[txIndex].records[recordIndex].summary.roomID == roomID
                && nextPending[txIndex].records[recordIndex].summary.roomName != bounded {
                nextPending[txIndex].records[recordIndex].summary.roomName = bounded
                changed = true
            }
        }
        guard changed else { return }
        do {
            try writeArchive(records: nextRecords, pendingTransactions: nextPending)
            records = nextRecords
            pendingTransactions = nextPending
            publishChange()
        } catch {
            // Non-fatal metadata update; next durable write will pick it up.
        }
    }

    // MARK: - Helpers

    private func loadFromDisk() {
        do {
            guard let data = try storage.load() else {
                records = []
                pendingTransactions = []
                isArchiveUnreadable = false
                issue = nil
                return
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let header = try decoder.decode(SchemaHeader.self, from: data)
            guard header.version == Self.currentSchemaVersion else {
                isArchiveUnreadable = true
                issue = "Saved archived Agent tabs use an unsupported version (\(header.version)). The existing file was kept untouched."
                return
            }
            let file = try decoder.decode(ArchiveFile.self, from: data)
            records = file.records
            pendingTransactions = file.pendingTransactions
            isArchiveUnreadable = false
            issue = nil
        } catch {
            isArchiveUnreadable = true
            issue = "Saved archived Agent tabs could not be read. The existing file was kept untouched. \(error.localizedDescription)"
        }
    }

    private func ensureWritable() throws {
        if isArchiveUnreadable {
            throw StoreError.unreadableArchive(issue ?? "Saved archived Agent tabs could not be read.")
        }
    }

    private func writeArchive(records: [ArchivedAgentRecord], pendingTransactions: [PendingArchiveTransaction]) throws {
        let payload = ArchiveFile(
            version: Self.currentSchemaVersion,
            records: records,
            pendingTransactions: pendingTransactions
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            let data = try encoder.encode(payload)
            try storage.save(data)
        } catch {
            throw StoreError.persistenceFailed(error.localizedDescription)
        }
    }

    private func publishChange() {
        revision = UUID()
        onChange?()
    }

    private func sortedSummaries(
        from list: [ArchivedAgentRecord],
        canResume: (String) -> Bool,
        canFork: (String) -> Bool
    ) -> [ArchivedAgentTabSummary] {
        list
            .sorted { lhs, rhs in
                if lhs.summary.isPinned != rhs.summary.isPinned {
                    return lhs.summary.isPinned && !rhs.summary.isPinned
                }
                if lhs.summary.archivedAt != rhs.summary.archivedAt {
                    return lhs.summary.archivedAt > rhs.summary.archivedAt
                }
                return lhs.summary.id.uuidString < rhs.summary.id.uuidString
            }
            .map { record in
                var summary = record.summary
                summary.canResume = canResume(summary.pluginID)
                summary.canFork = canFork(summary.pluginID)
                return summary
            }
    }

    private func fitWithinPayloadBudget(
        _ entries: [ArchivedAgentTabSummary],
        revision: UUID,
        offset: Int,
        totalCount: Int
    ) -> [ArchivedAgentTabSummary] {
        guard !entries.isEmpty else { return [] }
        var slice = entries
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        while slice.count > 1 {
            let page = ArchivedAgentsPage(revision: revision, entries: slice, offset: offset, totalCount: totalCount, hasMore: true)
            if let data = try? encoder.encode(ArchivedAgentsReply.page(page)), data.count <= ArchivedAgentsWire.maximumMessageBytes {
                return slice
            }
            slice.removeLast()
        }
        return slice
    }

    private func fitSearchResultsWithinPayloadBudget(
        _ entries: [ArchivedAgentTabSummary],
        revision: UUID
    ) -> [ArchivedAgentTabSummary] {
        guard !entries.isEmpty else { return [] }
        var slice = entries
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        while slice.count > 1 {
            if
                let data = try? encoder.encode(ArchivedAgentsReply.searchResults(revision: revision, entries: slice)),
                data.count <= ArchivedAgentsWire.maximumMessageBytes {
                return slice
            }
            slice.removeLast()
        }
        return slice
    }

    private static func upsert(
        _ incoming: ArchivedAgentRecord,
        into records: inout [ArchivedAgentRecord],
        maxUnpinnedPerRoom: Int
    ) {
        if
            let index = records.firstIndex(where: {
                $0.summary.roomID == incoming.summary.roomID
                    && $0.summary.pluginID == incoming.summary.pluginID
                    && $0.summary.sessionID == incoming.summary.sessionID
            }) {
            let existing = records.remove(at: index)
            let incomingIsNewer = incoming.summary.archivedAt >= existing.summary.archivedAt
            let newer = incomingIsNewer ? incoming : existing
            let older = incomingIsNewer ? existing : incoming
            let mergedSummary = ArchivedAgentTabSummary(
                id: existing.summary.id,
                roomID: newer.summary.roomID,
                roomName: newer.summary.roomName,
                pluginID: newer.summary.pluginID,
                providerID: newer.summary.providerID ?? older.summary.providerID,
                sessionID: newer.summary.sessionID,
                title: newer.summary.title,
                projectPath: newer.summary.projectPath,
                gitBranch: newer.summary.gitBranch ?? older.summary.gitBranch,
                firstPromptPreview: newer.summary.firstPromptPreview ?? older.summary.firstPromptPreview,
                lastReplyPreview: newer.summary.lastReplyPreview ?? older.summary.lastReplyPreview,
                note: newer.summary.note ?? older.summary.note,
                forkedFromTitle: newer.summary.forkedFromTitle ?? older.summary.forkedFromTitle,
                forkedFromSessionID: newer.summary.forkedFromSessionID ?? older.summary.forkedFromSessionID,
                isPinned: existing.summary.isPinned || incoming.summary.isPinned,
                archivedAt: newer.summary.archivedAt,
                lastActiveAt: max(existing.summary.lastActiveAt, incoming.summary.lastActiveAt),
                canResume: newer.summary.canResume,
                canFork: newer.summary.canFork
            )
            records.insert(
                ArchivedAgentRecord(
                    summary: mergedSummary,
                    descriptor: newer.descriptor,
                    autoFollowTitle: newer.autoFollowTitle ?? older.autoFollowTitle
                ),
                at: 0
            )
        } else {
            records.insert(incoming, at: 0)
        }
        enforceUnpinnedLimit(for: incoming.summary.roomID, in: &records, maxUnpinnedPerRoom: maxUnpinnedPerRoom)
    }

    private static func enforceUnpinnedLimit(
        for roomID: UUID,
        in records: inout [ArchivedAgentRecord],
        maxUnpinnedPerRoom: Int
    ) {
        let unpinned = records.filter { $0.summary.roomID == roomID && !$0.summary.isPinned }
        guard unpinned.count > maxUnpinnedPerRoom else { return }
        let sortedOldestFirst = unpinned.sorted { lhs, rhs in
            if lhs.summary.archivedAt != rhs.summary.archivedAt {
                return lhs.summary.archivedAt < rhs.summary.archivedAt
            }
            return lhs.summary.id.uuidString < rhs.summary.id.uuidString
        }
        let overflowCount = unpinned.count - maxUnpinnedPerRoom
        let evictedIDs = Set(sortedOldestFirst.prefix(overflowCount).map(\.id))
        records.removeAll { evictedIDs.contains($0.id) }
    }
}
