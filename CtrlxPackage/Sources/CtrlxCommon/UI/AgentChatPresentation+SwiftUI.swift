import SwiftUI

public extension AgentChatPresentation {
    func binding(for endpoint: AgentChatEndpoint) -> Binding<Bool> {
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
