import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

public struct AntigravityProviderProfile: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var name: String
    public var baseURL: String
    public var model: String
    public var models: [String]?

    public var modelIDs: [String] {
        AgentProviderModels.ids(defaultModel: model, models: models)
    }

    public var environmentKey: String
    public var reasoningEffort: String?
    /// Storage mode for this provider's API key (`vault_data_protection`,
    /// `direct_loopback`, or `legacy_login_keychain` / `nil`).
    public var storageMode: String?
    /// When true, injects `customModelsConfig` into inline `--settings` for
    /// custom Gemini-compatible gateways that expose non-built-in model IDs.
    public var customModelsEnabled: Bool?

    public init(
        id: String,
        name: String,
        baseURL: String,
        model: String = "",
        models: [String]? = nil,
        environmentKey: String = "GEMINI_API_KEY",
        reasoningEffort: String? = nil,
        storageMode: String? = nil,
        customModelsEnabled: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.model = model
        self.models = models
        self.environmentKey = environmentKey
        self.reasoningEffort = reasoningEffort
        self.storageMode = storageMode
        self.customModelsEnabled = customModelsEnabled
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
        case customModelsEnabled = "custom_models_enabled"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.baseURL = try c.decode(String.self, forKey: .baseURL)
        self.model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        self.models = try c.decodeIfPresent([String].self, forKey: .models)
        self.environmentKey = try c.decodeIfPresent(String.self, forKey: .environmentKey) ?? "GEMINI_API_KEY"
        self.reasoningEffort = try c.decodeIfPresent(String.self, forKey: .reasoningEffort)
        self.storageMode = try c.decodeIfPresent(String.self, forKey: .storageMode)
        self.customModelsEnabled = try c.decodeIfPresent(Bool.self, forKey: .customModelsEnabled)
    }
}

/// Typed, backward-compatible settings for Antigravity CLI (`~/.ctrlx/state/plugins/antigravity/settings.json`).
/// Preserves every legacy `SidecarPluginSettings` key so older files and the
/// bundled Python sidecar keep working without migration.
public struct AntigravitySettings: Codable, Sendable, Equatable {
    public var commandPath: String
    public var autoRun: Bool
    public var logLevel: LogLevel
    public var additionalConfigFolders: [String]
    public var nativeMode: String
    public var nativeAgent: String
    /// Legacy single-selector authentication field (`""`, `"cli"`, `"gemini"`, `"adc"`).
    public var nativeAuthentication: String
    public var closePaneOnSessionEnd: Bool
    /// Custom Gemini API Providers (official Gemini API, custom HTTPS gateways, local loopback).
    public var providers: [AntigravityProviderProfile]
    /// Global launch default for custom API or ADC. Subscription defaults live in `AccountRegistry`.
    public var defaultProviderID: String?
    /// Per-Provider hidden model shortcut IDs. Empty key follows CLI configuration.
    public var modelShortcutDefaults: [String: AgentModelShortcuts]

    public static let builtInProviderID = "google"
    public static let legacyCLIProviderID = "cli"
    public static let adcProviderID = "adc"
    public static let legacyGeminiProviderID = "gemini"
    public static let officialGeminiBaseURL = "https://generativelanguage.googleapis.com"

    public static let builtInProvider = AgentProviderOption(
        id: builtInProviderID,
        name: "Google (official login)",
        kind: .officialSubscription
    )

    public static let adcProvider = AgentProviderOption(
        id: adcProviderID,
        name: "Application Default Credentials (ADC)"
    )

    public static let legacyGeminiProvider = AgentProviderOption(
        id: legacyGeminiProviderID,
        name: "Gemini API key",
        kind: .customAPI,
        storageBadge: "Legacy"
    )

    public init(
        commandPath: String = "agy",
        autoRun: Bool = true,
        logLevel: LogLevel = .info,
        additionalConfigFolders: [String] = [],
        nativeMode: String = "",
        nativeAgent: String = "",
        nativeAuthentication: String = "",
        closePaneOnSessionEnd: Bool = false,
        providers: [AntigravityProviderProfile] = [],
        defaultProviderID: String? = nil,
        modelShortcutDefaults: [String: AgentModelShortcuts] = [:]
    ) {
        self.commandPath = commandPath
        self.autoRun = autoRun
        self.logLevel = logLevel
        self.additionalConfigFolders = additionalConfigFolders
        self.nativeMode = nativeMode
        self.nativeAgent = nativeAgent
        self.nativeAuthentication = nativeAuthentication
        self.closePaneOnSessionEnd = closePaneOnSessionEnd
        self.providers = providers
        self.defaultProviderID = defaultProviderID
        self.modelShortcutDefaults = modelShortcutDefaults
    }

    private enum CodingKeys: String, CodingKey {
        case commandPath = "command_path"
        case autoRun = "auto_run"
        case logLevel = "log_level"
        case additionalConfigFolders = "additional_config_folders"
        case nativeMode = "native_mode"
        case nativeAgent = "native_agent"
        case nativeAuthentication = "native_authentication"
        case closePaneOnSessionEnd = "close_pane_on_session_end"
        case providers
        case defaultProviderID = "default_provider_id"
        case modelShortcutDefaults = "model_shortcut_defaults"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawCommand = (try c.decodeIfPresent(String.self, forKey: .commandPath) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.commandPath = rawCommand.isEmpty ? "agy" : rawCommand
        self.autoRun = try c.decodeIfPresent(Bool.self, forKey: .autoRun) ?? true
        self.logLevel = try c.decodeIfPresent(LogLevel.self, forKey: .logLevel) ?? .info
        self.additionalConfigFolders = try c.decodeIfPresent([String].self, forKey: .additionalConfigFolders) ?? []
        self.nativeMode = try c.decodeIfPresent(String.self, forKey: .nativeMode) ?? ""
        self.nativeAgent = try c.decodeIfPresent(String.self, forKey: .nativeAgent) ?? ""
        self.nativeAuthentication = try c.decodeIfPresent(String.self, forKey: .nativeAuthentication) ?? ""
        self.closePaneOnSessionEnd = try c.decodeIfPresent(Bool.self, forKey: .closePaneOnSessionEnd) ?? false
        self.providers = try c.decodeIfPresent([AntigravityProviderProfile].self, forKey: .providers) ?? []
        self.defaultProviderID = try c.decodeIfPresent(String.self, forKey: .defaultProviderID)
        self.modelShortcutDefaults = try c.decodeIfPresent([String: AgentModelShortcuts].self, forKey: .modelShortcutDefaults) ?? [:]
    }

    public static func normalizedProviderID(_ providerID: String?) -> String? {
        guard let trimmed = providerID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed == legacyCLIProviderID ? builtInProviderID : trimmed
    }

    public var exposesADCProvider: Bool {
        effectiveSettingsDefaultProviderID() == Self.adcProviderID
    }

    public var providerOptions: [AgentProviderOption] {
        providerOptions(
            managedAccounts: [],
            includeLegacyGemini: effectiveSettingsDefaultProviderID() == Self.legacyGeminiProviderID
        )
    }

    public func providerOptions(
        managedAccounts: [AgentProviderOption],
        includeLegacyGemini: Bool = false,
        legacyGeminiVaultBacked: Bool = false,
        vaultBadges: [String: String] = [:]
    ) -> [AgentProviderOption] {
        var seen = Set<String>()
        let adcEntry = exposesADCProvider ? [Self.adcProvider] : []
        let custom = providers.map { profile in
            let badge: String? = switch profile.storageMode {
            case "vault_data_protection": vaultBadges[profile.id] ?? "Vault · Touch ID"
            case "direct_loopback": "Local"
            default: "Legacy"
            }
            return AgentProviderOption(id: profile.id, name: profile.name, kind: .customAPI, storageBadge: badge)
        }
        let hasGeminiProfile = providers.contains(where: { $0.id == Self.legacyGeminiProviderID })
        let legacyEntry: [AgentProviderOption]
        if includeLegacyGemini && !hasGeminiProfile {
            legacyEntry = [
                AgentProviderOption(
                    id: Self.legacyGeminiProviderID,
                    name: Self.legacyGeminiProvider.name,
                    kind: .customAPI,
                    storageBadge: legacyGeminiVaultBacked
                        ? (vaultBadges[Self.legacyGeminiProviderID] ?? "Vault · Touch ID")
                        : "Legacy"
                ),
            ]
        } else {
            legacyEntry = []
        }
        return ([Self.builtInProvider] + managedAccounts + adcEntry + custom + legacyEntry)
            .filter { seen.insert($0.id).inserted }
    }

    /// Resolves settings-level default provider, preserving backward
    /// compatibility with legacy `native_authentication` (`gemini`, `adc`, `cli`).
    public func effectiveSettingsDefaultProviderID() -> String? {
        if let explicit = defaultProviderID?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit == Self.legacyCLIProviderID ? Self.builtInProviderID : explicit
        }
        let legacy = nativeAuthentication.trimmingCharacters(in: .whitespacesAndNewlines)
        switch legacy {
        case Self.legacyGeminiProviderID:
            return Self.legacyGeminiProviderID
        case Self.adcProviderID:
            return Self.adcProviderID
        case Self.legacyCLIProviderID:
            return Self.builtInProviderID
        default:
            return nil
        }
    }

    public func modelShortcuts(forProviderID providerID: String?) -> AgentModelShortcuts {
        if let providerID, providerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return modelShortcutDefaults[""] ?? .init()
        }
        let normalized = Self.normalizedProviderID(providerID) ?? effectiveSettingsDefaultProviderID() ?? Self.builtInProviderID
        if let saved = modelShortcutDefaults[normalized] {
            return saved
        }
        let isOfficial = normalized == Self.builtInProviderID || normalized.hasPrefix("\(Self.builtInProviderID):")
        if normalized.hasPrefix("\(Self.builtInProviderID):"), let builtIn = modelShortcutDefaults[Self.builtInProviderID] {
            return builtIn
        }
        if isOfficial, let legacy = modelShortcutDefaults[Self.legacyCLIProviderID] {
            return legacy
        }
        if isOfficial, let legacyEmpty = modelShortcutDefaults[""] {
            return legacyEmpty
        }
        return .init()
    }

    public static func isValidProviderID(_ id: String) -> Bool {
        !id.contains(":")
            && id != builtInProviderID
            && id != legacyCLIProviderID
            && id != adcProviderID
            && id.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$"#, options: .regularExpression) != nil
    }

    public static func isValidEnvironmentKey(_ key: String) -> Bool {
        !key.hasPrefix("CTRLX_")
            && key != "ANTIGRAVITY_GEMINI_DIR"
            && key != "ANTIGRAVITY_APP_DATA_DIR"
            && key != "AGY_CLI_FORCE_FILE_TOKEN_STORAGE"
            && key != "AGY_ADC_AUTH"
            && key != "GOOGLE_GEMINI_BASE_URL"
            && key != "PATH"
            && key != "HOME"
            && key.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil
    }

    public static func isValidEffort(_ effort: String) -> Bool {
        ["none", "low", "medium", "high", "xhigh", "max"].contains(effort)
    }

    /// Synthesizes the canonical migrated profile for a legacy single
    /// `agent-provider.antigravity.gemini` entry (D04).
    public static func synthesizedOfficialGeminiProfile(storageMode: String? = "vault_data_protection") -> AntigravityProviderProfile {
        AntigravityProviderProfile(
            id: legacyGeminiProviderID,
            name: "Gemini API",
            baseURL: officialGeminiBaseURL,
            model: "",
            models: nil,
            environmentKey: "GEMINI_API_KEY",
            reasoningEffort: nil,
            storageMode: storageMode,
            customModelsEnabled: false
        )
    }

    /// Produces a sidecar-compatible JSON payload keeping `native_authentication`
    /// within the Python sidecar's accepted vocabulary while preserving all
    /// sidecar fields.
    public func sidecarSettingsData() -> Data {
        let safeNativeAuth: String = switch nativeAuthentication {
        case "", "cli", "gemini", "adc":
            nativeAuthentication
        default:
            ""
        }
        let dict: [String: Any] = [
            "command_path": commandPath,
            "auto_run": autoRun,
            "log_level": logLevel.rawValue,
            "additional_config_folders": additionalConfigFolders,
            "native_mode": nativeMode,
            "native_agent": nativeAgent,
            "native_authentication": safeNativeAuth,
            "close_pane_on_session_end": closePaneOnSessionEnd,
        ]
        return (try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])) ?? Data()
    }

    public static func decode(from data: Data) -> AntigravitySettings {
        guard !data.isEmpty else { return AntigravitySettings() }
        return (try? JSONDecoder().decode(AntigravitySettings.self, from: data)) ?? AntigravitySettings()
    }

    public static func decodeStrict(from data: Data) throws -> AntigravitySettings {
        guard !data.isEmpty else { return AntigravitySettings() }
        let object = try JSONSerialization.jsonObject(with: data)
        guard let dict = object as? [String: Any] else {
            throw AgentProviderError("Antigravity settings must be a valid JSON object.")
        }
        if let rawProviders = dict["providers"], !(rawProviders is [[String: Any]]) {
            throw AgentProviderError("Antigravity providers must be an array.")
        }
        return try JSONDecoder().decode(AntigravitySettings.self, from: data)
    }
}
