import Dependencies
import Foundation

/// Persisted reading position for a single chat route/source/page.
/// Display-only: never grants send, file, form, or read-acknowledgement authority.
public struct ChatScrollPosition: Codable, Equatable, Sendable {
    public let follow: Bool
    public let anchorMessageID: UUID?
    public let anchorOffsetTop: Double
    public let scrollY: Double
    public let conversationID: String?
    public let creationID: UUID?

    public init(
        follow: Bool,
        anchorMessageID: UUID? = nil,
        anchorOffsetTop: Double = 0,
        scrollY: Double = 0,
        conversationID: String? = nil,
        creationID: UUID? = nil
    ) {
        self.follow = follow
        self.anchorMessageID = follow ? nil : anchorMessageID
        self.anchorOffsetTop = (!follow && anchorOffsetTop.isFinite) ? anchorOffsetTop : 0
        self.scrollY = scrollY.isFinite ? max(0, scrollY) : 0
        self.conversationID = conversationID?.isEmpty == false ? conversationID : nil
        self.creationID = creationID
    }

    public static func following(conversationID: String? = nil, creationID: UUID? = nil) -> Self {
        Self(follow: true, conversationID: conversationID, creationID: creationID)
    }

    package func matches(conversationID currentConversationID: String?, creationID currentCreationID: UUID?) -> Bool {
        if
            let saved = conversationID, !saved.isEmpty,
            let current = currentConversationID, !current.isEmpty,
            saved != current {
            return false
        }
        if let saved = creationID, let current = currentCreationID, saved != current {
            return false
        }
        return true
    }
}

/// Device-local bounded LRU store for chat reading positions across reloads and app restarts.
@MainActor
final public class ChatScrollStateStore {
    private static let storageKey = "chat.scroll.positions.v1"
    private static let maxPersistedEntries = 40

    private struct Record: Codable, Equatable {
        package let key: String
        package var position: ChatScrollPosition
    }

    private let preferences: PreferencesService
    private var entries: [Record]

    public init(preferences: PreferencesService? = nil) {
        @Dependency(PreferencesService.self) var defaults
        let resolved = preferences ?? defaults
        self.preferences = resolved
        self.entries = Self.load(from: resolved)
    }

    public func position(for key: String, conversationID: String? = nil, creationID: UUID? = nil) -> ChatScrollPosition? {
        reloadFromPreferences()
        guard let record = entries.first(where: { $0.key == key }) else { return nil }
        guard record.position.matches(conversationID: conversationID, creationID: creationID) else { return nil }
        return record.position
    }

    public func save(_ position: ChatScrollPosition, for key: String) {
        reloadFromPreferences()
        if let existing = entries.first(where: { $0.key == key }), existing.position == position {
            return
        }
        entries.removeAll { $0.key == key }
        entries.insert(Record(key: key, position: position), at: 0)
        if entries.count > Self.maxPersistedEntries {
            entries.removeLast(entries.count - Self.maxPersistedEntries)
        }
        persist()
    }

    public func remove(for key: String) {
        reloadFromPreferences()
        let before = entries.count
        entries.removeAll { $0.key == key }
        if entries.count != before {
            persist()
        }
    }

    private func reloadFromPreferences() {
        entries = Self.load(from: preferences)
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        preferences.setData(value: data, forKey: Self.storageKey)
    }

    private static func load(from preferences: PreferencesService) -> [Record] {
        guard
            let data = preferences.data(forKey: storageKey),
            let decoded = try? JSONDecoder().decode([Record].self, from: data) else {
            return []
        }
        return Array(decoded.prefix(maxPersistedEntries))
    }
}
