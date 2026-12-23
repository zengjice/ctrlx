import Foundation

/// A saved assistant can have no running Agent. Only the Host binds its current pane.
public struct OrbiterBot: Identifiable, Codable, Equatable, Sendable {
    public enum Frequency: String, Codable, CaseIterable, Sendable {
        case manual
        case daily
        case weekly
    }

    public struct Schedule: Codable, Equatable, Sendable {
        public var frequency: Frequency = .manual
        public var hour = 9
        public var minute = 0
        public var weekday = 2
        public var changesOnly = true

        public init() { }

        public func next(after date: Date, calendar: Calendar = .current) -> Date? {
            guard frequency != .manual, (0...23).contains(hour), (0...59).contains(minute), (1...7).contains(weekday) else { return nil }
            var components = DateComponents(hour: hour, minute: minute, second: 0)
            if frequency == .weekly {
                components.weekday = weekday
            }
            return calendar.nextDate(after: date, matching: components, matchingPolicy: .nextTime, repeatedTimePolicy: .first)
        }
    }

    public enum Kind: String, Codable, Sendable {
        case custom
        case vocabulary
    }

    public enum State: String, Codable, Sendable {
        case active
        case disabled
        case archived
        case deleted
    }

    public var state: State?
    public var effectiveState: State {
        state ?? .active
    }

    public let id: UUID
    public var revision = 0
    public var name = ""
    public var icon = "✦"
    public var instructions = ""
    public var directory = ""
    public var engine = "codex"
    public var providerID: String?
    public var memory = ""
    public var materials: [String] = []
    public var schedule = Schedule()
    public var kind: Kind = .custom
    public var topic: String?
    public var sourceMessageID: UUID?

    public init(id: UUID = UUID()) {
        self.id = id
    }

    public var conversationID: String {
        "bot/\(id.uuidString)"
    }

    public var displayName: String {
        "\(icon) \(name)"
    }
}

public struct OrbiterEngineOption: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let providers: [AgentProviderOption]
    public let defaultProviderID: String?

    public init(id: String, name: String, providers: [AgentProviderOption] = [], defaultProviderID: String? = nil) {
        self.id = id
        self.name = name
        self.providers = providers
        self.defaultProviderID = defaultProviderID
    }
}

/// Directory entries stay small. Load a single configuration only when editing.
public struct OrbiterDirectory: Codable, Equatable, Sendable {
    public var lifecycleVersion: Int?
    public var managementVersion: Int?
    public var archived: [OrbieChatConversation]?
    public var availableEngines: [OrbiterEngineOption]?
    public let bots: [OrbieChatConversation]
    public let history: [OrbieChatConversation]
    public let vocabularyID: String?
    public let timeZoneID: String
    public let engine: String
    public let providerID: String?
    public let nextOffset: Int?

    public init(bots: [OrbieChatConversation], history: [OrbieChatConversation], vocabularyID: String?, timeZoneID: String, engine: String, providerID: String?, nextOffset: Int?, availableEngines: [OrbiterEngineOption]? = nil) {
        self.bots = bots
        self.history = history
        self.vocabularyID = vocabularyID
        self.timeZoneID = timeZoneID
        self.engine = engine
        self.providerID = providerID
        self.nextOffset = nextOffset
        self.availableEngines = availableEngines
    }
}

/// A scheduled run can fail before there is a pane or an Agent ID.
public struct OrbiterNotificationTarget: Codable, Equatable, Sendable {
    public let hostID: UUID
    public let botID: UUID

    public init(hostID: UUID, botID: UUID) {
        self.hostID = hostID
        self.botID = botID
    }

    public var conversationID: String {
        OrbiterBot(id: botID).conversationID
    }

    public var userInfo: [String: String] {
        ["orbiterHostID": hostID.uuidString, "orbiterBotID": botID.uuidString]
    }

    public init?(userInfo: [AnyHashable: Any]) {
        guard
            let host = userInfo["orbiterHostID"] as? String, let hostID = UUID(uuidString: host),
            let bot = userInfo["orbiterBotID"] as? String, let botID = UUID(uuidString: bot) else { return nil }
        self.init(hostID: hostID, botID: botID)
    }
}
