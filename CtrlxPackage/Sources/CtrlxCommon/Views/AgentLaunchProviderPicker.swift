import CtrlxNetworking
import SwiftUI

@MainActor
public struct AgentLaunchProviderPicker: View {
    let agent: RoomLaunchAgent
    @Binding var selection: String?

    public init(agent: RoomLaunchAgent, selection: Binding<String?>) {
        self.agent = agent
        self._selection = selection
    }

    public var body: some View {
        let ordered = agent.orderedProviders
        let subscriptions = ordered.filter { $0.kind == .officialSubscription }
        let customAPIs = ordered.filter { $0.kind == .customAPI }
        let hasSections = !subscriptions.isEmpty && !customAPIs.isEmpty

        Picker(agent.id == "antigravity" ? "Authentication" : "Provider", selection: $selection) {
            Text(Self.autoMenuLabel(for: agent)).tag(String?.none)
            if hasSections {
                Section("Subscriptions") {
                    ForEach(subscriptions) { provider in
                        Text(Self.menuLabel(for: provider)).tag(Optional(provider.id))
                    }
                }
                Section("Custom API") {
                    ForEach(customAPIs) { provider in
                        Text(Self.menuLabel(for: provider)).tag(Optional(provider.id))
                    }
                }
            } else {
                ForEach(ordered) { provider in
                    Text(Self.menuLabel(for: provider)).tag(Optional(provider.id))
                }
            }
        }
        .pickerStyle(.menu)
    }

    /// Neutral label for the automatic (`nil`) selection row so directories
    /// with a `--here` project binding do not display a different global
    /// default account's quota or billing badge on the Auto item.
    public static func autoMenuLabel(for agent: RoomLaunchAgent) -> String {
        if agent.id == "antigravity" {
            if let defaultProvider = agent.defaultProvider {
                return "Auto · \(defaultProvider.name)"
            }
            return "Current CLI configuration"
        }
        if let defaultProvider = agent.defaultProvider {
            return "Auto (Project binding or \(defaultProvider.name))"
        }
        return "Auto (Project binding / CLI default)"
    }

    public static func menuLabel(for provider: AgentProviderOption) -> String {
        var parts: [String] = []
        if provider.isLimitReached == true {
            parts.append("⚠ \(provider.name)")
        } else {
            parts.append(provider.name)
        }
        if let subtitle = provider.subtitle, !subtitle.isEmpty {
            parts.append("— \(subtitle)")
        }
        if let badge = provider.storageBadge, !badge.isEmpty {
            parts.append("[\(badge)]")
        }
        return parts.joined(separator: " ")
    }
}
