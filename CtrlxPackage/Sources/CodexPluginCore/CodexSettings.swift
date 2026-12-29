import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Codex's reasoning-effort override for a custom Provider.
///
/// `nil` on a profile follows the user's Codex configuration. Keeping this on
/// the Provider makes the selected launch model and its thinking level a single
/// Host-owned choice for New Agent, Fork and recovery.
public enum CodexReasoningEffort: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case none
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max
    case ultra

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .none: "None"
        case .minimal: "Minimal"
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        case .xhigh: "Extra High"
        case .max: "Max"
        case .ultra: "Ultra"
        }
    }
}

public struct CodexProviderProfile: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var name: String
    public var baseURL: String
    public var model: String
    public var models: [String]?

    public var modelIDs: [String] {
        AgentProviderModels.ids(defaultModel: model, models: models)
    }

    public var environmentKey: String
    public var reasoningEffort: CodexReasoningEffort?
    /// Storage mode for this provider's API key (`vault_data_protection`,
    /// `loopback_direct`, or `legacy_login_keychain` / `nil`).
    public var storageMode: String?

    var isValid: Bool {
        let validURL: Bool = if let url = URL(string: baseURL), let host = url.host, !host.isEmpty {
            if storageMode == "vault_data_protection" {
                url.scheme?.lowercased() == "https" && url.user == nil && url.password == nil
            } else {
                url.scheme == "http" || url.scheme == "https"
            }
        } else {
            false
        }
        return CodexSettings.isValidProviderID(id)
            && CodexSettings.isValidEnvironmentKey(environmentKey)
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && validURL
            && AgentProviderModels.isValid(defaultModel: model, models: models)
    }

    public init(
        id: String,
        name: String,
        baseURL: String,
        model: String,
        models: [String]? = nil,
        environmentKey: String,
        reasoningEffort: CodexReasoningEffort? = nil,
        storageMode: String? = nil
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.model = model
        self.models = models
        self.environmentKey = environmentKey
        self.reasoningEffort = reasoningEffort
        self.storageMode = storageMode
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case baseURL = "base_url"
        case model
        case models
        case environmentKey = "environment_key"
        case reasoningEffort = "reasoning_effort"
        case storageMode = "storage_mode"
    }
}

/// Typed, Codable settings for the Codex plugin core. Persisted to
/// `~/.ctrlx/state/plugins/codex/settings.json` with snake_case keys (spec §11).
public struct CodexSettings: Codable, Sendable, Equatable {
    /// Path to the `codex` command (full path or just `codex` if on PATH).
    public var commandPath: String
    /// Whether to auto-launch Codex when a project is opened.
    public var autoRun: Bool
    /// Verbosity of the plugin's log sink.
    public var logLevel: LogLevel
    /// When true (and the agent exited cleanly at the prompt), the pane closes
    /// on session end. Per-agent; the app honors the core's eligibility flag.
    public var closePaneOnSessionEnd: Bool
    /// Extra `CODEX_HOME` roots to scan/install beyond the default. Mirrors
    /// ClaudeCodeSettings.additionalConfigFolders.
    public var additionalConfigFolders: [String]

    /// When true (default), app-launched Codex panes get `-c otel.…` launch
    /// overrides pointing Codex's OTLP log export at the Mac-local receiver
    /// (issue #602), so the session's token/latency/model surface in the UI.
    /// One-way push; no prompt/tool content leaves the process
    /// (`log_user_prompt = false`). Opt-out for users who manage their own
    /// `[otel]` config or want zero telemetry from CtrlX-launched panes.
    public var exportTelemetry: Bool
    /// Custom API Providers. The official `openai` Provider is built in and
    /// follows the user's normal Codex login/configuration.
    public var providers: [CodexProviderProfile]
    /// Default for new sessions. `nil` follows Codex's current configuration.
    public var defaultProviderID: String?
    /// Per-Provider hidden shortcut IDs. The empty key follows CLI configuration.
    public var modelShortcutDefaults: [String: AgentModelShortcuts]

    public static let builtInProviderID = "openai"
    public static let builtInProvider = AgentProviderOption(
        id: builtInProviderID,
        name: "OpenAI (official login)",
        kind: .officialSubscription
    )

    public init(
        commandPath: String = "codex",
        autoRun: Bool = true,
        logLevel: LogLevel = .info,
        closePaneOnSessionEnd: Bool = false,
        additionalConfigFolders: [String] = [],
        exportTelemetry: Bool = true,
        providers: [CodexProviderProfile] = [],
        defaultProviderID: String? = nil,
        modelShortcutDefaults: [String: AgentModelShortcuts] = [:]
    ) {
        self.commandPath = commandPath
        self.autoRun = autoRun
        self.logLevel = logLevel
        self.closePaneOnSessionEnd = closePaneOnSessionEnd
        self.additionalConfigFolders = additionalConfigFolders
        self.exportTelemetry = exportTelemetry
        self.providers = providers
        self.defaultProviderID = defaultProviderID
        self.modelShortcutDefaults = modelShortcutDefaults
    }

    private enum CodingKeys: String, CodingKey {
        case commandPath = "command_path"
        case autoRun = "auto_run"
        case logLevel = "log_level"
        case closePaneOnSessionEnd = "close_pane_on_session_end"
        case additionalConfigFolders = "additional_config_folders"
        case exportTelemetry = "export_telemetry"
        case providers
        case defaultProviderID = "default_provider_id"
        case modelShortcutDefaults = "model_shortcut_defaults"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.commandPath = try container.decodeIfPresent(String.self, forKey: .commandPath) ?? "codex"
        self.autoRun = try container.decodeIfPresent(Bool.self, forKey: .autoRun) ?? true
        self.logLevel = try container.decodeIfPresent(LogLevel.self, forKey: .logLevel) ?? .info
        self.closePaneOnSessionEnd = try container
            .decodeIfPresent(Bool.self, forKey: .closePaneOnSessionEnd) ?? false
        self.additionalConfigFolders = try container
            .decodeIfPresent([String].self, forKey: .additionalConfigFolders) ?? []
        self.exportTelemetry = try container.decodeIfPresent(Bool.self, forKey: .exportTelemetry) ?? true
        self.providers = try container.decodeIfPresent([CodexProviderProfile].self, forKey: .providers) ?? []
        self.defaultProviderID = try container.decodeIfPresent(String.self, forKey: .defaultProviderID)
        self.modelShortcutDefaults = try container.decodeIfPresent([String: AgentModelShortcuts].self, forKey: .modelShortcutDefaults) ?? [:]
    }

    public var providerOptions: [AgentProviderOption] {
        providerOptions(managedAccounts: [])
    }

    public func providerOptions(managedAccounts: [AgentProviderOption]) -> [AgentProviderOption] {
        var seen = Set<String>()
        let custom = providers.map { profile in
            let badge: String? = switch profile.storageMode {
            case "vault_data_protection": "Vault"
            case "direct_loopback": "Local"
            default: nil
            }
            return AgentProviderOption(id: profile.id, name: profile.name, kind: .customAPI, storageBadge: badge)
        }
        return ([Self.builtInProvider] + managedAccounts + custom)
            .filter { seen.insert($0.id).inserted }
    }

    public var resolvedDefaultProviderID: String? {
        resolvedDefaultProviderID(managedAccounts: [])
    }

    public func resolvedDefaultProviderID(managedAccounts: [AgentProviderOption]) -> String? {
        guard let defaultProviderID, providerOptions(managedAccounts: managedAccounts).contains(where: { $0.id == defaultProviderID }) else { return nil }
        return defaultProviderID
    }

    public func modelShortcuts(forProviderID providerID: String?) -> AgentModelShortcuts {
        let id = providerID ?? resolvedDefaultProviderID ?? Self.builtInProviderID
        if let saved = modelShortcutDefaults[id] {
            return saved
        }
        // Scoped official subscription accounts (`openai:<shortID>`) inherit
        // the official OpenAI model shortcut defaults when no scoped entry exists.
        let isOfficial = id == Self.builtInProviderID || id.hasPrefix("\(Self.builtInProviderID):")
        if id.hasPrefix("\(Self.builtInProviderID):"), let builtIn = modelShortcutDefaults[Self.builtInProviderID] {
            return builtIn
        }
        if isOfficial, let legacyEmpty = modelShortcutDefaults[""] {
            return legacyEmpty
        }
        guard providers.contains(where: { $0.id == id }) else { return .init() }
        // Custom catalogs advertise every level, without verifying endpoint support.
        // None is opt-in; the live selection always remains visible too.
        return .init(efforts: [CodexReasoningEffort.none.rawValue])
    }

    public static func isValidProviderID(_ id: String) -> Bool {
        id != builtInProviderID
            && !id.contains(":")
            && id.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$"#, options: .regularExpression) != nil
    }

    public static func isValidEnvironmentKey(_ key: String) -> Bool {
        !key.hasPrefix("CTRLX_") && key != "CODEX_HOME" && key != "TRAE_HOME" && key != "PATH" && key != "HOME"
            && key.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil
    }

    /// Decode from raw `settings.json` bytes, falling back to defaults when the
    /// data is empty or malformed (never traps on hostile on-disk data — §13).
    public static func decode(from data: Data) -> CodexSettings {
        guard !data.isEmpty else { return CodexSettings() }
        return (try? JSONDecoder().decode(CodexSettings.self, from: data)) ?? CodexSettings()
    }

    /// Strict decoder used on launch/save boundaries so malformed on-disk
    /// settings fail closed instead of silently resetting to Official defaults.
    /// Empty `Data` represents a genuinely absent `settings.json` (`ENOENT`).
    public static func decodeStrict(from data: Data) throws -> CodexSettings {
        guard !data.isEmpty else { return CodexSettings() }
        let object = try JSONSerialization.jsonObject(with: data)
        guard object is [String: Any] else {
            throw AgentProviderError("Codex settings must be a valid JSON object.")
        }
        return try JSONDecoder().decode(CodexSettings.self, from: data)
    }
}
