import CoreGraphics
import CtrlxNetworking
import Dependencies
import Foundation
#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// Bounded, view-scoped LRU cache for decoded card thumbnails.
/// Keyed by SHA-256 `imageID` so replaced images never alias stale digests.
/// On macOS, ordinary panel hide (`orderOut`) cancels in-flight loads while retaining the
/// bounded (≤ 24 MiB) decoded cache for same-Room reopen; the cache is released when the
/// panel or view is disposed (switching Rooms, dismissing the panel/sheet, or closing the view).
@MainActor
final class RoomNoteDecodedThumbnailCache {
    struct Entry {
        let imageID: String
        let image: RoomNoteNativeImage
        let bytes: Int
    }

    private struct DecodeWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    @MainActor
    final private class InFlightLoad {
        struct Waiter {
            let id: UUID
            let note: RoomNoteSummary
            let fetch: (RoomNoteSummary) async throws -> RoomNoteImage?
            let continuation: CheckedContinuation<RoomNoteNativeImage?, any Error>
        }

        var waiters: [Waiter] = []
        var task: Task<Void, Never>?
    }

    private let maximumEntries: Int
    private let maximumDecodedBytes: Int
    private let maximumFailedEntries: Int
    private let maximumConcurrentDecodes: Int

    private var entries: [Entry] = []
    private var entryByID: [String: Int] = [:]
    private var totalBytes = 0
    private var failedOrder: [String] = []
    private var failedSet: Set<String> = []
    private var activeDecodes: Set<UUID> = []
    private var decodeWaiters: [DecodeWaiter] = []
    private var inFlightLoads: [String: InFlightLoad] = [:]

    @Dependency(RoomNoteThumbnailClient.self) private var thumbnails

    private(set) var cacheHits = 0
    private(set) var decodeCount = 0
    private(set) var failureHits = 0

    var entryCount: Int {
        entries.count
    }

    var decodedBytes: Int {
        totalBytes
    }

    init(
        maximumEntries: Int = 96,
        maximumDecodedBytes: Int = 24 * 1_024 * 1_024,
        maximumFailedEntries: Int = 128,
        maximumConcurrentDecodes: Int = 4
    ) {
        self.maximumEntries = maximumEntries
        self.maximumDecodedBytes = maximumDecodedBytes
        self.maximumFailedEntries = maximumFailedEntries
        self.maximumConcurrentDecodes = maximumConcurrentDecodes
    }

    /// Pure read-only lookup safe to call inside SwiftUI `body`.
    func peekImage(for imageID: String) -> RoomNoteNativeImage? {
        guard let index = entryByID[imageID] else { return nil }
        return entries[index].image
    }

    /// Synchronous hit path used before scheduling async work to prevent placeholder flashes.
    func cachedImage(for imageID: String) -> RoomNoteNativeImage? {
        guard let index = entryByID[imageID] else { return nil }
        let entry = touchEntry(at: index)
        cacheHits += 1
        return entry.image
    }

    /// Returns `true` when `imageID` previously fetched successfully but failed `CGImageSource` decode.
    func isKnownDecodeFailure(for imageID: String) -> Bool {
        guard failedSet.contains(imageID) else { return false }
        failureHits += 1
        return true
    }

    /// Loads and decodes the card thumbnail without intermediate PNG re-encoding.
    /// Concurrent callers for the same `imageID` share one in-flight fetch/decode;
    /// cancelling a single caller only cancels its own wait until the last waiter leaves.
    /// Throws on transient fetch errors or cancellation without negative-caching the failure.
    func image(
        for note: RoomNoteSummary,
        fetch: @escaping (RoomNoteSummary) async throws -> RoomNoteImage?
    ) async throws -> RoomNoteNativeImage? {
        guard let imageID = note.imageID else { return nil }
        if let hit = cachedImage(for: imageID) {
            return hit
        }
        if isKnownDecodeFailure(for: imageID) {
            return nil
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RoomNoteNativeImage?, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let hit = cachedImage(for: imageID) {
                    continuation.resume(returning: hit)
                    return
                }
                if isKnownDecodeFailure(for: imageID) {
                    continuation.resume(returning: nil)
                    return
                }
                let waiter = InFlightLoad.Waiter(
                    id: waiterID,
                    note: note,
                    fetch: fetch,
                    continuation: continuation
                )
                if let existing = inFlightLoads[imageID] {
                    existing.waiters.append(waiter)
                    return
                }
                let load = InFlightLoad()
                load.waiters = [waiter]
                inFlightLoads[imageID] = load
                load.task = Task { @MainActor [weak self] in
                    await self?.runInFlightLoad(load, imageID: imageID)
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelInFlightWaiter(waiterID, imageID: imageID) }
        }
    }

    private func runInFlightLoad(_ load: InFlightLoad, imageID: String) async {
        defer {
            if inFlightLoads[imageID] === load {
                inFlightLoads.removeValue(forKey: imageID)
            }
            if !load.waiters.isEmpty {
                let remaining = load.waiters
                load.waiters.removeAll()
                for waiter in remaining {
                    waiter.continuation.resume(throwing: CancellationError())
                }
            }
        }

        let slotID = UUID()
        do {
            try await acquireDecodeSlot(slotID)
        } catch {
            resolveAll(load, imageID: imageID, with: .failure(error))
            return
        }
        defer { releaseDecodeSlot(slotID) }

        while !load.waiters.isEmpty {
            if let hit = cachedImage(for: imageID) {
                resolveAll(load, imageID: imageID, with: .success(hit))
                return
            }
            if isKnownDecodeFailure(for: imageID) {
                resolveAll(load, imageID: imageID, with: .success(nil))
                return
            }
            guard !Task.isCancelled else { return }

            let leader = load.waiters[0]
            do {
                if let encoded = try await leader.fetch(leader.note) {
                    try Task.checkCancellation()
                    decodeCount += 1
                    if let cgImage = await thumbnails.decodeImage(encoded) {
                        try Task.checkCancellation()
                        let native = makeNativeImage(cgImage)
                        let bytes = max(1, cgImage.bytesPerRow * cgImage.height)
                        store(image: native, bytes: bytes, for: imageID)
                        resolveAll(load, imageID: imageID, with: .success(native))
                        return
                    }
                    try Task.checkCancellation()
                    recordDecodeFailure(imageID)
                    resolveAll(load, imageID: imageID, with: .success(nil))
                    return
                }
                try Task.checkCancellation()
                resolveMatchingNote(load, imageID: imageID, noteID: leader.note.id, with: .success(nil))
            } catch is CancellationError where Task.isCancelled {
                return
            } catch {
                resolveMatchingNote(load, imageID: imageID, noteID: leader.note.id, with: .failure(error))
            }
        }
    }

    private func resolveAll(
        _ load: InFlightLoad,
        imageID: String,
        with outcome: Result<RoomNoteNativeImage?, any Error>
    ) {
        if inFlightLoads[imageID] === load {
            inFlightLoads.removeValue(forKey: imageID)
        }
        let waiters = load.waiters
        load.waiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(with: outcome)
        }
    }

    private func resolveMatchingNote(
        _ load: InFlightLoad,
        imageID: String,
        noteID: UUID,
        with outcome: Result<RoomNoteNativeImage?, any Error>
    ) {
        var matching: [InFlightLoad.Waiter] = []
        var remaining: [InFlightLoad.Waiter] = []
        for waiter in load.waiters {
            if waiter.note.id == noteID {
                matching.append(waiter)
            } else {
                remaining.append(waiter)
            }
        }
        load.waiters = remaining
        if remaining.isEmpty, inFlightLoads[imageID] === load {
            inFlightLoads.removeValue(forKey: imageID)
        }
        for waiter in matching {
            waiter.continuation.resume(with: outcome)
        }
    }

    private func cancelInFlightWaiter(_ waiterID: UUID, imageID: String) {
        guard let load = inFlightLoads[imageID], let index = load.waiters.firstIndex(where: { $0.id == waiterID }) else { return }
        let waiter = load.waiters.remove(at: index)
        if load.waiters.isEmpty {
            inFlightLoads.removeValue(forKey: imageID)
            load.task?.cancel()
        }
        waiter.continuation.resume(throwing: CancellationError())
    }

    /// Drops decoded entries and failure markers for images no longer present in the Room's catalog.
    func prune(retaining validImageIDs: Set<String>) {
        guard !entries.isEmpty || !failedOrder.isEmpty else { return }
        if entries.contains(where: { !validImageIDs.contains($0.imageID) }) {
            entries.removeAll { !validImageIDs.contains($0.imageID) }
            rebuildIndex()
        }
        if failedOrder.contains(where: { !validImageIDs.contains($0) }) {
            failedOrder.removeAll { !validImageIDs.contains($0) }
            failedSet = Set(failedOrder)
        }
    }

    func removeAll() {
        entries.removeAll()
        entryByID.removeAll()
        totalBytes = 0
        failedOrder.removeAll()
        failedSet.removeAll()
        let active = inFlightLoads
        inFlightLoads.removeAll()
        for load in active.values {
            let waiters = load.waiters
            load.waiters.removeAll()
            load.task?.cancel()
            for waiter in waiters {
                waiter.continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func makeNativeImage(_ cgImage: CGImage) -> RoomNoteNativeImage {
        #if os(macOS)
            NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #else
            UIImage(cgImage: cgImage)
        #endif
    }

    @discardableResult
    private func touchEntry(at index: Int) -> Entry {
        let entry = entries[index]
        guard index < entries.count - 1 else { return entry }
        entries.remove(at: index)
        entries.append(entry)
        rebuildIndex()
        return entry
    }

    private func store(image: RoomNoteNativeImage, bytes: Int, for imageID: String) {
        if failedSet.remove(imageID) != nil {
            failedOrder.removeAll { $0 == imageID }
        }
        if let existingIndex = entryByID[imageID] {
            entries.remove(at: existingIndex)
        }
        guard bytes <= maximumDecodedBytes else {
            rebuildIndex()
            return
        }
        entries.append(Entry(imageID: imageID, image: image, bytes: bytes))
        rebuildIndex()
        while entries.count > 1, entries.count > maximumEntries || totalBytes > maximumDecodedBytes {
            entries.removeFirst()
            rebuildIndex()
        }
    }

    private func recordDecodeFailure(_ imageID: String) {
        if failedSet.insert(imageID).inserted {
            failedOrder.append(imageID)
            while failedOrder.count > maximumFailedEntries {
                let evicted = failedOrder.removeFirst()
                failedSet.remove(evicted)
            }
        }
    }

    private func rebuildIndex() {
        entryByID.removeAll(keepingCapacity: true)
        var bytes = 0
        for (index, entry) in entries.enumerated() {
            entryByID[entry.imageID] = index
            bytes += entry.bytes
        }
        totalBytes = bytes
    }

    private func acquireDecodeSlot(_ id: UUID) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if activeDecodes.count < maximumConcurrentDecodes {
                    activeDecodes.insert(id)
                    continuation.resume()
                } else {
                    decodeWaiters.append(.init(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelDecodeWaiter(id) }
        }
    }

    private func releaseDecodeSlot(_ id: UUID) {
        guard activeDecodes.remove(id) != nil else { return }
        while activeDecodes.count < maximumConcurrentDecodes, !decodeWaiters.isEmpty {
            let next = decodeWaiters.removeFirst()
            activeDecodes.insert(next.id)
            next.continuation.resume()
        }
    }

    private func cancelDecodeWaiter(_ id: UUID) {
        guard let index = decodeWaiters.firstIndex(where: { $0.id == id }) else { return }
        decodeWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
