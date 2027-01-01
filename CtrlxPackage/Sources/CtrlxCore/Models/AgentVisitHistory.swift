import CtrlxNetworking
import Foundation

/// Device-local per-Agent visit timestamps keyed by durable `AgentID`
/// (`hostID::paneID`, never raw tmux `%N`). Shares the 7-day / 200-entry
/// retention policy of `RoomVisitHistory` and combines with Host-reported
/// `lastPaneInteractionAt` / `lastAgentActivityAt` for cross-device recency.
public struct AgentVisitHistory: Equatable, Sendable {
    public static let retentionInterval: TimeInterval = RoomVisitHistory.retentionInterval
    public static let maximumEntries = RoomVisitHistory.maximumEntries

    public private(set) var timestamps: [String: Date]

    public init(timestamps: [String: Date] = [:]) {
        self.timestamps = timestamps
    }

    public static func storageKey(for agentID: AgentID) -> String {
        "\(agentID.hostID.uuidString)::\(agentID.paneID.uuidString)"
    }

    public func lastVisited(_ agentID: AgentID, relativeTo now: Date? = nil) -> Date? {
        guard let visited = timestamps[Self.storageKey(for: agentID)] else { return nil }
        if let now, visited < now.addingTimeInterval(-Self.retentionInterval) {
            return nil
        }
        return visited
    }

    public mutating func record(_ agentID: AgentID, at now: Date = Date()) {
        let key = Self.storageKey(for: agentID)
        if let existing = timestamps[key], existing >= now {
            return
        }
        timestamps[key] = now
        prune(relativeTo: max(now, timestamps.values.max() ?? now))
    }

    public mutating func remove(_ agentID: AgentID) {
        timestamps.removeValue(forKey: Self.storageKey(for: agentID))
    }

    public mutating func removeHost(_ hostID: UUID) {
        let prefix = "\(hostID.uuidString)::"
        timestamps = timestamps.filter { !$0.key.hasPrefix(prefix) }
    }

    public mutating func prune(relativeTo now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Self.retentionInterval)
        timestamps = timestamps.filter { $0.value >= cutoff }
        if timestamps.count > Self.maximumEntries {
            let kept = timestamps.sorted { $0.value > $1.value }.prefix(Self.maximumEntries)
            timestamps = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
    }

    public func encoded() -> Data? {
        let raw = timestamps.mapValues(\.timeIntervalSince1970)
        return try? JSONEncoder().encode(raw)
    }

    public static func decoded(from data: Data?, relativeTo now: Date? = nil) -> Self {
        guard
            let data,
            let raw = try? JSONDecoder().decode([String: TimeInterval].self, from: data)
        else {
            return Self()
        }
        var history = Self(timestamps: raw.mapValues { Date(timeIntervalSince1970: $0) })
        if let now {
            history.prune(relativeTo: now)
        }
        return history
    }
}
