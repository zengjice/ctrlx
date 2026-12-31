import CtrlxNetworking
import Foundation

/// Display mode for the Rooms list (iOS) and Sidebar (macOS).
public enum RoomGroupingMode: String, Codable, Sendable, CaseIterable {
    case activityFirst = "activity_first"
    case byHost = "by_host"
}

/// How long an inactive room remains in the collapsible Recent section.
public enum RecentRoomsRetention: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case minutes15 = "15m"
    case minutes30 = "30m"
    case hours1 = "1h"
    case hours2 = "2h"
    case hours6 = "6h"
    case hours24 = "24h"
    case days7 = "7d"

    public static let defaultValue: Self = .minutes30

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .off: "Off"
        case .minutes15: "15 minutes"
        case .minutes30: "30 minutes"
        case .hours1: "1 hour"
        case .hours2: "2 hours"
        case .hours6: "6 hours"
        case .hours24: "24 hours"
        case .days7: "7 days"
        }
    }

    /// Retention window in seconds, or `nil` when the Recent section is disabled.
    public var window: TimeInterval? {
        switch self {
        case .off: nil
        case .minutes15: 15 * 60
        case .minutes30: 30 * 60
        case .hours1: 60 * 60
        case .hours2: 2 * 60 * 60
        case .hours6: 6 * 60 * 60
        case .hours24: 24 * 60 * 60
        case .days7: 7 * 24 * 60 * 60
        }
    }
}

/// Cross-Host activity priority tier used by iOS Rooms, macOS Sidebar, and Cmd+K Switcher.
public enum RoomActivityTier: Int, Comparable, Sendable, Equatable {
    case needsAttention = 0
    case working = 1
    case pinned = 2
    case recent = 3
    case quiet = 4

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var isActiveSection: Bool {
        switch self {
        case .needsAttention,
             .working:
            true
        case .pinned,
             .recent,
             .quiet:
            false
        }
    }
}

/// Platform-neutral input describing one room from any local or remote Host.
public struct CrossHostRoomInput<Payload> {
    public let key: CrossHostRoomKey
    public let hostDisplayName: String
    public let hostOrderIndex: Int
    public let roomOrderIndex: Int?
    public let isHostOnline: Bool
    public let isOrbie: Bool
    public let isPinned: Bool
    public let displayedState: CLIRoomState?
    public let hasPendingQuestions: Bool
    public let hasProgress: Bool
    public let hasActiveWorkflow: Bool
    public let hasWorkflowAttention: Bool
    public let lastAgentActivityAt: Date?
    public let lastUserInteractionAt: Date?
    public let localLastVisitedAt: Date?
    public let searchableTexts: [String]
    public let payload: Payload

    public init(
        key: CrossHostRoomKey,
        hostDisplayName: String,
        hostOrderIndex: Int,
        roomOrderIndex: Int? = nil,
        isHostOnline: Bool,
        isOrbie: Bool,
        isPinned: Bool,
        displayedState: CLIRoomState?,
        hasPendingQuestions: Bool,
        hasProgress: Bool,
        hasActiveWorkflow: Bool,
        hasWorkflowAttention: Bool,
        lastAgentActivityAt: Date?,
        lastUserInteractionAt: Date?,
        localLastVisitedAt: Date?,
        searchableTexts: [String],
        payload: Payload
    ) {
        self.key = key
        self.hostDisplayName = hostDisplayName
        self.hostOrderIndex = hostOrderIndex
        self.roomOrderIndex = roomOrderIndex
        self.isHostOnline = isHostOnline
        self.isOrbie = isOrbie
        self.isPinned = isPinned
        self.displayedState = displayedState
        self.hasPendingQuestions = hasPendingQuestions
        self.hasProgress = hasProgress
        self.hasActiveWorkflow = hasActiveWorkflow
        self.hasWorkflowAttention = hasWorkflowAttention
        self.lastAgentActivityAt = lastAgentActivityAt
        self.lastUserInteractionAt = lastUserInteractionAt
        self.localLastVisitedAt = localLastVisitedAt
        self.searchableTexts = searchableTexts
        self.payload = payload
    }

    public var effectiveRecencyTimestamp: Date? {
        [lastAgentActivityAt, lastUserInteractionAt, localLastVisitedAt].compactMap { $0 }.max()
    }
}

/// Classified cross-Host room entry ready for rendering or searching.
public struct CrossHostRoomEntry<Payload>: Identifiable {
    public var id: CrossHostRoomKey {
        key
    }

    public let key: CrossHostRoomKey
    public let hostDisplayName: String
    public let hostOrderIndex: Int
    public let roomOrderIndex: Int?
    public let isHostOnline: Bool
    public let isOrbie: Bool
    public let isPinned: Bool
    public let tier: RoomActivityTier
    public let effectiveRecencyTimestamp: Date?
    public let searchableTexts: [String]
    public let payload: Payload
}

/// Per-Host activity counters used on collapsed Host headers (iOS & macOS).
public struct CrossHostHostSummary: Equatable, Sendable {
    public let host: RoomHostKey
    public let attentionCount: Int
    public let workingCount: Int
    public let pinnedCount: Int
    public let totalCount: Int

    public var activeCount: Int {
        attentionCount + workingCount
    }

    public init(
        host: RoomHostKey,
        attentionCount: Int = 0,
        workingCount: Int = 0,
        pinnedCount: Int = 0,
        totalCount: Int = 0
    ) {
        self.host = host
        self.attentionCount = attentionCount
        self.workingCount = workingCount
        self.pinnedCount = pinnedCount
        self.totalCount = totalCount
    }

    /// Compact summary label displayed next to a Host title when collapsed.
    public func summaryText(isOnline: Bool, isConnecting: Bool = false) -> String {
        if !isOnline {
            return isConnecting ? "Connecting…" : "Offline"
        }
        if attentionCount > 0 {
            return "\(attentionCount) attention · \(totalCount)"
        }
        if workingCount > 0 {
            return "\(workingCount) active · \(totalCount)"
        }
        if totalCount == 0 {
            return "No active rooms"
        }
        return totalCount == 1 ? "1 room" : "\(totalCount) rooms"
    }
}

/// Cross-Host layout output consumed identically by iOS `RoomListView`,
/// macOS Sidebar, and macOS `RoomSwitcherView`.
public struct CrossHostRoomsLayout<Payload> {
    public let pinnedRooms: [CrossHostRoomEntry<Payload>]
    public let activeRooms: [CrossHostRoomEntry<Payload>]
    public let recentRooms: [CrossHostRoomEntry<Payload>]
    public let allEntries: [CrossHostRoomEntry<Payload>]
    public let hostSummaries: [RoomHostKey: CrossHostHostSummary]

    public var hasTopRooms: Bool {
        !pinnedRooms.isEmpty || !activeRooms.isEmpty || !recentRooms.isEmpty
    }

    public func summary(for host: RoomHostKey) -> CrossHostHostSummary {
        hostSummaries[host] ?? CrossHostHostSummary(host: host)
    }
}

public enum CrossHostRoomGrouping {
    /// Default retention window (30 minutes) for the collapsible Recent section.
    public static let recentWindow: TimeInterval = RecentRoomsRetention.defaultValue.window ?? 30 * 60
    /// Maximum rooms shown in the collapsible Recent section.
    public static let recentLimit = 5

    public static func classify<Payload>(
        _ input: CrossHostRoomInput<Payload>,
        now: Date,
        recentWindow: TimeInterval? = CrossHostRoomGrouping.recentWindow
    ) -> RoomActivityTier {
        guard input.isHostOnline else { return .quiet }
        if input.displayedState == .waiting || input.hasPendingQuestions || input.hasWorkflowAttention {
            return .needsAttention
        }
        // Orbie system rooms only surface into Active when waiting for human input/approval.
        if input.isOrbie {
            return .quiet
        }
        if input.displayedState == .working || input.hasProgress || input.hasActiveWorkflow {
            return .working
        }
        if input.isPinned {
            return .pinned
        }
        if
            let recentWindow,
            recentWindow > 0,
            let recency = input.effectiveRecencyTimestamp,
            now.timeIntervalSince(recency) <= recentWindow
        {
            return .recent
        }
        return .quiet
    }

    public static func layout<Payload>(
        _ inputs: [CrossHostRoomInput<Payload>],
        now: Date = Date(),
        recentWindow: TimeInterval? = CrossHostRoomGrouping.recentWindow,
        recentLimit: Int = CrossHostRoomGrouping.recentLimit
    ) -> CrossHostRoomsLayout<Payload> {
        let entries = inputs.map { input in
            CrossHostRoomEntry(
                key: input.key,
                hostDisplayName: input.hostDisplayName,
                hostOrderIndex: input.hostOrderIndex,
                roomOrderIndex: input.roomOrderIndex,
                isHostOnline: input.isHostOnline,
                isOrbie: input.isOrbie,
                isPinned: input.isPinned,
                tier: classify(input, now: now, recentWindow: recentWindow),
                effectiveRecencyTimestamp: input.effectiveRecencyTimestamp,
                searchableTexts: input.searchableTexts,
                payload: input.payload
            )
        }

        let sortedAll = entries.sorted(by: compareEntries)
        // Pinned rooms stay fixed in their own top section regardless of live status or recency.
        let pinned = entries
            .filter { $0.isHostOnline && !$0.isOrbie && $0.isPinned }
            .sorted(by: compareStableSpatialOrder)
        // Active rooms exclude pinned non-Orbie rooms (already shown in Pinned) and use
        // deterministic spatial order so waiting/working flips and agent hooks never shuffle rows.
        let active = entries
            .filter { $0.isHostOnline && $0.tier.isActiveSection && !($0.isPinned && !$0.isOrbie) }
            .sorted(by: compareStableSpatialOrder)
        let recent = Array(sortedAll.filter { $0.tier == .recent }.prefix(max(0, recentLimit)))

        var counts: [RoomHostKey: (attention: Int, working: Int, pinned: Int, total: Int)] = [:]
        for entry in entries {
            var current = counts[entry.key.host] ?? (0, 0, 0, 0)
            current.total += 1
            if entry.isHostOnline {
                switch entry.tier {
                case .needsAttention:
                    current.attention += 1
                case .working:
                    current.working += 1
                case .pinned,
                     .recent,
                     .quiet:
                    break
                }
                if entry.isPinned {
                    current.pinned += 1
                }
            }
            counts[entry.key.host] = current
        }

        var keyedSummaries: [RoomHostKey: CrossHostHostSummary] = [:]
        for (host, value) in counts {
            keyedSummaries[host] = CrossHostHostSummary(
                host: host,
                attentionCount: value.attention,
                workingCount: value.working,
                pinnedCount: value.pinned,
                totalCount: value.total
            )
        }

        return CrossHostRoomsLayout(
            pinnedRooms: pinned,
            activeRooms: active,
            recentRooms: recent,
            allEntries: sortedAll,
            hostSummaries: keyedSummaries
        )
    }

    /// Multi-word case-insensitive cross-Host search, ranked by online availability and activity tier.
    public static func search<Payload>(
        _ entries: [CrossHostRoomEntry<Payload>],
        query: String
    ) -> [CrossHostRoomEntry<Payload>] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return entries }
        return entries.filter { entry in
            words.allSatisfy { word in
                entry.searchableTexts.contains { $0.localizedStandardContains(word) }
            }
        }
        .sorted(by: compareEntries)
    }

    private static func compareStableSpatialOrder<Payload>(
        _ lhs: CrossHostRoomEntry<Payload>,
        _ rhs: CrossHostRoomEntry<Payload>
    ) -> Bool {
        if lhs.isHostOnline != rhs.isHostOnline {
            return lhs.isHostOnline
        }
        if lhs.hostOrderIndex != rhs.hostOrderIndex {
            return lhs.hostOrderIndex < rhs.hostOrderIndex
        }
        switch (lhs.roomOrderIndex, rhs.roomOrderIndex) {
        case let (lIndex?, rIndex?) where lIndex != rIndex:
            return lIndex < rIndex
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        default:
            break
        }
        let nameOrder = lhs.key.sessionName.localizedCaseInsensitiveCompare(rhs.key.sessionName)
        if nameOrder != .orderedSame {
            return nameOrder == .orderedAscending
        }
        if lhs.key.sessionName != rhs.key.sessionName {
            return lhs.key.sessionName < rhs.key.sessionName
        }
        return lhs.key.storageKey < rhs.key.storageKey
    }

    private static func compareEntries<Payload>(
        _ lhs: CrossHostRoomEntry<Payload>,
        _ rhs: CrossHostRoomEntry<Payload>
    ) -> Bool {
        if lhs.isHostOnline != rhs.isHostOnline {
            return lhs.isHostOnline
        }
        if lhs.tier != rhs.tier {
            return lhs.tier < rhs.tier
        }
        let lTime = lhs.effectiveRecencyTimestamp ?? .distantPast
        let rTime = rhs.effectiveRecencyTimestamp ?? .distantPast
        if lTime != rTime {
            return lTime > rTime
        }
        return compareStableSpatialOrder(lhs, rhs)
    }
}

/// Compact relative timestamp formatter for Active/Recent rows (e.g. "now", "5m ago", "2h ago").
public enum RoomActivityRelativeTime {
    public static func label(for date: Date?, relativeTo now: Date = Date()) -> String? {
        guard let date else { return nil }
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 {
            return "now"
        }
        let minutes = seconds / 60
        if minutes < 60 {
            return "\(minutes)m ago"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours)h ago"
        }
        let days = hours / 24
        return "\(days)d ago"
    }
}
