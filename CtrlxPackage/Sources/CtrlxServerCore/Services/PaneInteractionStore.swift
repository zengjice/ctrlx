import CtrlxCore
import Dependencies
import Foundation
import Logging

/// Persists Host-side per-pane user interaction recency in Unix milliseconds
/// keyed by durable `paneUUID` (never raw tmux `%N`) so rapid switches across
/// Agents in the same Room or Folder retain exact cross-device ordering across
/// `.iso8601` wire encoders and App restarts.
@MainActor
final package class PaneInteractionStore {
    private static let storageKey = "paneUserInteraction.v1"
    package static let retentionInterval: TimeInterval = 30 * 24 * 60 * 60
    package static let maximumEntries = 500
    package static let samePanePersistThrottle: TimeInterval = 5

    @Dependency(PreferencesService.self) private var preferences
    private let logger = Logger(label: "com.jicezeng.ctrlx.pane-interaction")
    private var interactionsMs: [UUID: Int64] = [:]
    private var lastPersistedPaneID: UUID?
    private var lastPersistedWallMs: Int64 = .min
    private var hasPendingPersist = false
    private var pendingPersistTask: Task<Void, Never>?
    package var persistNow: @MainActor () -> Date = { Date() }
    package var persistSleep: @MainActor @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    package init() {
        guard let data = preferences.data(Self.storageKey) else { return }
        do {
            self.interactionsMs = try JSONDecoder().decode([UUID: Int64].self, from: data)
        } catch {
            logger.warning("Could not load pane user interaction history: \(error)")
        }
    }

    package func lastInteractionMs(for paneID: UUID) -> Int64? {
        interactionsMs[paneID]
    }

    package func lastInteraction(for paneID: UUID) -> Date? {
        interactionsMs[paneID].map { Date(timeIntervalSince1970: Double($0) / 1_000) }
    }

    /// Records a millisecond-precision interaction timestamp for `paneID`.
    /// Rejects stale/out-of-order timestamps (`<= existing`). Persists immediately
    /// on pane switches and schedules a single coalesced trailing flush whenever
    /// repeated same-pane writes fall within `samePanePersistThrottle` of the last
    /// actual disk write, keeping real flush spacing >= 5s while ensuring the latest
    /// timestamp survives restarts.
    @discardableResult
    package func record(_ date: Date, for paneID: UUID) -> Int64? {
        let ms = Int64((date.timeIntervalSince1970 * 1_000).rounded())
        guard ms > (interactionsMs[paneID] ?? .min) else { return nil }
        interactionsMs[paneID] = ms
        let wallMs = currentWallMs()
        let switchedPane = lastPersistedPaneID != paneID
        let throttleMs = Int64(Self.samePanePersistThrottle * 1_000)
        let elapsedSincePersist = lastPersistedWallMs == .min ? throttleMs : max(0, wallMs - lastPersistedWallMs)
        if switchedPane || elapsedSincePersist >= throttleMs {
            cancelPendingPersist()
            let referenceMs = max(ms, interactionsMs.values.max() ?? ms)
            prune(relativeToMs: referenceMs)
            persist()
            lastPersistedPaneID = paneID
            lastPersistedWallMs = wallMs
        } else {
            hasPendingPersist = true
            let remainingMs = max(1, throttleMs - elapsedSincePersist)
            schedulePendingPersist(delayMs: remainingMs, paneID: paneID)
        }
        return ms
    }

    package func flushPendingPersist() {
        guard hasPendingPersist else { return }
        cancelPendingPersist()
        if let maxEntry = interactionsMs.max(by: { $0.value < $1.value }) {
            prune(relativeToMs: maxEntry.value)
            lastPersistedPaneID = maxEntry.key
        }
        lastPersistedWallMs = currentWallMs()
        persist()
    }

    package func remove(for paneID: UUID) {
        guard interactionsMs.removeValue(forKey: paneID) != nil else { return }
        if lastPersistedPaneID == paneID {
            lastPersistedPaneID = nil
        }
        cancelPendingPersist()
        lastPersistedWallMs = currentWallMs()
        persist()
    }

    private func currentWallMs() -> Int64 {
        Int64((persistNow().timeIntervalSince1970 * 1_000).rounded())
    }

    private func schedulePendingPersist(delayMs: Int64, paneID: UUID) {
        guard pendingPersistTask == nil else { return }
        pendingPersistTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.persistSleep(.milliseconds(delayMs))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self.pendingPersistTask = nil
            guard self.hasPendingPersist else { return }
            self.hasPendingPersist = false
            if let maxEntry = self.interactionsMs.max(by: { $0.value < $1.value }) {
                self.prune(relativeToMs: maxEntry.value)
                self.lastPersistedPaneID = maxEntry.key
            } else {
                self.lastPersistedPaneID = paneID
            }
            self.lastPersistedWallMs = self.currentWallMs()
            self.persist()
        }
    }

    private func cancelPendingPersist() {
        hasPendingPersist = false
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
    }

    private func prune(relativeToMs nowMs: Int64) {
        let cutoffMs = nowMs - Int64(Self.retentionInterval * 1_000)
        interactionsMs = interactionsMs.filter { $0.value >= cutoffMs }
        if interactionsMs.count > Self.maximumEntries {
            let kept = interactionsMs.sorted { $0.value > $1.value }.prefix(Self.maximumEntries)
            interactionsMs = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
    }

    private func persist() {
        do {
            try preferences.setData(JSONEncoder().encode(interactionsMs), Self.storageKey)
        } catch {
            logger.warning("Could not save pane user interaction history: \(error)")
        }
    }
}
