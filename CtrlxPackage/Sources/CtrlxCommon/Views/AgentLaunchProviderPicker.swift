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

    public struct ProviderSection: Equatable, Sendable {
        public let title: String
        public let providers: [AgentProviderOption]
    }

    /// Groups provider options into explicit sections when both Subscriptions
    /// and Custom API entries exist, preserving uncategorized native options
    /// such as Antigravity ADC in a trailing "Other" section (`D08`).
    public static func groupedSections(for agent: RoomLaunchAgent) -> [ProviderSection]? {
        let ordered = agent.orderedProviders
        let subscriptions = ordered.filter { $0.kind == .officialSubscription }
        let customAPIs = ordered.filter { $0.kind == .customAPI }
        let other = ordered.filter { $0.kind == nil }
        guard !subscriptions.isEmpty && !customAPIs.isEmpty else {
            return nil
        }
        var sections = [
            ProviderSection(title: "Subscriptions", providers: subscriptions),
            ProviderSection(title: "Custom API", providers: customAPIs),
        ]
        if !other.isEmpty {
            sections.append(ProviderSection(title: "Other", providers: other))
        }
        return sections
    }

    public var body: some View {
        let ordered = agent.orderedProviders
        let sections = Self.groupedSections(for: agent)

        Picker(agent.id == "antigravity" ? "Authentication" : "Provider", selection: $selection) {
            Text(Self.autoMenuLabel(for: agent)).tag(String?.none)
            if let sections {
                ForEach(sections, id: \.title) { section in
                    Section(section.title) {
                        ForEach(section.providers) { provider in
                            Text(Self.menuLabel(for: provider)).tag(Optional(provider.id))
                        }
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
        if let defaultProvider = agent.defaultProvider {
            if agent.defaultsToOfficialProvider,
               defaultProvider.kind == .officialSubscription,
               !defaultProvider.id.contains(":") {
                return "Auto (Project binding / Official default)"
            }
            return "Auto (Project binding or \(defaultProvider.name))"
        }
        if agent.defaultsToOfficialProvider {
            return "Auto (Project binding / Official default)"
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
