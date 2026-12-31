import Foundation

/// Identifies the owning Host of a room across Mac (`local` + paired remotes) and iOS (paired remotes).
public enum RoomHostKey: Hashable, Sendable {
    case local
    case remote(hostID: String)

    public var storageKey: String {
        switch self {
        case .local:
            "local"
        case let .remote(hostID):
            "remote:\(hostID)"
        }
    }
}

/// Composite cross-Host room identity. Never key multiple Hosts by `sessionName` alone.
public struct CrossHostRoomKey: Hashable, Sendable {
    public let host: RoomHostKey
    public let sessionName: String

    public init(host: RoomHostKey, sessionName: String) {
        self.host = host
        self.sessionName = sessionName
    }

    public var storageKey: String {
        "\(host.storageKey)::\(sessionName)"
    }
}

/// Device-local visit timestamps used alongside Host `lastAgentActivityAt` and
/// `lastUserInteractionAt` so returning from a newly-handled room never makes it
/// vanish from the Recent section, including on older Hosts.
public struct RoomVisitHistory: Equatable, Sendable {
    public static let retentionInterval: TimeInterval = 7 * 24 * 60 * 60
    public static let maximumEntries = 200

    public private(set) var timestamps: [String: Date]

    public init(timestamps: [String: Date] = [:]) {
        self.timestamps = timestamps
    }

    public func lastVisited(host: RoomHostKey, sessionName: String) -> Date? {
        timestamps[CrossHostRoomKey(host: host, sessionName: sessionName).storageKey]
    }

    public mutating func record(host: RoomHostKey, sessionName: String, at now: Date = Date()) {
        guard !sessionName.isEmpty else { return }
        let key = CrossHostRoomKey(host: host, sessionName: sessionName).storageKey
        timestamps[key] = now
        prune(relativeTo: now)
    }

    public mutating func rename(host: RoomHostKey, from oldName: String, to newName: String) {
        guard oldName != newName, !newName.isEmpty else { return }
        let oldKey = CrossHostRoomKey(host: host, sessionName: oldName).storageKey
        guard let visited = timestamps.removeValue(forKey: oldKey) else { return }
        let newKey = CrossHostRoomKey(host: host, sessionName: newName).storageKey
        timestamps[newKey] = max(visited, timestamps[newKey] ?? .distantPast)
    }

    public mutating func remove(host: RoomHostKey, sessionName: String) {
        timestamps.removeValue(forKey: CrossHostRoomKey(host: host, sessionName: sessionName).storageKey)
    }

    public mutating func removeHost(_ host: RoomHostKey) {
        let prefix = "\(host.storageKey)::"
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

    public static func decoded(from data: Data?) -> Self {
        guard
            let data,
            let raw = try? JSONDecoder().decode([String: TimeInterval].self, from: data)
        else {
            return Self()
        }
        return Self(timestamps: raw.mapValues { Date(timeIntervalSince1970: $0) })
    }
}
