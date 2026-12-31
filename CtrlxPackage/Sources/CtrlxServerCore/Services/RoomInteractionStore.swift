import CtrlxCore
import Dependencies
import Foundation
import Logging

/// Persists Host-side user interaction recency by durable room `sessionID`
/// so `Recent` ordering survives App restarts without relying on noisy tmux
/// terminal output (`window_activity` / `session_activity`).
@MainActor
final package class RoomInteractionStore {
    private static let storageKey = "roomUserInteraction.v1"
    package static let retentionInterval: TimeInterval = 30 * 24 * 60 * 60
    package static let maximumEntries = 500
    package static let sameRoomPersistThrottle: TimeInterval = 5

    @Dependency(PreferencesService.self) private var preferences
    private let logger = Logger(label: "com.jicezeng.ctrlx.room-interaction")
    private var interactions: [UUID: Date] = [:]
    private var lastPersistedSessionID: UUID?
    private var lastPersistedAt: Date = .distantPast

    package init() {
        guard let data = preferences.data(Self.storageKey) else { return }
        do {
            self.interactions = try JSONDecoder().decode([UUID: Date].self, from: data)
        } catch {
            logger.warning("Could not load room user interaction history: \(error)")
        }
    }

    package func lastInteraction(for sessionID: UUID) -> Date? {
        interactions[sessionID]
    }

    /// Records a 1-second-precision interaction timestamp matching the wire's
    /// ISO-8601 granularity. Persists immediately on room switches and throttles
    /// disk writes for repeated interactions inside the same room.
    @discardableResult
    package func record(_ date: Date, for sessionID: UUID) -> Bool {
        let rounded = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        guard rounded > (interactions[sessionID] ?? .distantPast) else { return false }
        interactions[sessionID] = rounded
        let switchedRoom = lastPersistedSessionID != sessionID
        if switchedRoom || rounded.timeIntervalSince(lastPersistedAt) >= Self.sameRoomPersistThrottle {
            let referenceNow = max(rounded, interactions.values.max() ?? rounded)
            prune(relativeTo: referenceNow)
            persist()
            lastPersistedSessionID = sessionID
            lastPersistedAt = rounded
        }
        return true
    }

    package func remove(for sessionID: UUID) {
        guard interactions.removeValue(forKey: sessionID) != nil else { return }
        if lastPersistedSessionID == sessionID {
            lastPersistedSessionID = nil
        }
        persist()
    }

    private func prune(relativeTo now: Date) {
        let cutoff = now.addingTimeInterval(-Self.retentionInterval)
        interactions = interactions.filter { $0.value >= cutoff }
        if interactions.count > Self.maximumEntries {
            let kept = interactions.sorted { $0.value > $1.value }.prefix(Self.maximumEntries)
            interactions = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
    }

    private func persist() {
        do {
            try preferences.setData(JSONEncoder().encode(interactions), Self.storageKey)
        } catch {
            logger.warning("Could not save room user interaction history: \(error)")
        }
    }
}
