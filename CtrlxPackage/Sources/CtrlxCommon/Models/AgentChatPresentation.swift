import Dependencies
import Observation
import SwiftUI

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

    public func binding(for endpoint: AgentChatEndpoint) -> Binding<Bool> {
        Binding(get: { self.showsChat(for: endpoint) }, set: { self.setChat($0, for: endpoint) })
    }
}

private struct AgentChatPresentationKey: EnvironmentKey {
    static let defaultValue: AgentChatPresentation? = nil
}

public extension EnvironmentValues {
    @Entry var agentChatEnabled = false

    var agentChatPresentation: AgentChatPresentation? {
        get { self[AgentChatPresentationKey.self] }
        set { self[AgentChatPresentationKey.self] = newValue }
    }
}

public struct AgentChatDisplayModePicker: View {
    let endpoint: AgentChatEndpoint
    let presentation: AgentChatPresentation
    @Environment(\.agentChatEnabled) private var isEnabled

    public init(endpoint: AgentChatEndpoint, presentation: AgentChatPresentation) {
        self.endpoint = endpoint
        self.presentation = presentation
    }

    public var body: some View {
        if isEnabled {
            Picker("Display mode", selection: presentation.binding(for: endpoint)) {
                Label("Terminal", symbol: .terminal).tag(false)
                Label("Chat", symbol: .textBubbleFill).tag(true)
            }
            .labelStyle(.iconOnly).pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityIdentifier("agent-display-mode")
        }
    }
}
