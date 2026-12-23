import Foundation

/// A Provider choice shown by a Viewer. Provider configuration and credentials
/// stay on the Host; the Viewer only sends the selected identifier back.
///
/// Managed official subscription accounts use the same option type with scoped
/// IDs (`openai:<shortID>`, `anthropic:<shortID>`), keeping all wire protocols
/// unchanged across Mac, iOS, CLI, Workflow, and Fork/Handoff.
public struct AgentProviderOption: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case officialSubscription = "official_subscription"
        case customAPI = "custom_api"
    }

    public let id: String
    public let name: String
    /// Optional grouping hint (`official_subscription` vs `custom_api`).
    public let kind: Kind?
    /// Optional secondary status text such as cached remaining quota (`84% left · resets in 2h`).
    public let subtitle: String?
    /// True when the latest cached quota observation indicates the account hit its rate limit.
    public let isLimitReached: Bool?
    /// Optional short storage indicator (`Vault`, `Legacy`, `Local`).
    public let storageBadge: String?

    public init(
        id: String,
        name: String,
        kind: Kind? = nil,
        subtitle: String? = nil,
        isLimitReached: Bool? = nil,
        storageBadge: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.subtitle = subtitle
        self.isLimitReached = isLimitReached
        self.storageBadge = storageBadge
    }
}
