import Dependencies
import Foundation
import Observation

/// Presentation belongs to the pane, independently of its native process.
@MainActor @Observable
final public class AgentChatPresentation {
    #if os(macOS)
        public static let platformDefaultShowsChat = false
    #else
        public static let platformDefaultShowsChat = true
    #endif

    private var modes: [String: Bool] = [:]
    @ObservationIgnored private let preferences: PreferencesService
    @ObservationIgnored private let defaultShowsChat: Bool

    public init(
        preferences: PreferencesService? = nil,
        defaultShowsChat: Bool = AgentChatPresentation.platformDefaultShowsChat
    ) {
        @Dependency(PreferencesService.self) var defaults
        self.preferences = preferences ?? defaults
        self.defaultShowsChat = defaultShowsChat
    }

    public func showsChat(for endpoint: AgentChatEndpoint) -> Bool {
        modes[endpoint.preferenceKey] ?? preferences.optionalBool(forKey: endpoint.preferenceKey) ?? defaultShowsChat
    }

    public func setChat(_ value: Bool, for endpoint: AgentChatEndpoint) {
        modes[endpoint.preferenceKey] = value
        preferences.setBool(value: value, forKey: endpoint.preferenceKey)
    }
}
