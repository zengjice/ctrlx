import Foundation

// MARK: - PluginPresentation

/// The per-plugin presentation bundle iOS uses to render sidebar icons/names
/// and badges, without knowing anything about the plugin itself. Sourced from
/// each plugin's manifest and pushed to iOS via `plugin_presentations` (spec §7.2).
///
/// iOS holds these in an in-memory dictionary keyed by `id` and full-replaces on
/// every push; it never persists to disk (the Mac re-pushes the complete set on
/// every viewer connect — spec §7.3).
public struct PluginPresentation: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let version: String
    public let displayName: String
    public let shortName: String
    /// Accent color as a hex string (e.g. "#cb6f3a").
    public let color: String
    /// Base64-encoded PNG icon bytes, if the plugin ships one.
    public let iconB64: String?
    /// Optional Provider choices. Older Hosts omit this field, so Viewers must
    /// keep their launch UI unchanged instead of sending an unsupported ID.
    public let providers: [AgentProviderOption]?
    /// The Host's configured Provider for new sessions. `nil` follows the
    /// Host's default (Official default on Hosts that advertise
    /// `defaultsToOfficialProvider == true`, or CLI configuration otherwise).
    public let defaultProviderID: String?
    /// Advertises that unconfigured `Auto` launches for this plugin fall back
    /// to CtrlX's built-in official login rather than ambient native CLI config.
    /// Older Hosts omit this field (`nil`), so Viewers keep displaying CLI default.
    public let defaultsToOfficialProvider: Bool?

    public init(
        id: String,
        version: String,
        displayName: String,
        shortName: String,
        color: String,
        iconB64: String? = nil,
        providers: [AgentProviderOption]? = nil,
        defaultProviderID: String? = nil,
        defaultsToOfficialProvider: Bool? = nil
    ) {
        self.id = id
        self.version = version
        self.displayName = displayName
        self.shortName = shortName
        self.color = color
        self.iconB64 = iconB64
        self.providers = providers
        self.defaultProviderID = defaultProviderID
        self.defaultsToOfficialProvider = defaultsToOfficialProvider
    }

    /// Copies the manifest-owned presentation while attaching Host settings.
    public func withProviders(
        _ providers: [AgentProviderOption],
        defaultProviderID: String?,
        defaultsToOfficialProvider: Bool? = nil
    ) -> Self {
        Self(
            id: id,
            version: version,
            displayName: displayName,
            shortName: shortName,
            color: color,
            iconB64: iconB64,
            providers: providers,
            defaultProviderID: defaultProviderID,
            defaultsToOfficialProvider: defaultsToOfficialProvider
        )
    }
}
