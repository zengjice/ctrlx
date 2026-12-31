import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation
import Observation

/// Local notes follow a persistent room across tabs, renames and workbench windows.
package struct RoomNoteScope: Codable, Hashable, Sendable {
    package let hostID: String?
    package let roomID: UUID

    package init(hostID: String?, roomID: UUID) {
        self.hostID = hostID
        self.roomID = roomID
    }
}

package typealias AgentNote = RoomNote

@MainActor @Observable
final package class AgentNotesStore {
    private struct RoomCatalog {
        package let revision = UUID()
        package let rooms: Set<UUID>
    }

    fileprivate struct ExternalPromotionPins: Equatable, Sendable {
        package var hasLegacyPin = false
        package var pinIDs: Set<UUID> = []

        package var isEmpty: Bool {
            !hasLegacyPin && pinIDs.isEmpty
        }

        package func contains(_ pinID: UUID?) -> Bool {
            if let pinID {
                return pinIDs.contains(pinID)
            }
            return hasLegacyPin
        }

        package mutating func insert(_ pinID: UUID?) -> Bool {
            if let pinID {
                return pinIDs.insert(pinID).inserted
            }
            if hasLegacyPin {
                return false
            }
            hasLegacyPin = true
            return true
        }

        package mutating func remove(_ pinID: UUID?) -> Bool {
            if let pinID {
                return pinIDs.remove(pinID) != nil
            }
            guard hasLegacyPin else { return false }
            hasLegacyPin = false
            return true
        }

        package mutating func formUnion(_ other: Self) {
            hasLegacyPin = hasLegacyPin || other.hasLegacyPin
            pinIDs.formUnion(other.pinIDs)
        }
    }

    fileprivate struct PersistedPromotionPin: Codable, Equatable, Sendable {
        package let sourceKey: String
        package var legacy: Bool?
        package var pinIDs: [UUID]?
    }

    fileprivate struct Collection: Codable, Sendable {
        package let scope: RoomNoteScope
        package var notes: [AgentNote]
        package var importedIDs: Set<UUID>?
        package var workspaceSourceKey: String?
        package var workspaceSourceKeys: [String]?
        package var externalPromotedSourceKey: String?
        package var externalPromotedSourceKeys: [String]?
        package var externalPromotedSourcePins: [PersistedPromotionPin]?
    }

    fileprivate struct LegacyScope: Codable, Hashable, Sendable {
        package let hostID: String?
        package let paneID: UUID
    }

    fileprivate struct LegacyCollection: Codable, Sendable {
        package let scope: LegacyScope
        package var notes: [AgentNote]
    }

    private struct LegacyArchive: Decodable {
        package var collections: [LegacyCollection]
    }

    private struct ArchiveVersion: Decodable {
        package let version: Int
    }

    fileprivate struct Archive: Codable, Sendable {
        package let version: Int
        package var collections: [Collection]
        package var pendingPaneCollections: [LegacyCollection]?
    }

    fileprivate struct DecodedState: Equatable, Sendable {
        package var collections: [RoomNoteScope: [AgentNote]]
        package var importedIDs: [RoomNoteScope: Set<UUID>]
        package var pendingPaneNotes: [LegacyScope: [AgentNote]]
        package var workspaceSourceKeys: [RoomNoteScope: Set<String>] = [:]
        package var externalPromotedSourceKeys: [RoomNoteScope: [String: ExternalPromotionPins]] = [:]

        package static let empty = Self(
            collections: [:],
            importedIDs: [:],
            pendingPaneNotes: [:],
            workspaceSourceKeys: [:],
            externalPromotedSourceKeys: [:]
        )
    }

    fileprivate enum LoadOutcome: Sendable {
        case loaded(state: DecodedState, pendingLegacyCleanup: Data?)
        case failed(String)
    }

    fileprivate struct PinnedLegacyPaneTarget: Codable, Sendable, Equatable {
        package let scope: LegacyScope
        package let roomID: UUID
    }

    private struct PendingReconcile: Equatable {
        package var rooms: Set<UUID>
        /// First unambiguous `paneID -> roomID` mapping observed for pending legacy pane notes.
        package var firstPaneRooms: [UUID: UUID]
        /// Unified `WorkspaceRoom` IDs owned by this Host under `workspaceSourceKey`.
        package var workspaceRoomIDs: Set<UUID> = []
        /// Active Room source/account key (e.g. `"relay:<accountID>"` or `"local:<hostID>"`).
        /// Reconcile never prunes collections tagged with a different source key.
        package var workspaceSourceKey: String?
        /// False when unified Room metadata is offline, switching accounts, or not yet loaded,
        /// preventing incomplete catalogs from pruning synced Room notes.
        package var allowPruning: Bool
    }

    fileprivate struct NoteFragmentKey: Hashable, Sendable {
        package let id: UUID
        package let contentToken: UUID
        package let text: String
        package let createdAt: Date
        package let updatedAt: Date
        package let completedAt: Date?
        package let status: RoomNoteStatus?
        package let pendingAcceptanceAt: Date?
        package let reminderDateKey: String?
        package let pinnedAt: Date?
        package let hasRichContent: Bool
    }

    private struct MutationPlan: Equatable {
        package let collections: [RoomNoteScope: [AgentNote]]
        package let pending: [LegacyScope: [AgentNote]]
        package let imports: [RoomNoteScope: Set<UUID>]
        package var workspaceSourceKeys: [RoomNoteScope: Set<String>]?
        package var externalPromotedSourceKeys: [RoomNoteScope: [String: ExternalPromotionPins]]?
        package var changedScopes: Set<RoomNoteScope>?
        package var mutatedNoteID: UUID?
        package var contentMutated = true
    }

    private struct TokenResolution {
        package let tokensByScope: [RoomNoteScope: [UUID: UUID]]
        package let staleTokensByScope: [RoomNoteScope: Set<UUID>]
        package let staleRevisions: Set<UUID>
        package let changedScopes: Set<RoomNoteScope>
    }

    private struct Snapshot {
        package let scope: RoomNoteScope
        package let revision: UUID
        package let data: Data
        package var lastRead: Date
    }

    private struct ImportKey: Hashable {
        package let senderID: String
        package let transferID: UUID
    }

    private struct PendingImport {
        package let scope: RoomNoteScope
        package let total: Int
        package let contentWrite: Bool
        package var data: Data
        package var lastWrite: Date
    }

    @ObservationIgnored private var snapshots: [RoomNoteScope: Snapshot] = [:]
    @ObservationIgnored private var changeSnapshots: [ImportKey: Snapshot] = [:]
    @ObservationIgnored private var pendingImports: [ImportKey: PendingImport] = [:]
    @ObservationIgnored private var roomRevisions: [RoomNoteScope: UUID] = [:]
    @ObservationIgnored private var noteContentTokens: [RoomNoteScope: [UUID: UUID]] = [:]
    @ObservationIgnored private var pendingCacheSyncTask: Task<Void, Never>?
    @ObservationIgnored private var cacheSyncSequence: UInt64 = 0
    @ObservationIgnored private let emptyRoomRevision = UUID()
    @ObservationIgnored private let readCache = RoomNotesReadCache()
    @ObservationIgnored private let persistenceWriter = RoomNotesPersistenceWriter()
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingMutationTail: Task<Void, Never>?
    @ObservationIgnored private var activeReconcileTask: Task<Void, Never>?
    @ObservationIgnored private var activeReconcileTasks: [String?: Task<Void, Never>] = [:]
    @ObservationIgnored private var inFlightReconcileBatch: [String?: PendingReconcile] = [:]
    @ObservationIgnored private var mutationSequence: UInt64 = 0
    @ObservationIgnored private var reconcileSequences: [String?: UInt64] = [:]
    @ObservationIgnored private var pendingReconciles: [String?: PendingReconcile] = [:]
    @ObservationIgnored private var pinnedLegacyPaneTargets: [LegacyScope: UUID] = [:]
    @ObservationIgnored private var reconcileScheduled = false
    @ObservationIgnored private var diskDivergedFromMemory = false
    /// Distinguishes an unreadable/future archive on disk (never overwrite) from
    /// retryable write failures during reconciliation or rollback (R11, R19).
    package private(set) var isArchiveUnreadable = false
    /// Legacy `UserDefaults` bytes waiting to be cleared once a deferred disk save succeeds.
    /// Cleared only when `preferences.data(Self.storageKey)` still matches byte-for-byte.
    @ObservationIgnored private var pendingLegacyCleanupData: Data?

    package static let storageKey = "agentNotes.v1"
    package static let legacyPaneTargetsKey = "agentNotes.legacyPaneTargets.v1"
    package private(set) var isLoaded: Bool
    /// True only when saved notes were loaded cleanly (false while loading or when
    /// the saved archive could not be read, so callers never mistake missing data for empty).
    package var hasReadableCatalog: Bool {
        isLoaded && !isArchiveUnreadable
    }

    package private(set) var revision = UUID()
    package private(set) var issue: String?
    @ObservationIgnored package var onChange: (() -> Void)?
    @ObservationIgnored package var onLoadCompleted: (() -> Void)?
    @ObservationIgnored private var importedIDs: [RoomNoteScope: Set<UUID>] = [:]
    @ObservationIgnored private var workspaceSourceKeys: [RoomNoteScope: Set<String>] = [:]
    @ObservationIgnored private var externalPromotedSourceKeys: [RoomNoteScope: [String: ExternalPromotionPins]] = [:]
    /// Tokenized in-flight promotion pins registered synchronously before any persistence `await`
    /// so a concurrent last-pane-exit `reconcile` cannot prune existing notes before the pin
    /// commits to disk (#11).
    @ObservationIgnored private var inFlightExternalPromotedPins: [RoomNoteScope: [(id: UUID, sourceKey: String, pinID: UUID?)]] = [:]
    private var collections: [RoomNoteScope: [AgentNote]] = [:]
    private var pendingPaneNotes: [LegacyScope: [AgentNote]] = [:]
    @ObservationIgnored private var roomCatalogs: [String?: RoomCatalog] = [:]
    @ObservationIgnored @Dependency(PreferencesService.self) private var preferences
    @ObservationIgnored @Dependency(RoomNotesStorageClient.self) private var storage
    @ObservationIgnored @Dependency(\.date.now) private var now

    package init(loadsAsynchronously: Bool = false) {
        if loadsAsynchronously {
            self.isLoaded = false
            let storage = self.storage
            let preferences = self.preferences
            let writer = persistenceWriter
            let task = Task { @MainActor [weak self] in
                let outcome = await writer.loadAndMigrate(
                    storage: storage,
                    preferences: preferences,
                    storageKey: Self.storageKey
                )
                guard let self else { return }
                self.applyLoadOutcome(outcome, notify: true)
                self.scheduleFragmentCachePrewarmIfNeeded()
            }
            self.loadTask = task
            self.pendingMutationTail = task
            mutationSequence &+= 1
        } else {
            self.isLoaded = true
            let outcome = Self.performLoadAndMigrate(
                storage: storage,
                preferences: preferences,
                storageKey: Self.storageKey
            )
            applyLoadOutcome(outcome, notify: false)
        }
    }

    package func ensureLoaded() async {
        await loadTask?.value
    }

    package var serializedMutationSequenceForTesting: UInt64 {
        mutationSequence
    }

    package func flushPersistence() async {
        await loadTask?.value
        while let tail = pendingMutationTail {
            let target = mutationSequence
            await tail.value
            if mutationSequence == target {
                break
            }
        }
        await flushReadCacheSync()
    }

    package func readCacheDiagnostics() async -> RoomNotesReadCache.Diagnostics {
        await flushReadCacheSync()
        return await readCache.diagnostics
    }

    private func applyLoadOutcome(_ outcome: LoadOutcome, notify: Bool) {
        switch outcome {
        case let .loaded(state, pendingLegacyCleanup):
            if
                notify,
                !collections.isEmpty
                    || !importedIDs.isEmpty
                    || !pendingPaneNotes.isEmpty
                    || !externalPromotedSourceKeys.isEmpty {
                let current = DecodedState(
                    collections: collections,
                    importedIDs: importedIDs,
                    pendingPaneNotes: pendingPaneNotes,
                    workspaceSourceKeys: workspaceSourceKeys,
                    externalPromotedSourceKeys: externalPromotedSourceKeys
                )
                applyLoadedState(Self.merge(state, with: current))
            } else {
                applyLoadedState(state)
            }
            pendingLegacyCleanupData = pendingLegacyCleanup
            isArchiveUnreadable = false
            issue = nil
            // Restore any pinned legacy pane targets saved during an earlier failed migration (R15).
            restorePersistedLegacyPaneTargets()
            // Pin any first unambiguous legacy pane mappings captured before initial load completed (R15),
            // and drop ordinary non-legacy panes from pending reconcile maps once loaded (R20).
            var pinnedAny = false
            for (hostID, pending) in pendingReconciles {
                var filtered: [UUID: UUID] = [:]
                for scope in pendingPaneNotes.keys where scope.hostID == hostID {
                    if pinnedLegacyPaneTargets[scope] == nil, let target = pending.firstPaneRooms[scope.paneID] {
                        pinnedLegacyPaneTargets[scope] = target
                        pinnedAny = true
                    }
                    if let target = pinnedLegacyPaneTargets[scope] {
                        filtered[scope.paneID] = target
                    }
                }
                pendingReconciles[hostID] = PendingReconcile(
                    rooms: pending.rooms,
                    firstPaneRooms: filtered,
                    workspaceRoomIDs: pending.workspaceRoomIDs,
                    workspaceSourceKey: pending.workspaceSourceKey,
                    allowPruning: pending.allowPruning
                )
            }
            if pinnedAny {
                persistPinnedLegacyPaneTargets()
            }
        case let .failed(message):
            collections = [:]
            importedIDs = [:]
            workspaceSourceKeys = [:]
            externalPromotedSourceKeys = [:]
            pendingPaneNotes = [:]
            roomRevisions = [:]
            noteContentTokens = [:]
            scheduleReadCacheSync { await $0.clear() }
            pendingLegacyCleanupData = nil
            isArchiveUnreadable = true
            issue = message
        }
        isLoaded = true
        if notify {
            if !collections.isEmpty || !importedIDs.isEmpty || !pendingPaneNotes.isEmpty {
                revision = UUID()
                onChange?()
            } else {
                onLoadCompleted?()
            }
        }
    }

    fileprivate nonisolated static func performLoadAndMigrate(
        storage: RoomNotesStorageClient,
        preferences: PreferencesService,
        storageKey: String
    ) -> LoadOutcome {
        let fileData: Data?
        do {
            fileData = try storage.load()
        } catch {
            return .failed("Saved notes could not be read. The original data has been kept. \(error.localizedDescription)")
        }
        let legacyData = preferences.data(storageKey)
        do {
            switch (fileData, legacyData) {
            case (nil, nil):
                return .loaded(state: .empty, pendingLegacyCleanup: nil)

            case let (nil, legacy?):
                let state = try Self.decodeArchive(legacy)
                // Migrate validated legacy UserDefaults bytes to disk once, and
                // clear UserDefaults only after the atomic file write succeeds.
                if (try? storage.save(legacy)) != nil {
                    preferences.setData(nil, storageKey)
                    return .loaded(state: state, pendingLegacyCleanup: nil)
                }
                return .loaded(state: state, pendingLegacyCleanup: legacy)

            case let (file?, nil):
                let state = try Self.decodeArchive(file)
                return .loaded(state: state, pendingLegacyCleanup: nil)

            case let (file?, legacy?):
                let fileState = try Self.decodeArchive(file)
                if legacy == file {
                    preferences.setData(nil, storageKey)
                    return .loaded(state: fileState, pendingLegacyCleanup: nil)
                }
                let legacyState = try Self.decodeArchive(legacy)
                let merged = Self.merge(fileState, with: legacyState)
                let archive = try Self.makeArchive(
                    collections: merged.collections,
                    pending: merged.pendingPaneNotes,
                    imports: merged.importedIDs,
                    workspaceSourceKeys: merged.workspaceSourceKeys,
                    externalPromotedSourceKeys: merged.externalPromotedSourceKeys
                )
                let encoded = try archive.map { try JSONEncoder().encode($0) }
                if (try? storage.save(encoded)) != nil {
                    preferences.setData(nil, storageKey)
                    return .loaded(state: merged, pendingLegacyCleanup: nil)
                }
                return .loaded(state: merged, pendingLegacyCleanup: legacy)
            }
        } catch {
            return .failed("Saved notes could not be read. The original data has been kept. \(error.localizedDescription)")
        }
    }

    private func scheduleFragmentCachePrewarmIfNeeded() {
        let hasRichNotes = collections.values.contains { notes in
            notes.contains { $0.richContent != nil }
        }
        guard hasRichNotes else { return }
        let snapshotCollections = collections
        let snapshotTokens = noteContentTokens
        let writer = persistenceWriter
        Task.detached(priority: .utility) {
            await writer.prewarm(collections: snapshotCollections, contentTokens: snapshotTokens)
        }
    }

    private func applyLoadedState(_ state: DecodedState) {
        let staleTokensByScope = noteContentTokens.mapValues { Set($0.values) }
        let staleRevisions = Set(roomRevisions.values)
        collections = state.collections
        importedIDs = state.importedIDs
        workspaceSourceKeys = state.workspaceSourceKeys
        externalPromotedSourceKeys = state.externalPromotedSourceKeys
        pendingPaneNotes = state.pendingPaneNotes
        roomRevisions = Dictionary(uniqueKeysWithValues: state.collections.keys.map { ($0, UUID()) })
        var tokensByScope: [RoomNoteScope: [UUID: UUID]] = [:]
        for (scope, notes) in state.collections {
            var tokens: [UUID: UUID] = [:]
            tokens.reserveCapacity(notes.count)
            for note in notes {
                tokens[note.id] = UUID()
            }
            tokensByScope[scope] = tokens
        }
        noteContentTokens = tokensByScope
        if !staleTokensByScope.isEmpty || !staleRevisions.isEmpty {
            scheduleReadCacheSync {
                await $0.evict(staleTokensByScope: staleTokensByScope, staleRevisions: staleRevisions)
            }
        }
    }

    private func contentTokens(for scope: RoomNoteScope) -> [UUID: UUID] {
        noteContentTokens[scope] ?? [:]
    }

    private func contentToken(for noteID: UUID, in scope: RoomNoteScope) -> UUID? {
        noteContentTokens[scope]?[noteID]
    }

    private func scheduleReadCacheSync(_ operation: @escaping @Sendable (RoomNotesReadCache) async -> Void) {
        let previous = pendingCacheSyncTask
        let cache = readCache
        cacheSyncSequence &+= 1
        pendingCacheSyncTask = Task {
            await previous?.value
            await operation(cache)
        }
    }

    private func flushReadCacheSync() async {
        while let syncTask = pendingCacheSyncTask {
            let target = cacheSyncSequence
            await syncTask.value
            if cacheSyncSequence == target {
                break
            }
        }
    }

    private func roomRevision(for scope: RoomNoteScope) -> UUID {
        guard collections[scope] != nil else { return emptyRoomRevision }
        if let existing = roomRevisions[scope] {
            return existing
        }
        let created = UUID()
        roomRevisions[scope] = created
        return created
    }

    private nonisolated static func decodeArchive(_ data: Data) throws -> DecodedState {
        let decoder = JSONDecoder()
        let version = try decoder.decode(ArchiveVersion.self, from: data).version
        let archive: Archive
        switch version {
        case 1:
            let legacy = try decoder.decode(LegacyArchive.self, from: data)
            archive = Archive(version: 2, collections: [], pendingPaneCollections: legacy.collections)
        case 2,
             3,
             4,
             5,
             6,
             7:
            archive = try decoder.decode(Archive.self, from: data)
        default:
            throw NoteError("These notes were saved by a newer version of CtrlX.")
        }
        var decodedCollections: [RoomNoteScope: [AgentNote]] = [:]
        var decodedImports: [RoomNoteScope: Set<UUID>] = [:]
        var decodedSourceKeys: [RoomNoteScope: Set<String>] = [:]
        var decodedExternalPromotedSourceKeys: [RoomNoteScope: [String: ExternalPromotionPins]] = [:]
        var decodedPending: [LegacyScope: [AgentNote]] = [:]
        var seenScopes: Set<RoomNoteScope> = []
        for collection in archive.collections {
            guard
                seenScopes.insert(collection.scope).inserted,
                Set(collection.notes.map(\.id)).count == collection.notes.count else {
                throw NoteError("The saved notes contain duplicate entries.")
            }
            if !collection.notes.isEmpty {
                decodedCollections[collection.scope] = collection.notes
            }
            decodedImports[collection.scope] = collection.importedIDs
            var ownerKeys = Set<String>()
            if let sourceKey = collection.workspaceSourceKey, !sourceKey.isEmpty {
                ownerKeys.insert(sourceKey)
            }
            for sourceKey in collection.workspaceSourceKeys ?? [] where !sourceKey.isEmpty {
                ownerKeys.insert(sourceKey)
            }
            if !ownerKeys.isEmpty {
                decodedSourceKeys[collection.scope] = ownerKeys
            }
            var bySource: [String: ExternalPromotionPins] = [:]
            if let externalKey = collection.externalPromotedSourceKey, !externalKey.isEmpty {
                _ = bySource[externalKey, default: ExternalPromotionPins()].insert(nil)
            }
            for externalKey in collection.externalPromotedSourceKeys ?? [] where !externalKey.isEmpty {
                _ = bySource[externalKey, default: ExternalPromotionPins()].insert(nil)
            }
            for persisted in collection.externalPromotedSourcePins ?? [] where !persisted.sourceKey.isEmpty {
                var pins = bySource[persisted.sourceKey, default: ExternalPromotionPins()]
                if persisted.legacy == true {
                    _ = pins.insert(nil)
                }
                for pinID in persisted.pinIDs ?? [] {
                    _ = pins.insert(pinID)
                }
                if !pins.isEmpty {
                    bySource[persisted.sourceKey] = pins
                }
            }
            if !bySource.isEmpty {
                decodedExternalPromotedSourceKeys[collection.scope] = bySource
            }
        }
        for collection in archive.pendingPaneCollections ?? [] {
            guard
                decodedPending[collection.scope] == nil,
                Set(collection.notes.map(\.id)).count == collection.notes.count else {
                throw NoteError("The saved notes contain duplicate entries.")
            }
            decodedPending[collection.scope] = collection.notes
        }
        return DecodedState(
            collections: decodedCollections,
            importedIDs: decodedImports,
            pendingPaneNotes: decodedPending,
            workspaceSourceKeys: decodedSourceKeys,
            externalPromotedSourceKeys: decodedExternalPromotedSourceKeys
        )
    }

    private nonisolated static func merge(_ primary: DecodedState, with secondary: DecodedState) -> DecodedState {
        var mergedCollections = primary.collections
        for (scope, otherNotes) in secondary.collections {
            mergedCollections[scope] = mergeNotes(mergedCollections[scope] ?? [], with: otherNotes)
        }
        var mergedImports = primary.importedIDs
        for (scope, otherIDs) in secondary.importedIDs {
            if let existing = mergedImports[scope] {
                mergedImports[scope] = existing.union(otherIDs)
            } else {
                mergedImports[scope] = otherIDs
            }
        }
        var mergedSourceKeys = primary.workspaceSourceKeys
        for (scope, otherKeys) in secondary.workspaceSourceKeys {
            mergedSourceKeys[scope, default: []].formUnion(otherKeys)
        }
        var mergedExternalPromotedSourceKeys = primary.externalPromotedSourceKeys
        for (scope, otherBySource) in secondary.externalPromotedSourceKeys {
            var mergedBySource = mergedExternalPromotedSourceKeys[scope] ?? [:]
            for (sourceKey, otherPins) in otherBySource {
                mergedBySource[sourceKey, default: ExternalPromotionPins()].formUnion(otherPins)
            }
            if !mergedBySource.isEmpty {
                mergedExternalPromotedSourceKeys[scope] = mergedBySource
            }
        }
        var mergedPending = primary.pendingPaneNotes
        for (scope, otherNotes) in secondary.pendingPaneNotes {
            mergedPending[scope] = mergeNotes(mergedPending[scope] ?? [], with: otherNotes)
        }
        return DecodedState(
            collections: mergedCollections,
            importedIDs: mergedImports,
            pendingPaneNotes: mergedPending,
            workspaceSourceKeys: mergedSourceKeys,
            externalPromotedSourceKeys: mergedExternalPromotedSourceKeys
        )
    }

    private nonisolated static func mergeNotes(_ primary: [AgentNote], with secondary: [AgentNote]) -> [AgentNote] {
        var byID: [UUID: AgentNote] = [:]
        for note in primary {
            byID[note.id] = note
        }
        for note in secondary {
            if let existing = byID[note.id] {
                if note.updatedAt > existing.updatedAt {
                    byID[note.id] = note
                }
            } else {
                byID[note.id] = note
            }
        }
        let sorted = byID.values.sorted {
            if $0.updatedAt != $1.updatedAt {
                return $0.updatedAt > $1.updatedAt
            }
            return $0.id.uuidString < $1.id.uuidString
        }
        return Self.orderedNotes(sorted)
    }

    /// Keeps pinned non-completed notes first (most recently pinned first, breaking
    /// ties by existing order) while preserving the relative order of all other notes.
    private nonisolated static func orderedNotes(_ notes: [AgentNote]) -> [AgentNote] {
        guard notes.contains(where: \.isPinned) else { return notes }
        let indexed = Array(notes.enumerated())
        let pinned = indexed
            .filter { $0.element.isPinned }
            .sorted { lhs, rhs in
                let lhsPin = lhs.element.pinnedAt ?? .distantPast
                let rhsPin = rhs.element.pinnedAt ?? .distantPast
                if lhsPin != rhsPin {
                    return lhsPin > rhsPin
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
        let rest = indexed
            .filter { !$0.element.isPinned }
            .map(\.element)
        return pinned + rest
    }

    package func notes(for scope: RoomNoteScope) -> [AgentNote] {
        collections[scope] ?? []
    }

    /// True when `scope` already holds published notes or has pending legacy pane
    /// notes pinned to it awaiting background migration persistence (R15).
    package func hasNotesOrPendingMigration(for scope: RoomNoteScope) -> Bool {
        if !(collections[scope]?.isEmpty ?? true) {
            return true
        }
        return hasPendingLegacyMigration(for: scope)
    }

    /// True while `paneID` still has unpersisted legacy pane notes whose migration
    /// to a Room UUID has not yet been durably written to disk (R15).
    package func hasPendingLegacyMigration(forPaneID paneID: UUID, hostID: String? = nil) -> Bool {
        !(pendingPaneNotes[LegacyScope(hostID: hostID, paneID: paneID)]?.isEmpty ?? true)
    }

    private func hasPendingLegacyMigration(for scope: RoomNoteScope) -> Bool {
        pendingPaneNotes.contains { legacyScope, notes in
            legacyScope.hostID == scope.hostID
                && !notes.isEmpty
                && pinnedLegacyPaneTargets[legacyScope] == scope.roomID
        }
    }

    /// Waits for initial load and any confirmed pending migration targeting `scope`
    /// without chasing unrelated later writes or other Rooms on the same Host (R17, R20).
    package func legacyNotesReadyForImport(for scope: RoomNoteScope) async throws -> [AgentNote] {
        await ensureLoaded()
        while
            issue == nil,
            hasPendingLegacyMigration(for: scope),
            let task = activeReconcileTasks[scope.hostID] {
            let target = reconcileSequences[scope.hostID] ?? 0
            await task.value
            if (reconcileSequences[scope.hostID] ?? 0) == target {
                break
            }
        }
        if let issue {
            throw NoteError(issue)
        }
        return notes(for: scope)
    }

    /// A captured editor remains valid until a later confirmed catalog closes its room.
    package func availability(for scope: RoomNoteScope) -> @MainActor () -> Bool {
        let openedAt = roomCatalogs[scope.hostID]?.revision
        return { [weak self] in
            guard let catalog = self?.roomCatalogs[scope.hostID] else { return true }
            return catalog.revision == openedAt || catalog.rooms.contains(scope.roomID)
        }
    }

    package func reconcile(_ state: SessionStateMessage) {
        guard
            state.hasAuthoritativePaneSnapshot == true, state.workspaceIdentity != nil,
            state.paneStates.values.allSatisfy({ $0.workspaceIdentity != nil }) else { return }
        reconcile(
            hostID: state.pairId, livePanes: state.paneStates.values.compactMap(\.workspaceIdentity),
            resourceRoomIDs: Set(state.independentResources?.rooms.map(\.id) ?? [])
        )
    }

    @discardableResult
    package func save(_ text: String, id: UUID? = nil, for scope: RoomNoteScope) throws -> UUID? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var notes = notes(for: scope)
        let note: AgentNote
        if let id {
            guard let index = notes.firstIndex(where: { $0.id == id }) else { throw NoteError("This note was deleted. Open the notes list again.") }
            guard notes[index].richContent == nil else { throw NoteError("Update CtrlX to edit notes with images.") }
            if notes[index].isPinned {
                notes[index].text = text
                notes[index].updatedAt = now
                note = notes[index]
            } else {
                var existing = notes.remove(at: index)
                existing.text = text
                existing.updatedAt = now
                note = existing
                notes.insert(note, at: 0)
            }
        } else {
            note = .init(id: UUID(), text: text, createdAt: now, updatedAt: now)
            notes.insert(note, at: 0)
        }
        var updated = collections
        updated[scope] = Self.orderedNotes(notes)
        try commit(updated)
        return note.id
    }

    package func delete(_ id: UUID, for scope: RoomNoteScope) throws {
        var updated = collections
        updated[scope]?.removeAll { $0.id == id }
        if updated[scope]?.isEmpty == true {
            updated.removeValue(forKey: scope)
        }
        try commit(updated)
    }

    /// Records an owning unified Room source/account key for `scope` without overwriting
    /// other independent Primary Hosts' ownership tags (#11).
    package func tagWorkspaceSource(_ sourceKey: String?, for scope: RoomNoteScope) {
        guard let sourceKey, !sourceKey.isEmpty else { return }
        workspaceSourceKeys[scope, default: []].insert(sourceKey)
    }

    /// True when `scope` was explicitly pinned via cross-Host external promotion for
    /// `ownerKey`. Ordinary `workspaceSourceKeys` tags never grant external access (#11).
    package func hasExternalPromotedWorkspaceSource(for scope: RoomNoteScope, matching ownerKey: String? = nil) -> Bool {
        if let ownerKey, !ownerKey.isEmpty {
            if externalPromotedSourceKeys[scope]?[ownerKey]?.isEmpty == false {
                return true
            }
            if inFlightExternalPromotedPins[scope]?.contains(where: { $0.sourceKey == ownerKey }) == true {
                return true
            }
            return false
        }
        if let recorded = externalPromotedSourceKeys[scope], recorded.values.contains(where: { !$0.isEmpty }) {
            return true
        }
        if let inFlight = inFlightExternalPromotedPins[scope], !inFlight.isEmpty {
            return true
        }
        return false
    }

    /// Returns all Room IDs on `hostID` that currently hold a persisted or in-flight promotion
    /// protection pin under `sourceKey` (#11).
    package func promotedRoomIDs(forSourceKey sourceKey: String, hostID: String? = nil) -> Set<UUID> {
        guard !sourceKey.isEmpty else { return [] }
        var result: Set<UUID> = []
        for (scope, bySource) in externalPromotedSourceKeys where scope.hostID == hostID {
            if bySource[sourceKey]?.isEmpty == false {
                result.insert(scope.roomID)
            }
        }
        for (scope, entries) in inFlightExternalPromotedPins where scope.hostID == hostID {
            if entries.contains(where: { $0.sourceKey == sourceKey }) {
                result.insert(scope.roomID)
            }
        }
        return result
    }

    /// Durably persists promotion ownership `(sourceKey, pinID)` for `scope` so a Host retains
    /// and continues serving promoted Room Notes across last-pane exits, account switches, and
    /// restarts (#11). Supports multiple independent Primary Host owners and per-attempt `pinID`
    /// tokens so a delayed rollback from another device or an earlier failed attempt can never
    /// remove a newer promotion's pin.
    /// Returns `true` when this call newly inserted `(sourceKey, pinID)`, or `false` if already present.
    @discardableResult
    package func pinExternalWorkspaceSource(_ sourceKey: String, pinID: UUID? = nil, for scope: RoomNoteScope) async throws -> Bool {
        let trimmed = sourceKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NoteError("Missing Room storage source key for Notes protection.")
        }
        let pinToken = UUID()
        inFlightExternalPromotedPins[scope, default: []].append((id: pinToken, sourceKey: trimmed, pinID: pinID))
        defer {
            if var entries = inFlightExternalPromotedPins[scope] {
                entries.removeAll { $0.id == pinToken }
                if entries.isEmpty {
                    inFlightExternalPromotedPins.removeValue(forKey: scope)
                } else {
                    inFlightExternalPromotedPins[scope] = entries
                }
            }
        }
        return try await withSerializedMutation {
            await ensureLoaded()
            if !pendingReconciles.isEmpty || diskDivergedFromMemory {
                await drainPendingReconciles()
            }
            for _ in 0..<4 {
                if externalPromotedSourceKeys[scope]?[trimmed]?.contains(pinID) == true {
                    return false
                }
                var nextExternalKeys = externalPromotedSourceKeys
                var bySource = nextExternalKeys[scope] ?? [:]
                var pins = bySource[trimmed] ?? ExternalPromotionPins()
                guard pins.insert(pinID) else {
                    return false
                }
                bySource[trimmed] = pins
                nextExternalKeys[scope] = bySource
                let plan = MutationPlan(
                    collections: collections,
                    pending: pendingPaneNotes,
                    imports: importedIDs,
                    workspaceSourceKeys: workspaceSourceKeys,
                    externalPromotedSourceKeys: nextExternalKeys,
                    changedScopes: [scope]
                )
                if try await persistAndPublish(plan) {
                    return true
                }
            }
            throw NoteError("Could not persist Notes protection before promotion. Try promoting again.")
        }
    }

    /// Removes ONLY the matching `(sourceKey, pinID)` token from promotion ownership pins for
    /// `scope` (used to roll back a single failed promotion attempt without disturbing other
    /// devices, newer promotion attempts, or other Primary Hosts) (#11).
    package func unpinExternalWorkspaceSource(_ sourceKey: String, pinID: UUID? = nil, for scope: RoomNoteScope) async throws {
        let trimmed = sourceKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try await withSerializedMutation {
            await ensureLoaded()
            if !pendingReconciles.isEmpty || diskDivergedFromMemory {
                await drainPendingReconciles()
            }
            for _ in 0..<4 {
                guard
                    var bySource = externalPromotedSourceKeys[scope],
                    var pins = bySource[trimmed],
                    pins.remove(pinID) else { return }
                var nextExternalKeys = externalPromotedSourceKeys
                if pins.isEmpty {
                    bySource.removeValue(forKey: trimmed)
                } else {
                    bySource[trimmed] = pins
                }
                if bySource.isEmpty {
                    nextExternalKeys.removeValue(forKey: scope)
                } else {
                    nextExternalKeys[scope] = bySource
                }
                let plan = MutationPlan(
                    collections: collections,
                    pending: pendingPaneNotes,
                    imports: importedIDs,
                    workspaceSourceKeys: workspaceSourceKeys,
                    externalPromotedSourceKeys: nextExternalKeys,
                    changedScopes: [scope]
                )
                if try await persistAndPublish(plan) {
                    return
                }
            }
            throw NoteError("Could not clear provisional Notes protection.")
        }
    }

    private func isProtectedByOtherWorkspaceSource(
        _ scope: RoomNoteScope,
        activeSourceKey: String?,
        sourceKeys: [RoomNoteScope: Set<String>],
        externalSourceKeys: [RoomNoteScope: [String: ExternalPromotionPins]]
    ) -> Bool {
        if let inFlight = inFlightExternalPromotedPins[scope], !inFlight.isEmpty {
            return true
        }
        if
            let bySource = externalSourceKeys[scope],
            bySource.contains(where: { key, pins in !key.isEmpty && key != activeSourceKey && !pins.isEmpty }) {
            return true
        }
        if
            let ownerKeys = sourceKeys[scope],
            ownerKeys.contains(where: { !$0.isEmpty && $0 != activeSourceKey }) {
            return true
        }
        return false
    }

    /// Only call with a complete, current room catalog; disconnects are not closes.
    /// Pass `allowPruning: false` whenever unified Room metadata is still initializing,
    /// switching accounts, or offline so synced Room Notes owned by this Host are never pruned.
    package func reconcile(
        hostID: String?,
        livePanes: [WorkspacePaneIdentity],
        resourceRoomIDs: Set<UUID> = [],
        workspaceRoomIDs: Set<UUID> = [],
        workspaceSourceKey: String? = nil,
        allowPruning: Bool = true
    ) {
        var rooms = Set(livePanes.map(\.sessionID)).union(resourceRoomIDs).union(workspaceRoomIDs)
        if !allowPruning {
            for scope in collections.keys where scope.hostID == hostID {
                rooms.insert(scope.roomID)
            }
            for scope in importedIDs.keys where scope.hostID == hostID {
                rooms.insert(scope.roomID)
            }
        }
        let incomingPaneRooms = Self.unambiguousPaneRooms(from: livePanes)
        pruneTransfers()
        if allowPruning {
            snapshots = snapshots.filter {
                $0.key.hostID != hostID
                    || rooms.contains($0.key.roomID)
                    || isProtectedByOtherWorkspaceSource(
                        $0.key,
                        activeSourceKey: workspaceSourceKey,
                        sourceKeys: workspaceSourceKeys,
                        externalSourceKeys: externalPromotedSourceKeys
                    )
            }
            pendingImports = pendingImports.filter {
                $0.value.scope.hostID != hostID
                    || rooms.contains($0.value.scope.roomID)
                    || isProtectedByOtherWorkspaceSource(
                        $0.value.scope,
                        activeSourceKey: workspaceSourceKey,
                        sourceKeys: workspaceSourceKeys,
                        externalSourceKeys: externalPromotedSourceKeys
                    )
            }
        }

        if roomCatalogs[hostID]?.rooms != rooms {
            roomCatalogs[hostID] = RoomCatalog(rooms: rooms)
        }

        // Pin each legacy pane's first unambiguous target room so a later tab move
        // before persistence finishes cannot redirect migration to another Room (R15).
        var addedNewPaneTarget = false
        if isLoaded {
            for scope in pendingPaneNotes.keys where scope.hostID == hostID {
                if pinnedLegacyPaneTargets[scope] == nil, let target = incomingPaneRooms[scope.paneID] {
                    pinnedLegacyPaneTargets[scope] = target
                    addedNewPaneTarget = true
                }
            }
            if addedNewPaneTarget {
                persistPinnedLegacyPaneTargets()
            }
        }

        var mergedPaneRooms = pendingReconciles[hostID]?.firstPaneRooms ?? [:]
        if !isLoaded {
            for (paneID, roomID) in incomingPaneRooms where mergedPaneRooms[paneID] == nil {
                mergedPaneRooms[paneID] = roomID
                addedNewPaneTarget = true
            }
        } else {
            for scope in pendingPaneNotes.keys where scope.hostID == hostID {
                if mergedPaneRooms[scope.paneID] == nil, let target = pinnedLegacyPaneTargets[scope] {
                    mergedPaneRooms[scope.paneID] = target
                }
            }
        }

        let candidate = PendingReconcile(
            rooms: rooms,
            firstPaneRooms: mergedPaneRooms,
            workspaceRoomIDs: workspaceRoomIDs,
            workspaceSourceKey: workspaceSourceKey,
            allowPruning: allowPruning
        )
        // If an active reconcile drain is already processing this exact catalog for `hostID`,
        // avoid queueing a redundant task behind unrelated later writes (R20).
        if
            isLoaded,
            reconcileScheduled,
            pendingReconciles[hostID] == nil,
            inFlightReconcileBatch[hostID] == candidate,
            !diskDivergedFromMemory {
            return
        }

        let hasCollectionsToPrune = allowPruning && collections.keys.contains { scope in
            scope.hostID == hostID
                && !rooms.contains(scope.roomID)
                && !isProtectedByOtherWorkspaceSource(
                    scope,
                    activeSourceKey: workspaceSourceKey,
                    sourceKeys: workspaceSourceKeys,
                    externalSourceKeys: externalPromotedSourceKeys
                )
        }
        let hasImportsToPrune = allowPruning && importedIDs.keys.contains { scope in
            scope.hostID == hostID
                && !rooms.contains(scope.roomID)
                && !isProtectedByOtherWorkspaceSource(
                    scope,
                    activeSourceKey: workspaceSourceKey,
                    sourceKeys: workspaceSourceKeys,
                    externalSourceKeys: externalPromotedSourceKeys
                )
        }
        let hasSourceKeysToPrune = allowPruning && workspaceSourceKeys.contains { scope, keys in
            guard scope.hostID == hostID, !rooms.contains(scope.roomID) else { return false }
            if let workspaceSourceKey, !workspaceSourceKey.isEmpty, keys.contains(workspaceSourceKey) {
                return true
            }
            return !isProtectedByOtherWorkspaceSource(
                scope,
                activeSourceKey: workspaceSourceKey,
                sourceKeys: workspaceSourceKeys,
                externalSourceKeys: externalPromotedSourceKeys
            )
        }
        let hasExternalPromotedToPrune = allowPruning && externalPromotedSourceKeys.contains { scope, bySource in
            guard scope.hostID == hostID, !rooms.contains(scope.roomID) else { return false }
            if let workspaceSourceKey, !workspaceSourceKey.isEmpty, bySource[workspaceSourceKey] != nil {
                return true
            }
            return !isProtectedByOtherWorkspaceSource(
                scope,
                activeSourceKey: workspaceSourceKey,
                sourceKeys: workspaceSourceKeys,
                externalSourceKeys: externalPromotedSourceKeys
            )
        }
        let hasSourceTagsToStamp: Bool = if let workspaceSourceKey, !workspaceSourceKey.isEmpty, !workspaceRoomIDs.isEmpty {
            collections.keys.contains { scope in
                scope.hostID == hostID
                    && workspaceRoomIDs.contains(scope.roomID)
                    && workspaceSourceKeys[scope]?.contains(workspaceSourceKey) != true
            }
        } else {
            false
        }
        let hasPendingLegacyForHost = !isLoaded ? false : pendingPaneNotes.keys.contains { scope in
            scope.hostID == hostID && pinnedLegacyPaneTargets[scope] != nil
        }
        // Skip scheduling persistence when the directory neither changes persisted notes nor heals disk (R13).
        let needsPersistence = !isLoaded
            || pendingReconciles[hostID] != nil
            || addedNewPaneTarget
            || hasPendingLegacyForHost
            || hasCollectionsToPrune
            || hasImportsToPrune
            || hasSourceKeysToPrune
            || hasExternalPromotedToPrune
            || hasSourceTagsToStamp
            || diskDivergedFromMemory

        guard needsPersistence else { return }

        pendingReconciles[hostID] = candidate
        scheduleReconcilePersistence(for: hostID)
    }

    private static func unambiguousPaneRooms(from livePanes: [WorkspacePaneIdentity]) -> [UUID: UUID] {
        Dictionary(grouping: livePanes, by: \.paneID).compactMapValues { identities -> UUID? in
            let paneSessionIDs = Set(identities.map(\.sessionID))
            return paneSessionIDs.count == 1 ? paneSessionIDs.first : nil
        }
    }

    private func scheduleReconcilePersistence(for hostID: String?) {
        reconcileSequences[hostID, default: 0] &+= 1
        if reconcileScheduled, let current = activeReconcileTask {
            activeReconcileTasks[hostID] = current
            return
        }
        reconcileScheduled = true
        let previous = pendingMutationTail
        mutationSequence &+= 1
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            // Keep `reconcileScheduled` true through the entire drain so updates
            // arriving mid-drain are absorbed by this task instead of spawning a
            // redundant trailing task behind unrelated local writes (R20).
            defer { self.reconcileScheduled = false }
            await self.drainPendingReconciles()
        }
        pendingMutationTail = task
        activeReconcileTask = task
        activeReconcileTasks[hostID] = task
    }

    private func mergePendingReconcile(_ incoming: PendingReconcile, into existing: PendingReconcile?) -> PendingReconcile {
        var merged = existing?.firstPaneRooms ?? [:]
        for (paneID, roomID) in incoming.firstPaneRooms where merged[paneID] == nil {
            merged[paneID] = roomID
        }
        return PendingReconcile(
            rooms: incoming.rooms,
            firstPaneRooms: merged,
            workspaceRoomIDs: incoming.workspaceRoomIDs,
            workspaceSourceKey: incoming.workspaceSourceKey,
            allowPruning: incoming.allowPruning
        )
    }

    private func drainPendingReconciles() async {
        defer { inFlightReconcileBatch.removeAll() }
        while !pendingReconciles.isEmpty || diskDivergedFromMemory {
            if isArchiveUnreadable {
                pendingReconciles.removeAll()
                return
            }
            var batch = pendingReconciles
            pendingReconciles.removeAll()
            inFlightReconcileBatch = batch
            while true {
                let plan = plannedReconcile(batch)
                let nextSourceKeys = plan.workspaceSourceKeys ?? workspaceSourceKeys
                let nextExternalKeys = plan.externalPromotedSourceKeys ?? externalPromotedSourceKeys
                let changed = plan.collections != collections
                    || plan.pending != pendingPaneNotes
                    || plan.imports != importedIDs
                    || nextSourceKeys != workspaceSourceKeys
                    || nextExternalKeys != externalPromotedSourceKeys
                guard changed || diskDivergedFromMemory else {
                    if !isArchiveUnreadable {
                        issue = nil
                    }
                    break
                }
                do {
                    let archive = try Self.makeArchive(
                        collections: plan.collections,
                        pending: plan.pending,
                        imports: plan.imports,
                        workspaceSourceKeys: nextSourceKeys,
                        externalPromotedSourceKeys: nextExternalKeys
                    )
                    let tokenResolution = resolveTokens(for: plan)
                    let encoded = try await persistenceWriter.encode(archive, contentTokens: tokenResolution.tokensByScope)
                    if !pendingReconciles.isEmpty {
                        for (hostID, entry) in pendingReconciles {
                            batch[hostID] = mergePendingReconcile(entry, into: batch[hostID])
                        }
                        pendingReconciles.removeAll()
                        inFlightReconcileBatch = batch
                        // Only re-encode when the newer catalog actually alters the archive plan (R13).
                        if plannedReconcile(batch) != plan {
                            continue
                        }
                    }
                    guard !isArchiveUnreadable else {
                        pendingReconciles.removeAll()
                        return
                    }
                    if let stage = storage.stage {
                        let staged = try await persistenceWriter.stage(encoded, using: stage)
                        if !pendingReconciles.isEmpty {
                            for (hostID, entry) in pendingReconciles {
                                batch[hostID] = mergePendingReconcile(entry, into: batch[hostID])
                            }
                            pendingReconciles.removeAll()
                            inFlightReconcileBatch = batch
                            if plannedReconcile(batch) != plan {
                                await persistenceWriter.discard(staged)
                                continue
                            }
                        }
                        guard !isArchiveUnreadable else {
                            await persistenceWriter.discard(staged)
                            pendingReconciles.removeAll()
                            return
                        }
                        try staged.commit()
                    } else {
                        try await persistenceWriter.write(encoded, using: storage)
                    }
                    diskDivergedFromMemory = false
                    issue = nil
                    if changed {
                        publish(plan, precomputed: tokenResolution)
                    }
                    break
                } catch {
                    // Retain unapplied catalogs and pinned legacy targets so recovery
                    // heals disk or survives restart without misattribution (R11, R15).
                    for (hostID, entry) in batch {
                        if let newer = pendingReconciles[hostID] {
                            pendingReconciles[hostID] = mergePendingReconcile(newer, into: entry)
                        } else {
                            pendingReconciles[hostID] = entry
                        }
                    }
                    if !pinnedLegacyPaneTargets.isEmpty {
                        persistPinnedLegacyPaneTargets()
                    }
                    issue = error.localizedDescription
                    return
                }
            }
        }
    }

    private func plannedReconcile(_ batch: [String?: PendingReconcile]) -> MutationPlan {
        var updated = collections
        var pending = pendingPaneNotes
        var imports = importedIDs
        var sourceKeys = workspaceSourceKeys
        var externalKeys = externalPromotedSourceKeys
        for (hostID, entry) in batch {
            // Migrate legacy pane notes into their first pinned Room before applying
            // the latest room survival filter, preserving synchronous migration semantics (R15).
            for (scope, notes) in pending where scope.hostID == hostID {
                guard let roomID = pinnedLegacyPaneTargets[scope] ?? entry.firstPaneRooms[scope.paneID] else { continue }
                let destination = RoomNoteScope(hostID: hostID, roomID: roomID)
                updated[destination] = Self.mergeNotes(updated[destination] ?? [], with: notes)
                pending.removeValue(forKey: scope)
            }
            if let activeKey = entry.workspaceSourceKey, !activeKey.isEmpty, !entry.workspaceRoomIDs.isEmpty {
                for scope in updated.keys where scope.hostID == hostID && entry.workspaceRoomIDs.contains(scope.roomID) {
                    sourceKeys[scope, default: []].insert(activeKey)
                }
            }
            if entry.allowPruning {
                updated = updated.filter { scope, _ in
                    scope.hostID != hostID
                        || entry.rooms.contains(scope.roomID)
                        || isProtectedByOtherWorkspaceSource(
                            scope,
                            activeSourceKey: entry.workspaceSourceKey,
                            sourceKeys: sourceKeys,
                            externalSourceKeys: externalKeys
                        )
                }
                imports = imports.filter { scope, _ in
                    scope.hostID != hostID
                        || entry.rooms.contains(scope.roomID)
                        || isProtectedByOtherWorkspaceSource(
                            scope,
                            activeSourceKey: entry.workspaceSourceKey,
                            sourceKeys: sourceKeys,
                            externalSourceKeys: externalKeys
                        )
                }
                var prunedSourceKeys: [RoomNoteScope: Set<String>] = [:]
                for (scope, keys) in sourceKeys {
                    if scope.hostID != hostID || entry.rooms.contains(scope.roomID) {
                        prunedSourceKeys[scope] = keys
                        continue
                    }
                    var remaining = keys
                    if let activeKey = entry.workspaceSourceKey, !activeKey.isEmpty {
                        remaining.remove(activeKey)
                    }
                    if !remaining.isEmpty {
                        prunedSourceKeys[scope] = remaining
                    }
                }
                sourceKeys = prunedSourceKeys
                var prunedExternalKeys: [RoomNoteScope: [String: ExternalPromotionPins]] = [:]
                for (scope, bySource) in externalKeys {
                    if scope.hostID != hostID || entry.rooms.contains(scope.roomID) {
                        prunedExternalKeys[scope] = bySource
                        continue
                    }
                    var remaining = bySource
                    if let activeKey = entry.workspaceSourceKey, !activeKey.isEmpty {
                        remaining.removeValue(forKey: activeKey)
                    }
                    if !remaining.isEmpty {
                        prunedExternalKeys[scope] = remaining
                    }
                }
                externalKeys = prunedExternalKeys
            }
        }
        return MutationPlan(
            collections: updated,
            pending: pending,
            imports: imports,
            workspaceSourceKeys: sourceKeys,
            externalPromotedSourceKeys: externalKeys
        )
    }

    package func access(
        for scope: RoomNoteScope,
        isAvailable extraAvailable: (@MainActor () -> Bool)? = nil
    ) -> RoomNotesAccess {
        let catalogAvailable = availability(for: scope)
        let available: @MainActor () -> Bool = {
            catalogAvailable() && (extraAvailable?() ?? true)
        }
        let applyOperation: @MainActor (ManageRoomNotes.Operation) async throws -> [RoomNote] = { operation in
            try await self.applyAsync(operation, for: scope, isAvailable: available)
        }
        let applyBatch: @MainActor ([ManageRoomNotes.Operation]) async throws -> [RoomNote] = { operations in
            try await self.applyBatchAsync(operations, for: scope, isAvailable: available)
        }
        return .init(
            revision: { self.revision },
            isAvailable: available,
            update: { operation, _ in
                let notes = try await applyOperation(operation)
                return (notes, self.revision)
            },
            load: { operation in
                let notes = try await applyOperation(operation)
                let version = self.revision
                let tokens = self.contentTokens(for: scope)
                let summaries = await self.readCache.summaries(
                    for: notes,
                    scope: scope,
                    contentTokens: tokens
                )
                return (summaries, version)
            },
            loadBatch: { operations in
                let notes = try await applyBatch(operations)
                let version = self.revision
                let tokens = self.contentTokens(for: scope)
                let summaries = await self.readCache.summaries(
                    for: notes,
                    scope: scope,
                    contentTokens: tokens
                )
                return (summaries, version)
            },
            content: { summary in
                guard let note = self.notes(for: scope).first(where: { $0.id == summary.id }) else {
                    throw RoomNotesWire.Failure("This note changed. Reopen it from the notes list.")
                }
                let token = self.contentToken(for: note.id, in: scope)
                let matches = await self.readCache.verifyContent(
                    note.content,
                    id: summary.contentID,
                    noteID: note.id,
                    scope: scope,
                    contentToken: token
                )
                guard matches else {
                    throw RoomNotesWire.Failure("This note changed. Reopen it from the notes list.")
                }
                guard self.notes(for: scope).first(where: { $0.id == summary.id })?.content == note.content else {
                    throw RoomNotesWire.Failure("This note changed. Reopen it from the notes list.")
                }
                return summary.restoring(note.content)
            },
            thumbnail: { summary in
                guard let imageID = summary.imageID else { return nil }
                guard let image = self.notes(for: scope).first(where: { $0.id == summary.id })?.content.images.first else {
                    throw RoomNotesWire.Failure("This note image changed. Refresh Notes to try again.")
                }
                let token = self.contentToken(for: summary.id, in: scope)
                let matches = await self.readCache.verifyImage(
                    image,
                    id: imageID,
                    noteID: summary.id,
                    scope: scope,
                    contentToken: token
                )
                guard matches else {
                    throw RoomNotesWire.Failure("This note image changed. Refresh Notes to try again.")
                }
                guard self.notes(for: scope).first(where: { $0.id == summary.id })?.content.images.first == image else {
                    throw RoomNotesWire.Failure("This note image changed. Refresh Notes to try again.")
                }
                return image
            }
        ) { try await applyOperation($0) }
    }

    package func handleRequest(
        _ request: ManageRoomNotes,
        senderID: String,
        isAvailable: (@MainActor () -> Bool)? = nil
    ) async throws -> RoomNotesReply {
        try RoomNotesWire.validate(request)
        let scope = RoomNoteScope(hostID: nil, roomID: request.roomID)
        let catalogAvailable = availability(for: scope)
        let effectiveAvailable: @MainActor () -> Bool = {
            catalogAvailable() && (isAvailable?() ?? true)
        }
        await ensureLoaded()
        if let issue {
            throw NoteError(issue)
        }
        let data: Data
        let offset: Int
        switch request.operation {
        case let .catalog(pageOffset, expectedRevision):
            let version = revision
            guard expectedRevision == nil || expectedRevision == version else {
                throw NoteError("Notes changed during loading. Refresh Notes to load the current list.")
            }
            data = try await readCache.catalog(
                notes(for: scope),
                scope: scope,
                cacheRevision: roomRevision(for: scope),
                contentTokens: contentTokens(for: scope)
            )
            guard revision == version else { throw NoteError("Notes changed during loading. Refresh Notes to load the current list.") }
            offset = pageOffset
        case let .content(id, contentID, pageOffset):
            guard let note = notes(for: scope).first(where: { $0.id == id }) else { throw NoteError("This note was deleted. Open the notes list again.") }
            let token = contentToken(for: note.id, in: scope)
            data = try await readCache.content(
                note.content,
                id: contentID,
                noteID: note.id,
                scope: scope,
                contentToken: token
            )
            guard notes(for: scope).first(where: { $0.id == id })?.content == note.content else {
                if let token {
                    scheduleReadCacheSync {
                        await $0.evict(staleTokensByScope: [scope: [token]], staleRevisions: [])
                    }
                }
                throw NoteError("This note changed. Reopen it from the notes list.")
            }
            offset = pageOffset
        case let .thumbnail(id, imageID):
            guard let image = notes(for: scope).first(where: { $0.id == id })?.content.images.first else {
                throw NoteError("This note image changed. Refresh Notes to try again.")
            }
            let token = contentToken(for: id, in: scope)
            let thumbnail = try await readCache.thumbnail(
                image,
                id: imageID,
                noteID: id,
                scope: scope,
                contentToken: token
            )
            guard notes(for: scope).first(where: { $0.id == id })?.content.images.first == image else {
                throw NoteError("This note image changed. Refresh Notes to try again.")
            }
            return .thumbnail(imageID: imageID, image: thumbnail)
        case let .importChunk(transferID, offset, total, chunkData),
             let .writeChunk(transferID, offset, total, chunkData):
            guard effectiveAvailable() else {
                throw NoteError("This Room was closed.")
            }
            pruneTransfers()
            let contentWrite: Bool
            if case .writeChunk = request.operation {
                contentWrite = true
            } else {
                contentWrite = false
            }
            if
                let completedData = try appendTransferChunk(
                    scope: scope,
                    senderID: senderID,
                    transferID: transferID,
                    offset: offset,
                    total: total,
                    data: chunkData,
                    contentWrite: contentWrite
                ) {
                let operation = try await persistenceWriter.decodeTransfer(completedData, contentWrite: contentWrite)
                _ = try await applyAsync(operation, for: scope, isAvailable: effectiveAvailable)
                return await mutationReply(for: scope, returnCatalog: request.returnCatalog)
            }
            return .acknowledged
        case .save,
             .saveContent,
             .savePatch,
             .setCompleted,
             .setStatus,
             .setReminderDate,
             .setPinned,
             .delete,
             .importLegacy:
            pruneTransfers()
            _ = try await applyAsync(request.operation, for: scope, isAvailable: effectiveAvailable)
            return await mutationReply(for: scope, returnCatalog: request.returnCatalog)
        default:
            return try handle(request, senderID: senderID)
        }
        guard offset >= 0, offset < data.count else { throw NoteError("Invalid notes page. Refresh Notes to try again.") }
        let end = min(data.count, offset + RoomNotesWire.chunkBytes)
        return .chunk(.init(revision: revision, offset: offset, total: data.count, data: data.subdata(in: offset..<end)))
    }

    private func mutationReply(for scope: RoomNoteScope, returnCatalog: Bool?) async -> RoomNotesReply {
        guard returnCatalog == true else { return .acknowledged }
        let version = revision
        let cacheRevision = roomRevision(for: scope)
        let currentNotes = notes(for: scope)
        let tokens = contentTokens(for: scope)
        guard
            let data = try? await readCache.catalog(
                currentNotes,
                scope: scope,
                cacheRevision: cacheRevision,
                contentTokens: tokens
            ),
            revision == version,
            !data.isEmpty else {
            return .acknowledged
        }
        let end = min(data.count, RoomNotesWire.chunkBytes)
        return .chunk(.init(revision: version, offset: 0, total: data.count, data: data.subdata(in: 0..<end)))
    }

    /// Validate the wire request before changing storage. Writes return a small
    /// acknowledgement; collection bodies travel only through snapshot chunks.
    package func handle(_ request: ManageRoomNotes, senderID: String) throws -> RoomNotesReply {
        try RoomNotesWire.validate(request)
        if let issue {
            throw NoteError(issue)
        }
        pruneTransfers()
        let scope = RoomNoteScope(hostID: nil, roomID: request.roomID)
        switch request.operation {
        case .catalog,
             .content,
             .thumbnail,
             .pinPromotionSource,
             .unpinPromotionSource:
            throw NoteError("Use the asynchronous notes reader to handle this Room notes request.")
        case .list:
            return try snapshot(for: scope, offset: 0, expectedRevision: nil)
        case let .synchronize(knownContentIDs):
            guard
                knownContentIDs.count <= RoomNotesWire.maximumKnownContentIDs,
                changeSnapshots.keys.filter({ $0.senderID == senderID }).count < 8 else { throw NoteError("Too many notes readers. Refresh Notes to try again.") }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(notes(for: scope).map { RoomNoteChange(note: $0, knownContentID: knownContentIDs[$0.id]) })
            let id = UUID()
            let key = ImportKey(senderID: senderID, transferID: id)
            changeSnapshots[key] = Snapshot(scope: scope, revision: revision, data: data, lastRead: now)
            return try changePage(for: scope, senderID: senderID, snapshotID: id, offset: 0, expectedRevision: revision)
        case let .readChanges(offset, expectedRevision, snapshotID):
            return try changePage(for: scope, senderID: senderID, snapshotID: snapshotID, offset: offset, expectedRevision: expectedRevision)
        case let .read(offset, revision):
            return try snapshot(for: scope, offset: offset, expectedRevision: revision)
        case let .importChunk(transferID, offset, total, data),
             let .writeChunk(transferID, offset, total, data):
            let contentWrite: Bool
            if case .writeChunk = request.operation {
                contentWrite = true
            } else {
                contentWrite = false
            }
            if
                let operation = try receiveTransferChunk(
                    scope: scope,
                    senderID: senderID,
                    transferID: transferID,
                    offset: offset,
                    total: total,
                    data: data,
                    contentWrite: contentWrite
                ) {
                _ = try apply(operation, for: scope)
            }
            return .acknowledged
        case .save,
             .saveContent,
             .savePatch,
             .setCompleted,
             .setStatus,
             .setReminderDate,
             .setPinned,
             .delete,
             .importLegacy:
            _ = try apply(request.operation, for: scope)
            return .acknowledged
        }
    }

    private func receiveTransferChunk(
        scope: RoomNoteScope,
        senderID: String,
        transferID: UUID,
        offset: Int,
        total: Int,
        data: Data,
        contentWrite: Bool
    ) throws -> ManageRoomNotes.Operation? {
        guard
            let completedData = try appendTransferChunk(
                scope: scope,
                senderID: senderID,
                transferID: transferID,
                offset: offset,
                total: total,
                data: data,
                contentWrite: contentWrite
            ) else { return nil }
        return try Self.decodeTransferData(completedData, contentWrite: contentWrite)
    }

    private func appendTransferChunk(
        scope: RoomNoteScope,
        senderID: String,
        transferID: UUID,
        offset: Int,
        total: Int,
        data: Data,
        contentWrite: Bool
    ) throws -> Data? {
        guard
            total > 0, offset >= 0, offset < total,
            !data.isEmpty, data.count <= RoomNotesWire.chunkBytes,
            data.count <= total - offset,
            !contentWrite || total <= RoomNotesWire.maximumContentWriteBytes else { throw NoteError("Invalid notes transfer chunk.") }
        let key = ImportKey(senderID: senderID, transferID: transferID)
        if offset == 0 {
            guard pendingImports[key] != nil || pendingImports.keys.filter({ $0.senderID == senderID }).count < 8 else {
                throw NoteError("Too many notes transfers. Please retry shortly.")
            }
            pendingImports[key] = .init(scope: scope, total: total, contentWrite: contentWrite, data: Data(), lastWrite: now)
        }
        guard
            var transfer = pendingImports.removeValue(forKey: key), transfer.scope == scope,
            transfer.total == total, transfer.contentWrite == contentWrite, transfer.data.count == offset else {
            throw NoteError("The notes transfer expired or changed. Retry to keep transferring your local notes.")
        }
        transfer.data.append(data)
        transfer.lastWrite = now
        guard transfer.data.count == total else {
            pendingImports[key] = transfer
            return nil
        }
        return transfer.data
    }

    fileprivate nonisolated static func decodeTransferData(_ data: Data, contentWrite: Bool) throws -> ManageRoomNotes.Operation {
        if contentWrite {
            let operation = try JSONDecoder().decode(ManageRoomNotes.Operation.self, from: data)
            switch operation {
            case .saveContent,
                 .savePatch: return operation
            default: throw NoteError("Invalid note write.")
            }
        }
        return try .importLegacy(RoomNotesWire.decode(data))
    }

    private func snapshot(for scope: RoomNoteScope, offset: Int, expectedRevision: UUID?) throws -> RoomNotesReply {
        guard expectedRevision == nil || expectedRevision == revision else {
            throw NoteError("Notes changed during loading. Refresh Notes to load the current list.")
        }
        var snapshot = try snapshots[scope] ?? Snapshot(scope: scope, revision: revision, data: RoomNotesWire.encode(notes(for: scope)), lastRead: now)
        guard snapshot.revision == revision, offset >= 0, offset < snapshot.data.count else {
            throw NoteError("Invalid notes page. Refresh Notes to load the current list.")
        }
        let end = min(snapshot.data.count, offset + RoomNotesWire.chunkBytes)
        let reply = RoomNotesChunk(revision: revision, offset: offset, total: snapshot.data.count, data: snapshot.data.subdata(in: offset..<end))
        if end == snapshot.data.count {
            snapshots.removeValue(forKey: scope)
        } else {
            snapshot.lastRead = now
            snapshots[scope] = snapshot
        }
        return .chunk(reply)
    }

    private func pruneTransfers() {
        snapshots = snapshots.filter { now.timeIntervalSince($0.value.lastRead) < 60 }
        changeSnapshots = changeSnapshots.filter { now.timeIntervalSince($0.value.lastRead) < 60 }
        pendingImports = pendingImports.filter { now.timeIntervalSince($0.value.lastWrite) < 60 }
    }

    private func changePage(for scope: RoomNoteScope, senderID: String, snapshotID: UUID, offset: Int, expectedRevision: UUID) throws -> RoomNotesReply {
        let key = ImportKey(senderID: senderID, transferID: snapshotID)
        guard
            var snapshot = changeSnapshots[key], snapshot.scope == scope,
            snapshot.revision == expectedRevision, expectedRevision == revision,
            offset >= 0, offset < snapshot.data.count else { throw NoteError("Notes changed during loading. Refresh Notes to load the current list.") }
        let end = min(snapshot.data.count, offset + RoomNotesWire.chunkBytes)
        let chunk = RoomNotesChunk(revision: revision, offset: offset, total: snapshot.data.count, data: snapshot.data.subdata(in: offset..<end), snapshotID: snapshotID)
        if end == snapshot.data.count {
            changeSnapshots.removeValue(forKey: key)
        } else {
            snapshot.lastRead = now
            changeSnapshots[key] = snapshot
        }
        return .chunk(chunk)
    }

    package func apply(_ operation: ManageRoomNotes.Operation, for scope: RoomNoteScope) throws -> [RoomNote] {
        guard let plan = try plannedApply(operation, for: scope) else {
            return notes(for: scope)
        }
        try commit(plan.collections, pending: plan.pending, imports: plan.imports)
        return notes(for: scope)
    }

    /// Runs note archive encoding and atomic disk persistence off MainActor while
    /// preserving FIFO mutation order, revision checks, Room liveness checks, and
    /// atomic failure semantics.
    package func applyAsync(
        _ operation: ManageRoomNotes.Operation,
        for scope: RoomNoteScope,
        expectedRevision: UUID? = nil,
        isAvailable: (@MainActor () -> Bool)? = nil
    ) async throws -> [RoomNote] {
        try await applyBatchAsync([operation], for: scope, expectedRevision: expectedRevision, isAvailable: isAvailable)
    }

    /// Applies one or more local operations to `scope` atomically in a single
    /// archive encode, disk commit, and publish cycle.
    package func applyBatchAsync(
        _ operations: [ManageRoomNotes.Operation],
        for scope: RoomNoteScope,
        expectedRevision: UUID? = nil,
        isAvailable: (@MainActor () -> Bool)? = nil
    ) async throws -> [RoomNote] {
        try await withSerializedMutation {
            while true {
                if !pendingReconciles.isEmpty || diskDivergedFromMemory {
                    await drainPendingReconciles()
                }
                if let isAvailable, !isAvailable() {
                    throw NoteError("This Room was closed.")
                }
                if let expectedRevision, revision != expectedRevision {
                    throw NoteError("Notes changed. Refresh the list or note and retry with its revision.")
                }
                guard let plan = try plannedBatchApply(operations, for: scope) else {
                    return notes(for: scope)
                }
                let committed = try await persistAndPublish(
                    plan,
                    expectedRevision: expectedRevision,
                    isAvailable: isAvailable
                )
                if committed {
                    return notes(for: scope)
                }
            }
        }
    }

    private func plannedBatchApply(_ operations: [ManageRoomNotes.Operation], for scope: RoomNoteScope) throws -> MutationPlan? {
        if let issue {
            throw NoteError(issue)
        }
        var workingCollections = collections
        var workingImports = importedIDs
        var didMutate = false
        var trackedNoteID: UUID?
        var trackedSingleNote = true
        var anyContentMutated = false

        for operation in operations {
            guard
                let step = try plannedApply(
                    operation,
                    for: scope,
                    collections: workingCollections,
                    imports: workingImports
                ) else {
                continue
            }
            workingCollections = step.collections
            workingImports = step.imports
            didMutate = true
            if step.contentMutated {
                anyContentMutated = true
            }
            if let id = step.mutatedNoteID {
                if trackedNoteID == nil {
                    trackedNoteID = id
                } else if trackedNoteID != id {
                    trackedSingleNote = false
                }
            } else {
                trackedSingleNote = false
            }
        }
        guard didMutate else { return nil }
        return MutationPlan(
            collections: workingCollections,
            pending: pendingPaneNotes,
            imports: workingImports,
            changedScopes: [scope],
            mutatedNoteID: trackedSingleNote ? trackedNoteID : nil,
            contentMutated: anyContentMutated
        )
    }

    private func plannedApply(
        _ operation: ManageRoomNotes.Operation,
        for scope: RoomNoteScope,
        collections sourceCollections: [RoomNoteScope: [AgentNote]]? = nil,
        imports sourceImports: [RoomNoteScope: Set<UUID>]? = nil
    ) throws -> MutationPlan? {
        if let issue {
            throw NoteError(issue)
        }
        let baseCollections = sourceCollections ?? collections
        let baseImports = sourceImports ?? importedIDs
        switch operation {
        case .list:
            return nil
        case .catalog,
             .content,
             .thumbnail,
             .read,
             .synchronize,
             .readChanges,
             .writeChunk,
             .importChunk,
             .pinPromotionSource,
             .unpinPromotionSource:
            throw NoteError("Use the Host notes transfer API to transfer chunks.")
        case let .save(id, text, expectedText):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NoteError("A note cannot be empty.") }
            var notes = baseCollections[scope] ?? []
            if let index = notes.firstIndex(where: { $0.id == id }) {
                if notes[index].text == text {
                    return nil
                }
                guard notes[index].richContent == nil else { throw NoteError("Update CtrlX to edit notes with images.") }
                guard notes[index].text == expectedText else { throw NoteError("This note changed on another device. Reopen it from the notes list before editing.") }
                if notes[index].isPinned {
                    notes[index].text = text
                    notes[index].updatedAt = now
                } else {
                    var note = notes.remove(at: index)
                    note.text = text
                    note.updatedAt = now
                    notes.insert(note, at: 0)
                }
            } else {
                guard expectedText == nil else { throw NoteError("This note was deleted. Open the notes list again.") }
                notes.insert(.init(id: id, text: text, createdAt: now, updatedAt: now), at: 0)
            }
            var updated = baseCollections
            updated[scope] = Self.orderedNotes(notes)
            return MutationPlan(
                collections: updated,
                pending: pendingPaneNotes,
                imports: baseImports,
                changedScopes: [scope],
                mutatedNoteID: id,
                contentMutated: true
            )
        case let .savePatch(id, patch, expectedContentID):
            let existing = (baseCollections[scope] ?? []).first { $0.id == id }
            let content = try patch.materialize(from: existing?.content)
            guard existing?.content == content || existing?.content.contentID == expectedContentID else {
                throw NoteError("This note changed on another device. Reopen it from the notes list before editing.")
            }
            guard existing != nil || expectedContentID == nil else { throw NoteError("This note was deleted. Open the notes list again.") }
            return try plannedApply(
                .saveContent(id: id, content: content, expectedContent: existing?.content),
                for: scope,
                collections: baseCollections,
                imports: baseImports
            )
        case let .saveContent(id, content, expectedContent):
            try content.validate()
            var notes = baseCollections[scope] ?? []
            let richContent = content.images.isEmpty ? nil : content
            if let index = notes.firstIndex(where: { $0.id == id }) {
                if notes[index].content == content {
                    return nil
                }
                guard notes[index].content == expectedContent else { throw NoteError("This note changed on another device. Reopen it from the notes list before editing.") }
                if notes[index].isPinned {
                    notes[index].text = content.plainText
                    notes[index].richContent = richContent
                    notes[index].updatedAt = now
                } else {
                    var note = notes.remove(at: index)
                    note.text = content.plainText
                    note.richContent = richContent
                    note.updatedAt = now
                    notes.insert(note, at: 0)
                }
            } else {
                guard expectedContent == nil else { throw NoteError("This note was deleted. Open the notes list again.") }
                notes.insert(.init(id: id, text: content.plainText, createdAt: now, updatedAt: now, richContent: richContent), at: 0)
            }
            var updated = baseCollections
            updated[scope] = Self.orderedNotes(notes)
            return MutationPlan(
                collections: updated,
                pending: pendingPaneNotes,
                imports: baseImports,
                changedScopes: [scope],
                mutatedNoteID: id,
                contentMutated: true
            )
        case let .setCompleted(id, completed):
            return try plannedApply(
                .setStatus(id: id, status: completed ? .done : .active),
                for: scope,
                collections: baseCollections,
                imports: baseImports
            )
        case let .setStatus(id, status):
            var notes = baseCollections[scope] ?? []
            guard let index = notes.firstIndex(where: { $0.id == id }) else { throw NoteError("This note was deleted. Open the notes list again.") }
            guard notes[index].status != status else { return nil }
            if status != .done, notes[index].isPinned {
                notes[index].completedAt = nil
                notes[index].pendingAcceptanceAt = status == .pendingAcceptance ? now : nil
                notes[index].updatedAt = now
            } else {
                var note = notes.remove(at: index)
                note.completedAt = status == .done ? now : nil
                note.pendingAcceptanceAt = status == .pendingAcceptance ? now : nil
                if status == .done {
                    note.pinnedAt = nil
                }
                note.updatedAt = now
                notes.insert(note, at: 0)
            }
            var updated = baseCollections
            updated[scope] = Self.orderedNotes(notes)
            return MutationPlan(
                collections: updated,
                pending: pendingPaneNotes,
                imports: baseImports,
                changedScopes: [scope],
                mutatedNoteID: id,
                contentMutated: false
            )
        case let .setPinned(id, pinned):
            var notes = baseCollections[scope] ?? []
            guard let index = notes.firstIndex(where: { $0.id == id }) else { throw NoteError("This note was deleted. Open the notes list again.") }
            if pinned, notes[index].isCompleted {
                throw NoteError("Restore this note before pinning it.")
            }
            guard notes[index].isPinned != pinned || (!pinned && notes[index].pinnedAt != nil) else { return nil }
            var note = notes.remove(at: index)
            note.pinnedAt = pinned ? now : nil
            note.updatedAt = now
            notes.insert(note, at: 0)
            var updated = baseCollections
            updated[scope] = Self.orderedNotes(notes)
            return MutationPlan(
                collections: updated,
                pending: pendingPaneNotes,
                imports: baseImports,
                changedScopes: [scope],
                mutatedNoteID: id,
                contentMutated: false
            )
        case let .setReminderDate(id, date, expectedDate):
            var notes = baseCollections[scope] ?? []
            guard let index = notes.firstIndex(where: { $0.id == id }) else { throw NoteError("This note was deleted. Open the notes list again.") }
            guard notes[index].reminderDate != date else { return nil }
            guard notes[index].reminderDate == expectedDate else { throw NoteError("This note’s reminder date changed on another device. Reopen it from the notes list before editing.") }
            notes[index].reminderDate = date
            notes[index].updatedAt = now
            var updated = baseCollections
            updated[scope] = notes
            return MutationPlan(
                collections: updated,
                pending: pendingPaneNotes,
                imports: baseImports,
                changedScopes: [scope],
                mutatedNoteID: id,
                contentMutated: false
            )
        case let .delete(id):
            var updated = baseCollections
            let countBefore = updated[scope]?.count ?? 0
            updated[scope]?.removeAll { $0.id == id }
            if updated[scope]?.isEmpty == true {
                updated.removeValue(forKey: scope)
            }
            guard (updated[scope]?.count ?? 0) != countBefore else { return nil }
            return MutationPlan(
                collections: updated,
                pending: pendingPaneNotes,
                imports: baseImports,
                changedScopes: [scope],
                mutatedNoteID: id,
                contentMutated: true
            )
        case let .importLegacy(legacy):
            var notes = baseCollections[scope] ?? []
            var imported = baseImports
            for note in legacy where imported[scope]?.contains(note.id) != true {
                if let content = note.richContent {
                    try content.validate()
                }
                if !notes.contains(where: { $0.id == note.id }) {
                    notes.append(note)
                }
                imported[scope, default: []].insert(note.id)
            }
            notes.sort { $0.updatedAt == $1.updatedAt ? $0.id.uuidString < $1.id.uuidString : $0.updatedAt > $1.updatedAt }
            var updated = baseCollections
            updated[scope] = Self.orderedNotes(notes)
            guard updated[scope] != baseCollections[scope] || imported[scope] != baseImports[scope] else { return nil }
            return MutationPlan(
                collections: updated,
                pending: pendingPaneNotes,
                imports: imported,
                changedScopes: [scope],
                mutatedNoteID: nil,
                contentMutated: true
            )
        }
    }

    /// Remove only the exact local copies confirmed by the Host.
    package func removeImported(_ notes: [RoomNote], for scope: RoomNoteScope) throws {
        var updated = collections
        updated[scope]?.removeAll { notes.contains($0) }
        if updated[scope]?.isEmpty == true {
            updated.removeValue(forKey: scope)
        }
        try commit(updated)
    }

    package func removeImportedAsync(_ notes: [RoomNote], for scope: RoomNoteScope) async throws {
        try await withSerializedMutation {
            while true {
                if !pendingReconciles.isEmpty || diskDivergedFromMemory {
                    await drainPendingReconciles()
                }
                if let issue {
                    throw NoteError(issue)
                }
                var updated = collections
                updated[scope]?.removeAll { notes.contains($0) }
                if updated[scope]?.isEmpty == true {
                    updated.removeValue(forKey: scope)
                }
                guard updated[scope] != collections[scope] else { return }
                let plan = MutationPlan(
                    collections: updated,
                    pending: pendingPaneNotes,
                    imports: importedIDs,
                    changedScopes: [scope],
                    mutatedNoteID: nil,
                    contentMutated: true
                )
                if try await persistAndPublish(plan) {
                    return
                }
            }
        }
    }

    private func withSerializedMutation<T>(
        _ operation: @MainActor () async throws -> T
    ) async throws -> T {
        let previous = pendingMutationTail
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        mutationSequence &+= 1
        pendingMutationTail = Task {
            for await _ in stream { }
        }
        await previous?.value
        defer { continuation.finish() }
        return try await operation()
    }

    private func planDiffersFromCurrent(_ plan: MutationPlan) -> Bool {
        let nextSourceKeys = plan.workspaceSourceKeys ?? workspaceSourceKeys
        let nextExternalKeys = plan.externalPromotedSourceKeys ?? externalPromotedSourceKeys
        if let scopes = plan.changedScopes {
            if plan.pending != pendingPaneNotes {
                return true
            }
            return scopes.contains { scope in
                plan.collections[scope] != collections[scope]
                    || plan.imports[scope] != importedIDs[scope]
                    || nextSourceKeys[scope] != workspaceSourceKeys[scope]
                    || nextExternalKeys[scope] != externalPromotedSourceKeys[scope]
            }
        }
        return plan.collections != collections
            || plan.pending != pendingPaneNotes
            || plan.imports != importedIDs
            || nextSourceKeys != workspaceSourceKeys
            || nextExternalKeys != externalPromotedSourceKeys
    }

    private func persistAndPublish(
        _ plan: MutationPlan,
        expectedRevision: UUID? = nil,
        isAvailable: (@MainActor () -> Bool)? = nil
    ) async throws -> Bool {
        if let issue {
            throw NoteError(issue)
        }
        guard planDiffersFromCurrent(plan) else {
            return true
        }
        let baselineRevision = revision
        let archive = try Self.makeArchive(
            collections: plan.collections,
            pending: plan.pending,
            imports: plan.imports,
            workspaceSourceKeys: plan.workspaceSourceKeys ?? workspaceSourceKeys,
            externalPromotedSourceKeys: plan.externalPromotedSourceKeys ?? externalPromotedSourceKeys
        )
        let tokenResolution = resolveTokens(for: plan)

        // Phase 1: Assemble archive JSON off @MainActor using cached per-note fragments.
        let encoded = try await persistenceWriter.encode(archive, contentTokens: tokenResolution.tokensByScope)

        if !pendingReconciles.isEmpty || diskDivergedFromMemory {
            await drainPendingReconciles()
        }
        if let issue {
            throw NoteError(issue)
        }
        if let isAvailable, !isAvailable() {
            throw NoteError("This Room was closed.")
        }
        if let expectedRevision, revision != expectedRevision {
            throw NoteError("Notes changed. Refresh the list or note and retry with its revision.")
        }
        guard revision == baselineRevision else {
            return false
        }

        // Phase 2: Prefer two-phase staging (temp file off @MainActor, revalidate synchronously
        // before atomic rename) so rejected writes never touch the live archive (R11).
        if let stage = storage.stage {
            let staged = try await persistenceWriter.stage(encoded, using: stage)

            if !pendingReconciles.isEmpty || diskDivergedFromMemory {
                let effectivePlan = plannedReconcile(pendingReconciles)
                let reconcileChangesArchive = effectivePlan.collections != collections
                    || effectivePlan.pending != pendingPaneNotes
                    || effectivePlan.imports != importedIDs
                    || (effectivePlan.workspaceSourceKeys ?? workspaceSourceKeys) != workspaceSourceKeys
                    || (effectivePlan.externalPromotedSourceKeys ?? externalPromotedSourceKeys) != externalPromotedSourceKeys
                    || diskDivergedFromMemory
                if reconcileChangesArchive {
                    await persistenceWriter.discard(staged)
                    await drainPendingReconciles()
                    if let issue {
                        throw NoteError(issue)
                    }
                    if let isAvailable, !isAvailable() {
                        throw NoteError("This Room was closed.")
                    }
                    if let expectedRevision, revision != expectedRevision {
                        throw NoteError("Notes changed. Refresh the list or note and retry with its revision.")
                    }
                    return false
                }
                pendingReconciles.removeAll()
            }

            if let issue {
                await persistenceWriter.discard(staged)
                throw NoteError(issue)
            }
            if let isAvailable, !isAvailable() {
                await persistenceWriter.discard(staged)
                throw NoteError("This Room was closed.")
            }
            if let expectedRevision, revision != expectedRevision {
                await persistenceWriter.discard(staged)
                throw NoteError("Notes changed. Refresh the list or note and retry with its revision.")
            }
            guard revision == baselineRevision else {
                await persistenceWriter.discard(staged)
                return false
            }

            try staged.commit()
            diskDivergedFromMemory = false
            publish(plan, precomputed: tokenResolution)
            return true
        }

        // Fallback for custom `save`-only storage clients without two-phase staging.
        try await persistenceWriter.write(encoded, using: storage)

        let availableAfterWrite = isAvailable?() ?? true
        let revisionMatches = revision == baselineRevision && (expectedRevision == nil || revision == expectedRevision)
        let reconcileChangesArchive: Bool
        if pendingReconciles.isEmpty {
            reconcileChangesArchive = false
        } else {
            let effectivePlan = plannedReconcile(pendingReconciles)
            reconcileChangesArchive = effectivePlan.collections != collections
                || effectivePlan.pending != pendingPaneNotes
                || effectivePlan.imports != importedIDs
                || (effectivePlan.workspaceSourceKeys ?? workspaceSourceKeys) != workspaceSourceKeys
                || (effectivePlan.externalPromotedSourceKeys ?? externalPromotedSourceKeys) != externalPromotedSourceKeys
            if !reconcileChangesArchive {
                pendingReconciles.removeAll()
            }
        }

        if availableAfterWrite, revisionMatches, !reconcileChangesArchive, issue == nil {
            diskDivergedFromMemory = false
            publish(plan, precomputed: tokenResolution)
            return true
        }

        // Disk holds un-published bytes from `plan`; restore disk to authoritative state
        // before returning or throwing so closed Rooms or stale mutations never persist.
        diskDivergedFromMemory = true
        await drainPendingReconciles()

        if let issue {
            throw NoteError(issue)
        }
        if !availableAfterWrite {
            throw NoteError("This Room was closed.")
        }
        if let expectedRevision, revision != expectedRevision {
            throw NoteError("Notes changed. Refresh the list or note and retry with its revision.")
        }
        return false
    }

    private func commit(_ updated: [RoomNoteScope: [AgentNote]], pending: [LegacyScope: [AgentNote]]? = nil, imports: [RoomNoteScope: Set<UUID>]? = nil) throws {
        if let issue {
            throw NoteError(issue)
        }
        let pending = pending ?? pendingPaneNotes
        let imports = imports ?? importedIDs
        guard updated != collections || pending != pendingPaneNotes || imports != importedIDs else { return }
        let archive = try Self.makeArchive(
            collections: updated,
            pending: pending,
            imports: imports,
            workspaceSourceKeys: workspaceSourceKeys,
            externalPromotedSourceKeys: externalPromotedSourceKeys
        )
        let data = try archive.map { try JSONEncoder().encode($0) }
        try storage.save(data)
        publish(MutationPlan(
            collections: updated,
            pending: pending,
            imports: imports,
            workspaceSourceKeys: workspaceSourceKeys,
            externalPromotedSourceKeys: externalPromotedSourceKeys
        ))
    }

    private func resolveTokens(for plan: MutationPlan) -> TokenResolution {
        let candidateScopes = plan.changedScopes ?? Set(collections.keys).union(plan.collections.keys)
        var nextTokensByScope = noteContentTokens
        var staleTokensByScope: [RoomNoteScope: Set<UUID>] = [:]
        var staleRevisions: Set<UUID> = []
        var changedScopes: Set<RoomNoteScope> = []

        for scope in candidateScopes where collections[scope] != plan.collections[scope] {
            changedScopes.insert(scope)
            if let oldRevision = roomRevisions[scope] {
                staleRevisions.insert(oldRevision)
            }
            let previousTokens = noteContentTokens[scope] ?? [:]
            if let nextNotes = plan.collections[scope] {
                var previousByID: [UUID: AgentNote] = [:]
                if let previousNotes = collections[scope] {
                    previousByID.reserveCapacity(previousNotes.count)
                    for note in previousNotes {
                        previousByID[note.id] = note
                    }
                }
                var nextTokens: [UUID: UUID] = [:]
                nextTokens.reserveCapacity(nextNotes.count)
                var retainedTokens: Set<UUID> = []
                for note in nextNotes {
                    if let token = previousTokens[note.id] {
                        if let mutatedID = plan.mutatedNoteID, note.id != mutatedID || !plan.contentMutated {
                            nextTokens[note.id] = token
                            retainedTokens.insert(token)
                            continue
                        }
                        if let previous = previousByID[note.id], previous.content == note.content {
                            nextTokens[note.id] = token
                            retainedTokens.insert(token)
                            continue
                        }
                    }
                    nextTokens[note.id] = UUID()
                }
                nextTokensByScope[scope] = nextTokens
                let removed = Set(previousTokens.values).subtracting(retainedTokens)
                if !removed.isEmpty {
                    staleTokensByScope[scope] = removed
                }
            } else {
                nextTokensByScope.removeValue(forKey: scope)
                let removed = Set(previousTokens.values)
                if !removed.isEmpty {
                    staleTokensByScope[scope] = removed
                }
            }
        }
        return TokenResolution(
            tokensByScope: nextTokensByScope,
            staleTokensByScope: staleTokensByScope,
            staleRevisions: staleRevisions,
            changedScopes: changedScopes
        )
    }

    private func publish(_ plan: MutationPlan, precomputed: TokenResolution? = nil) {
        clearMigratedLegacyPreferencesIfMatching()
        let resolution = precomputed ?? resolveTokens(for: plan)
        collections = plan.collections
        pendingPaneNotes = plan.pending
        importedIDs = plan.imports
        if let nextSourceKeys = plan.workspaceSourceKeys {
            workspaceSourceKeys = nextSourceKeys
        }
        if let nextExternalKeys = plan.externalPromotedSourceKeys {
            externalPromotedSourceKeys = nextExternalKeys
        }
        noteContentTokens = resolution.tokensByScope
        for scope in resolution.changedScopes {
            if plan.collections[scope] != nil {
                roomRevisions[scope] = UUID()
            } else {
                roomRevisions.removeValue(forKey: scope)
            }
        }
        if !resolution.staleTokensByScope.isEmpty || !resolution.staleRevisions.isEmpty {
            let capturedTokens = resolution.staleTokensByScope
            let capturedRevisions = resolution.staleRevisions
            scheduleReadCacheSync {
                await $0.evict(staleTokensByScope: capturedTokens, staleRevisions: capturedRevisions)
            }
        }
        let updatedTargets = pinnedLegacyPaneTargets.filter { plan.pending[$0.key] != nil }
        if updatedTargets != pinnedLegacyPaneTargets {
            pinnedLegacyPaneTargets = updatedTargets
            persistPinnedLegacyPaneTargets()
        }
        revision = UUID()
        snapshots.removeAll()
        changeSnapshots.removeAll()
        onChange?()
    }

    private func restorePersistedLegacyPaneTargets() {
        guard let data = preferences.data(Self.legacyPaneTargetsKey) else { return }
        guard let entries = try? JSONDecoder().decode([PinnedLegacyPaneTarget].self, from: data) else {
            return
        }
        var restored: [LegacyScope: UUID] = [:]
        for entry in entries where pendingPaneNotes[entry.scope] != nil {
            restored[entry.scope] = entry.roomID
        }
        pinnedLegacyPaneTargets = restored
        if restored.isEmpty {
            preferences.setData(nil, Self.legacyPaneTargetsKey)
        }
    }

    private func persistPinnedLegacyPaneTargets() {
        if pinnedLegacyPaneTargets.isEmpty {
            preferences.setData(nil, Self.legacyPaneTargetsKey)
            return
        }
        let entries = pinnedLegacyPaneTargets.map { PinnedLegacyPaneTarget(scope: $0.key, roomID: $0.value) }
        if let encoded = try? JSONEncoder().encode(entries) {
            preferences.setData(encoded, Self.legacyPaneTargetsKey)
        }
    }

    private func clearMigratedLegacyPreferencesIfMatching() {
        guard let expected = pendingLegacyCleanupData else { return }
        if preferences.data(Self.storageKey) == expected {
            preferences.setData(nil, Self.storageKey)
        }
        pendingLegacyCleanupData = nil
    }

    private nonisolated static func makeArchive(
        collections updated: [RoomNoteScope: [AgentNote]],
        pending: [LegacyScope: [AgentNote]],
        imports: [RoomNoteScope: Set<UUID>],
        workspaceSourceKeys: [RoomNoteScope: Set<String>] = [:],
        externalPromotedSourceKeys: [RoomNoteScope: [String: ExternalPromotionPins]] = [:]
    ) throws -> Archive? {
        guard updated.values.allSatisfy({ Set($0.map(\.id)).count == $0.count }) else {
            throw NoteError("The saved notes contain duplicate entries.")
        }
        let scopes = Set(updated.keys).union(imports.keys).union(externalPromotedSourceKeys.keys)
        let entries = scopes.map { scope -> Collection in
            let sortedSourceKeys: [String]? = if let keys = workspaceSourceKeys[scope], !keys.isEmpty {
                keys.sorted()
            } else {
                nil
            }
            let persistedPins: [PersistedPromotionPin]? = if let bySource = externalPromotedSourceKeys[scope], !bySource.isEmpty {
                bySource.keys.sorted().compactMap { key -> PersistedPromotionPin? in
                    guard let pins = bySource[key], !pins.isEmpty else { return nil }
                    let sortedIDs = pins.pinIDs.sorted { $0.uuidString < $1.uuidString }
                    return PersistedPromotionPin(
                        sourceKey: key,
                        legacy: pins.hasLegacyPin ? true : nil,
                        pinIDs: sortedIDs.isEmpty ? nil : sortedIDs
                    )
                }
            } else {
                nil
            }
            return Collection(
                scope: scope,
                notes: updated[scope] ?? [],
                importedIDs: imports[scope],
                workspaceSourceKey: nil,
                workspaceSourceKeys: sortedSourceKeys,
                externalPromotedSourceKey: nil,
                externalPromotedSourceKeys: nil,
                externalPromotedSourcePins: persistedPins?.isEmpty == false ? persistedPins : nil
            )
        }
        let legacy = pending.map { LegacyCollection(scope: $0.key, notes: $0.value) }
        guard !entries.isEmpty || !legacy.isEmpty else { return nil }
        // Older Hosts must refuse archives whose state they cannot preserve.
        let hasImages = entries.contains { $0.notes.contains { $0.richContent != nil } }
            || legacy.contains { $0.notes.contains { $0.richContent != nil } }
        let hasCompleted = entries.contains { $0.notes.contains(where: \.isCompleted) }
            || legacy.contains { $0.notes.contains(where: \.isCompleted) }
        let hasPendingAcceptance = entries.contains { $0.notes.contains { $0.pendingAcceptanceAt != nil } }
            || legacy.contains { $0.notes.contains { $0.pendingAcceptanceAt != nil } }
        let hasReminderDates = entries.contains { $0.notes.contains { $0.reminderDate != nil } }
            || legacy.contains { $0.notes.contains { $0.reminderDate != nil } }
        let hasPinned = entries.contains { $0.notes.contains { $0.pinnedAt != nil } }
            || legacy.contains { $0.notes.contains { $0.pinnedAt != nil } }
        return Archive(
            version: hasPinned ? 7 : hasReminderDates ? 6 : hasPendingAcceptance ? 5 : hasCompleted ? 4 : hasImages ? 3 : 2,
            collections: entries,
            pendingPaneCollections: legacy.isEmpty ? nil : legacy
        )
    }

    package struct NoteError: Error, LocalizedError {
        package let message: String
        package init(_ message: String) {
            self.message = message
        }

        package var errorDescription: String? {
            message
        }
    }
}

/// Runs archive loading, migration, incremental JSON encoding, and atomic disk persistence off `@MainActor`.
private actor RoomNotesPersistenceWriter {
    private var noteFragments: [AgentNotesStore.NoteFragmentKey: Data] = [:]
    private let encoder = JSONEncoder()

    package func loadAndMigrate(
        storage: RoomNotesStorageClient,
        preferences: PreferencesService,
        storageKey: String
    ) -> AgentNotesStore.LoadOutcome {
        AgentNotesStore.performLoadAndMigrate(
            storage: storage,
            preferences: preferences,
            storageKey: storageKey
        )
    }

    package func prewarm(
        collections: [RoomNoteScope: [AgentNote]],
        contentTokens: [RoomNoteScope: [UUID: UUID]]
    ) {
        for (scope, notes) in collections {
            guard let scopeTokens = contentTokens[scope] else { continue }
            for note in notes where note.richContent != nil {
                guard let token = scopeTokens[note.id] else { continue }
                let key = AgentNotesStore.NoteFragmentKey(
                    id: note.id,
                    contentToken: token,
                    text: note.text,
                    createdAt: note.createdAt,
                    updatedAt: note.updatedAt,
                    completedAt: note.completedAt,
                    status: note.status,
                    pendingAcceptanceAt: note.pendingAcceptanceAt,
                    reminderDateKey: note.reminderDate?.description,
                    pinnedAt: note.pinnedAt,
                    hasRichContent: true
                )
                if noteFragments[key] == nil, let encoded = try? encoder.encode(note) {
                    noteFragments[key] = encoded
                }
            }
        }
    }

    package func encode(
        _ archive: AgentNotesStore.Archive?,
        contentTokens: [RoomNoteScope: [UUID: UUID]] = [:]
    ) throws -> Data? {
        guard let archive else {
            noteFragments.removeAll(keepingCapacity: false)
            return nil
        }

        // Pre-encode only cache-missed notes (unchanged rich image notes reuse cached UTF-8 JSON).
        var usedKeys = Set<AgentNotesStore.NoteFragmentKey>()
        var encodedCollections: [(
            scope: Data,
            notes: [Data],
            importedIDs: Data?,
            workspaceSourceKey: Data?,
            workspaceSourceKeys: Data?,
            externalPromotedSourceKey: Data?,
            externalPromotedSourceKeys: Data?,
            externalPromotedSourcePins: Data?
        )] = []
        encodedCollections.reserveCapacity(archive.collections.count)
        var estimatedBytes = 64

        for collection in archive.collections {
            let scopeData = try encoder.encode(collection.scope)
            let importsData = try collection.importedIDs.map { try encoder.encode($0) }
            let sourceKeyData = try collection.workspaceSourceKey.map { try encoder.encode($0) }
            let sourceKeysData = try collection.workspaceSourceKeys.map { try encoder.encode($0) }
            let externalKeyData = try collection.externalPromotedSourceKey.map { try encoder.encode($0) }
            let externalKeysData = try collection.externalPromotedSourceKeys.map { try encoder.encode($0) }
            let externalPinsData = try collection.externalPromotedSourcePins.map { try encoder.encode($0) }
            let scopeTokens = contentTokens[collection.scope]
            var noteDatas: [Data] = []
            noteDatas.reserveCapacity(collection.notes.count)
            estimatedBytes += scopeData.count
                + (importsData?.count ?? 0)
                + (sourceKeyData?.count ?? 0)
                + (sourceKeysData?.count ?? 0)
                + (externalKeyData?.count ?? 0)
                + (externalKeysData?.count ?? 0)
                + (externalPinsData?.count ?? 0)
                + 64

            for note in collection.notes {
                let fragment: Data
                if let token = scopeTokens?[note.id] {
                    let key = AgentNotesStore.NoteFragmentKey(
                        id: note.id,
                        contentToken: token,
                        text: note.text,
                        createdAt: note.createdAt,
                        updatedAt: note.updatedAt,
                        completedAt: note.completedAt,
                        status: note.status,
                        pendingAcceptanceAt: note.pendingAcceptanceAt,
                        reminderDateKey: note.reminderDate?.description,
                        pinnedAt: note.pinnedAt,
                        hasRichContent: note.richContent != nil
                    )
                    usedKeys.insert(key)
                    if let cached = noteFragments[key] {
                        fragment = cached
                    } else {
                        let fresh = try encoder.encode(note)
                        noteFragments[key] = fresh
                        fragment = fresh
                    }
                } else {
                    fragment = try encoder.encode(note)
                }
                noteDatas.append(fragment)
                estimatedBytes += fragment.count + 1
            }
            encodedCollections.append((
                scope: scopeData,
                notes: noteDatas,
                importedIDs: importsData,
                workspaceSourceKey: sourceKeyData,
                workspaceSourceKeys: sourceKeysData,
                externalPromotedSourceKey: externalKeyData,
                externalPromotedSourceKeys: externalKeysData,
                externalPromotedSourcePins: externalPinsData
            ))
        }

        if noteFragments.count > usedKeys.count {
            noteFragments = noteFragments.filter { usedKeys.contains($0.key) }
        }

        let pendingData = try archive.pendingPaneCollections.map { try encoder.encode($0) }
        if let pendingData {
            estimatedBytes += pendingData.count + 32
        }

        var output = Data(capacity: estimatedBytes)
        output.append(contentsOf: "{\"version\":".utf8)
        output.append(contentsOf: String(archive.version).utf8)
        output.append(contentsOf: ",\"collections\":[".utf8)
        for (collectionIndex, entry) in encodedCollections.enumerated() {
            if collectionIndex > 0 {
                output.append(0x2C) // ,
            }
            output.append(contentsOf: "{\"scope\":".utf8)
            output.append(entry.scope)
            output.append(contentsOf: ",\"notes\":[".utf8)
            for (noteIndex, noteData) in entry.notes.enumerated() {
                if noteIndex > 0 {
                    output.append(0x2C) // ,
                }
                output.append(noteData)
            }
            output.append(0x5D) // ]
            if let importsData = entry.importedIDs {
                output.append(contentsOf: ",\"importedIDs\":".utf8)
                output.append(importsData)
            }
            if let sourceKeyData = entry.workspaceSourceKey {
                output.append(contentsOf: ",\"workspaceSourceKey\":".utf8)
                output.append(sourceKeyData)
            }
            if let sourceKeysData = entry.workspaceSourceKeys {
                output.append(contentsOf: ",\"workspaceSourceKeys\":".utf8)
                output.append(sourceKeysData)
            }
            if let externalKeyData = entry.externalPromotedSourceKey {
                output.append(contentsOf: ",\"externalPromotedSourceKey\":".utf8)
                output.append(externalKeyData)
            }
            if let externalKeysData = entry.externalPromotedSourceKeys {
                output.append(contentsOf: ",\"externalPromotedSourceKeys\":".utf8)
                output.append(externalKeysData)
            }
            if let externalPinsData = entry.externalPromotedSourcePins {
                output.append(contentsOf: ",\"externalPromotedSourcePins\":".utf8)
                output.append(externalPinsData)
            }
            output.append(0x7D) // }
        }
        output.append(0x5D) // ]
        if let pendingData {
            output.append(contentsOf: ",\"pendingPaneCollections\":".utf8)
            output.append(pendingData)
        }
        output.append(0x7D) // }
        return output
    }

    package func decodeTransfer(_ data: Data, contentWrite: Bool) throws -> ManageRoomNotes.Operation {
        try AgentNotesStore.decodeTransferData(data, contentWrite: contentWrite)
    }

    package func write(_ data: Data?, using storage: RoomNotesStorageClient) throws {
        try storage.save(data)
    }

    package func stage(
        _ data: Data?,
        using stage: @Sendable (_ data: Data?) throws -> RoomNotesStorageClient.StagedWrite
    ) throws -> RoomNotesStorageClient.StagedWrite {
        try stage(data)
    }

    package func discard(_ staged: RoomNotesStorageClient.StagedWrite) {
        staged.discard()
    }
}
