import Foundation
import os

/// Bounded in-memory LRU cache for staged temporary chat image previews,
/// isolated per Host and conversation scope so image bytes never enter `UserDefaults`.
@MainActor
final public class ChatStagedAttachmentCache {
    public struct Key: Hashable, Sendable {
        public let hostScope: String
        public let conversationScope: String
        public let path: String

        public init(hostScope: String, conversationScope: String, path: String) {
            self.hostScope = hostScope
            self.conversationScope = conversationScope
            self.path = path
        }
    }

    private struct Entry {
        package let data: Data
        package var order: UInt64
    }

    private struct Waiter {
        package let cancelled: OSAllocatedUnfairLock<Bool>
        package let shouldStore: @MainActor () -> Bool
    }

    private struct InFlight {
        package let id: UUID
        package var waiters: [UUID: Waiter]
        package let task: Task<Data?, Error>
    }

    public static let shared = ChatStagedAttachmentCache()

    public let maxEntries: Int
    public let maxTotalBytes: Int
    public let maxSingleEntryBytes: Int

    private var entries: [Key: Entry] = [:]
    private var totalBytes = 0
    private var sequence: UInt64 = 0
    private var clearGeneration: UInt64 = 0
    private var inFlight: [Key: InFlight] = [:]

    public init(
        maxEntries: Int = 32,
        maxTotalBytes: Int = 8 * 1_024 * 1_024,
        maxSingleEntryBytes: Int = 2 * 1_024 * 1_024
    ) {
        self.maxEntries = max(1, maxEntries)
        self.maxTotalBytes = max(1_024, maxTotalBytes)
        self.maxSingleEntryBytes = max(1_024, maxSingleEntryBytes)
    }

    public var count: Int {
        entries.count
    }

    public var isEmpty: Bool {
        entries.isEmpty
    }

    public var storedBytes: Int {
        totalBytes
    }

    public func data(for key: Key) -> Data? {
        guard var entry = entries[key] else { return nil }
        sequence &+= 1
        entry.order = sequence
        entries[key] = entry
        return entry.data
    }

    public func store(_ data: Data, for key: Key) {
        guard !data.isEmpty, data.count <= maxSingleEntryBytes else { return }
        if let existing = entries.removeValue(forKey: key) {
            totalBytes -= existing.data.count
        }
        sequence &+= 1
        entries[key] = Entry(data: data, order: sequence)
        totalBytes += data.count
        evictIfNeeded()
    }

    /// Moves cached image previews when a conversation transitions from an initial
    /// process-scoped key (e.g. `process:<runtimeID>`) to its durable conversation scope.
    public func migrate(hostScope: String, from oldConversationScope: String, to newConversationScope: String) {
        guard oldConversationScope != newConversationScope else { return }
        let moving = entries.filter { $0.key.hostScope == hostScope && $0.key.conversationScope == oldConversationScope }
        guard !moving.isEmpty else { return }
        for (oldKey, entry) in moving {
            entries.removeValue(forKey: oldKey)
            totalBytes -= entry.data.count
            let newKey = Key(hostScope: hostScope, conversationScope: newConversationScope, path: oldKey.path)
            if let existing = entries.removeValue(forKey: newKey) {
                totalBytes -= existing.data.count
            }
            entries[newKey] = entry
            totalBytes += entry.data.count
        }
        evictIfNeeded()
    }

    /// Returns cached bytes immediately or coalesces concurrent fetches per key.
    /// Stores fetched bytes only after `shouldStore` confirms the result is still valid
    /// and the cache has not been cleared or all waiters cancelled (P2-7).
    public func load(
        for key: Key,
        shouldStore: @escaping @MainActor () -> Bool = { true },
        fetcher: @escaping @MainActor () async throws -> Data?
    ) async throws -> Data? {
        if let cached = data(for: key) {
            return cached
        }
        let waiterID = UUID()
        let waiterCancelled = OSAllocatedUnfairLock(initialState: false)
        let waiter = Waiter(cancelled: waiterCancelled, shouldStore: shouldStore)
        let task: Task<Data?, Error>
        if var existing = inFlight[key] {
            existing.waiters[waiterID] = waiter
            inFlight[key] = existing
            task = existing.task
        } else {
            let flightID = UUID()
            let startClearGeneration = clearGeneration
            let created = Task<Data?, Error> { @MainActor in
                let result = try await fetcher()
                guard
                    !Task.isCancelled,
                    self.clearGeneration == startClearGeneration,
                    let active = self.inFlight[key],
                    active.id == flightID else {
                    return result
                }
                let hasValidWaiter = active.waiters.values.contains { entry in
                    !entry.cancelled.withLock { $0 } && entry.shouldStore()
                }
                if hasValidWaiter, let result, !result.isEmpty {
                    self.store(result, for: key)
                }
                return result
            }
            inFlight[key] = InFlight(id: flightID, waiters: [waiterID: waiter], task: created)
            task = created
        }
        defer {
            releaseWaiter(waiterID, for: key, task: task, cancelIfEmpty: false)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            waiterCancelled.withLock { $0 = true }
            Task { @MainActor in
                self.releaseWaiter(waiterID, for: key, task: task, cancelIfEmpty: true)
            }
        }
    }

    public func clear() {
        clearGeneration &+= 1
        entries.removeAll()
        totalBytes = 0
        let active = inFlight.values
        inFlight.removeAll()
        for item in active {
            item.task.cancel()
        }
    }

    private func releaseWaiter(_ waiterID: UUID, for key: Key, task: Task<Data?, Error>, cancelIfEmpty: Bool) {
        guard var current = inFlight[key], current.task == task else { return }
        current.waiters.removeValue(forKey: waiterID)
        if current.waiters.isEmpty {
            inFlight.removeValue(forKey: key)
            if cancelIfEmpty {
                task.cancel()
            }
        } else {
            inFlight[key] = current
        }
    }

    private func evictIfNeeded() {
        while entries.count > maxEntries || totalBytes > maxTotalBytes {
            guard
                let oldest = entries.min(by: { $0.value.order < $1.value.order })?.key,
                let removed = entries.removeValue(forKey: oldest) else {
                break
            }
            totalBytes -= removed.data.count
        }
    }
}
