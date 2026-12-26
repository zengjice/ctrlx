import Foundation

/// Supported agent plugins for managed subscription accounts and CtrlXVault.
public enum ManagedAccountPlugin: String, Codable, Sendable, CaseIterable {
    case codex
    case claudeCode = "claude-code"
    case antigravity

    public static let antigravityForceFileTokenStorageKey = "AGY_CLI_FORCE_FILE_TOKEN_STORAGE"
    public static let antigravityUnifiedLoginKey = "AGY_UNIFIED_LOGIN"
    public static let antigravityOfficialGeminiBaseURL = "https://generativelanguage.googleapis.com"
    public static let antigravityGeminiDirectoryFlag = "--gemini_dir"

    public var pluginID: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claudeCode: "Claude Code"
        case .antigravity: "Antigravity"
        }
    }

    public var shortIDPrefix: String {
        switch self {
        case .codex: "c"
        case .claudeCode: "k"
        case .antigravity: "g"
        }
    }

    public var builtInProviderID: String {
        switch self {
        case .codex: "openai"
        case .claudeCode: "anthropic"
        case .antigravity: "google"
        }
    }

    public var builtInProviderDisplayPrefix: String {
        switch self {
        case .codex: "OpenAI"
        case .claudeCode: "Anthropic"
        case .antigravity: "Google"
        }
    }

    public var homeEnvironmentVariable: String {
        switch self {
        case .codex: "CODEX_HOME"
        case .claudeCode: "CLAUDE_CONFIG_DIR"
        case .antigravity: "ANTIGRAVITY_GEMINI_DIR"
        }
    }

    public var defaultDirectoryName: String {
        switch self {
        case .codex: ".codex"
        case .claudeCode: ".claude"
        case .antigravity: ".gemini"
        }
    }

    public var defaultCommand: String {
        switch self {
        case .codex: "codex"
        case .claudeCode: "claude"
        case .antigravity: "agy"
        }
    }

    public var loginArguments: [String] {
        switch self {
        case .codex: ["login"]
        case .claudeCode: ["auth", "login"]
        case .antigravity: ["login"]
        }
    }

    public var unsetAPIEnvironmentKeys: [String] {
        switch self {
        case .codex:
            ["OPENAI_API_KEY", "OPENAI_BASE_URL", "CODEX_API_KEY"]
        case .claudeCode:
            [
                "ANTHROPIC_BASE_URL",
                "ANTHROPIC_API_KEY",
                "ANTHROPIC_AUTH_TOKEN",
                "ANTHROPIC_MODEL",
                "CLAUDE_CODE_MAX_CONTEXT_TOKENS",
            ]
        case .antigravity:
            [
                "GEMINI_API_KEY",
                "GOOGLE_API_KEY",
                "GOOGLE_GEMINI_BASE_URL",
                "AGY_ADC_AUTH",
            ]
        }
    }

    public func defaultHomeDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(defaultDirectoryName, isDirectory: true).standardizedFileURL
    }

    /// Leading CLI arguments required to target an isolated managed directory.
    /// `agy` ignores `ANTIGRAVITY_GEMINI_DIR` on interactive/CLI subcommands and
    /// requires `--gemini_dir <path>` before the subcommand/flags (D01).
    public func managedDirectoryPrefixArguments(configDirectoryPath: String) -> [String] {
        switch self {
        case .antigravity:
            [Self.antigravityGeminiDirectoryFlag, configDirectoryPath]
        case .codex,
             .claudeCode:
            []
        }
    }

    /// Applies unified managed/default isolation environment rules for this
    /// plugin, always clearing conflicting API/ADC vars and ensuring Default
    /// Antigravity never inherits a managed `AGY_CLI_FORCE_FILE_TOKEN_STORAGE`
    /// switch or alternate `ANTIGRAVITY_GEMINI_DIR` (D01).
    public func applySubscriptionEnvironment(
        to environment: inout [String: String],
        configDirectoryPath: String,
        usesDefaultDirectory: Bool
    ) {
        for key in unsetAPIEnvironmentKeys {
            environment.removeValue(forKey: key)
        }
        if usesDefaultDirectory {
            environment.removeValue(forKey: homeEnvironmentVariable)
            if self == .antigravity {
                environment.removeValue(forKey: Self.antigravityForceFileTokenStorageKey)
            }
        } else {
            environment[homeEnvironmentVariable] = configDirectoryPath
            if self == .antigravity {
                environment[Self.antigravityForceFileTokenStorageKey] = "1"
                environment.removeValue(forKey: Self.antigravityUnifiedLoginKey)
            }
        }
    }
}

/// Unified KISS encoding that folds managed subscription accounts into the
/// existing `AgentProviderOption` / `providerID` contract across Mac, iOS,
/// Workflow, Orbie, Fork, Handoff, and CLI without wire-protocol changes.
public enum ManagedSubscriptionTarget: Sendable, Equatable {
    case defaultAccount
    case managed(shortID: String)
}

public enum ManagedSubscriptionProviderID {
    private static let reservedPrefixes = ["openai:", "anthropic:", "google:", "account:"]

    public static func make(plugin: ManagedAccountPlugin, shortID: String) -> String {
        "\(plugin.builtInProviderID):\(shortID)"
    }

    public static func make(pluginID: String, shortID: String) -> String? {
        guard let plugin = ManagedAccountPlugin(rawValue: pluginID) else { return nil }
        return make(plugin: plugin, shortID: shortID)
    }

    public static func parse(_ providerID: String?, pluginID: String) -> ManagedSubscriptionTarget? {
        guard let plugin = ManagedAccountPlugin(rawValue: pluginID) else { return nil }
        guard let providerID, !providerID.isEmpty else {
            return .defaultAccount
        }
        if providerID == plugin.builtInProviderID || (plugin == .antigravity && providerID == "cli") {
            return .defaultAccount
        }
        let prefix = plugin.builtInProviderID + ":"
        guard providerID.hasPrefix(prefix) else { return nil }
        let shortID = String(providerID.dropFirst(prefix.count))
        guard isValidShortID(shortID, for: plugin) else { return nil }
        return .managed(shortID: shortID)
    }

    /// True when `providerID` represents the official built-in login or a
    /// managed official subscription account (`openai` / `openai:c1`,
    /// `anthropic` / `anthropic:k1`, `google` / `cli` / `google:g1`), rather
    /// than a custom API Provider (or Antigravity `adc`).
    public static func isOfficialSubscription(_ providerID: String?, pluginID: String) -> Bool {
        parse(providerID, pluginID: pluginID) != nil
    }

    /// True when `id` collides with reserved subscription/built-in prefixes or
    /// IDs for `pluginID` and must be rejected as a custom API Provider ID.
    /// Note: `"gemini"` on `antigravity` is intentionally permitted so the
    /// legacy single Gemini API key can migrate in place under its original ID
    /// (D04) without breaking saved sessions or workflows.
    public static func isReservedCustomProviderID(_ id: String, pluginID: String? = nil) -> Bool {
        if id.contains(":") {
            return true
        }
        if reservedPrefixes.contains(where: { id.hasPrefix($0) }) {
            return true
        }
        if let pluginID, let plugin = ManagedAccountPlugin(rawValue: pluginID) {
            if plugin == .antigravity {
                return id == "google" || id == "cli" || id == "adc"
            }
            return id == plugin.builtInProviderID
        }
        return id == "openai" || id == "anthropic" || id == "google"
    }

    public static func isValidShortID(_ shortID: String, for plugin: ManagedAccountPlugin) -> Bool {
        guard shortID.hasPrefix(plugin.shortIDPrefix), shortID.count >= 2, shortID.count <= 12 else {
            return false
        }
        let suffix = shortID.dropFirst(plugin.shortIDPrefix.count)
        return suffix.allSatisfy(\.isASCII) && suffix.allSatisfy(\.isNumber)
    }
}

/// Non-secret managed subscription account metadata stored in
/// `~/.ctrlx/vault/accounts.json` (mode `0600`).
public struct ManagedAccountProfile: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let pluginID: String
    public var alias: String
    public let path: String
    public let createdAt: Date
    public var lastVerifiedAt: Date?
    public var accountHint: String?
    /// Non-secret normalized account identity (e.g. `openai:<workspace>:<user>`
    /// or `anthropic:<org>:<email>`) used only for duplicate-login detection.
    public var accountIdentityKey: String?

    public var providerID: String {
        ManagedSubscriptionProviderID.make(pluginID: pluginID, shortID: id) ?? id
    }

    public init(
        id: String,
        pluginID: String,
        alias: String,
        path: String,
        createdAt: Date = Date(),
        lastVerifiedAt: Date? = nil,
        accountHint: String? = nil,
        accountIdentityKey: String? = nil
    ) {
        self.id = id
        self.pluginID = pluginID
        self.alias = alias
        self.path = path
        self.createdAt = createdAt
        self.lastVerifiedAt = lastVerifiedAt
        self.accountHint = accountHint
        self.accountIdentityKey = accountIdentityKey
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case pluginID = "plugin_id"
        case alias
        case path
        case createdAt = "created_at"
        case lastVerifiedAt = "last_verified_at"
        case accountHint = "account_hint"
        case accountIdentityKey = "account_identity_key"
    }
}

/// Top-level JSON document persisted at `~/.ctrlx/vault/accounts.json`.
public struct ManagedAccountsStoreData: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    public var accounts: [String: [ManagedAccountProfile]]
    public var defaultAccountID: [String: String]
    public var projectBindings: [String: [String: String]]
    /// Monotonically increasing next short-ID sequence number per plugin so
    /// removed/purged IDs (e.g. `c1`, `k1`) are never reused by future accounts.
    public var nextSequenceNumber: [String: Int]

    public init(
        version: Int = Self.currentVersion,
        accounts: [String: [ManagedAccountProfile]] = [:],
        defaultAccountID: [String: String] = [:],
        projectBindings: [String: [String: String]] = [:],
        nextSequenceNumber: [String: Int] = [:]
    ) {
        self.version = version
        self.accounts = accounts
        self.defaultAccountID = defaultAccountID
        self.projectBindings = projectBindings
        self.nextSequenceNumber = nextSequenceNumber
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        self.accounts = try container.decodeIfPresent([String: [ManagedAccountProfile]].self, forKey: .accounts) ?? [:]
        self.defaultAccountID = try container.decodeIfPresent([String: String].self, forKey: .defaultAccountID) ?? [:]
        self.projectBindings = try container.decodeIfPresent([String: [String: String]].self, forKey: .projectBindings) ?? [:]
        self.nextSequenceNumber = try container.decodeIfPresent([String: Int].self, forKey: .nextSequenceNumber) ?? [:]
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case accounts
        case defaultAccountID = "default_account_id"
        case projectBindings = "project_bindings"
        case nextSequenceNumber = "next_sequence_number"
    }
}

public enum VaultAuthHeader: String, Codable, Sendable, CaseIterable {
    case authorizationBearer = "authorization_bearer"
    case xAPIKey = "x_api_key"
    case anthropicAuthToken = "anthropic_auth_token"
    case xGoogAPIKey = "x_goog_api_key"

    public var httpHeaderName: String {
        switch self {
        case .authorizationBearer,
             .anthropicAuthToken:
            "Authorization"
        case .xAPIKey:
            "x-api-key"
        case .xGoogAPIKey:
            "x-goog-api-key"
        }
    }

    public var usesBearerPrefix: Bool {
        switch self {
        case .authorizationBearer,
             .anthropicAuthToken:
            true
        case .xAPIKey,
             .xGoogAPIKey:
            false
        }
    }

    public static func fromCLIFlag(_ value: String) -> VaultAuthHeader? {
        switch value.lowercased() {
        case "bearer",
             "authorization_bearer":
            .authorizationBearer
        case "api-key",
             "api_key",
             "x-api-key",
             "x_api_key":
            .xAPIKey
        case "auth-token",
             "auth_token",
             "anthropic_auth_token":
            .anthropicAuthToken
        case "goog-api-key",
             "goog_api_key",
             "x-goog-api-key",
             "x_goog_api_key":
            .xGoogAPIKey
        default:
            nil
        }
    }
}

/// JSON payload stored inside macOS Data Protection Keychain under
/// `com.gravtice.ctrlx.vault.provider`, binding `secret` strictly to
/// `allowedBaseUrl`.
public struct VaultProviderSecretRecord: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public let version: Int
    public let pluginID: String
    public let providerID: String
    public let allowedBaseUrl: String
    public let authHeader: VaultAuthHeader
    public let secret: String

    public init(
        version: Int = Self.currentVersion,
        pluginID: String,
        providerID: String,
        allowedBaseUrl: String,
        authHeader: VaultAuthHeader,
        secret: String
    ) {
        self.version = version
        self.pluginID = pluginID
        self.providerID = providerID
        self.allowedBaseUrl = allowedBaseUrl
        self.authHeader = authHeader
        self.secret = secret
    }
}

/// Non-secret metadata stored in `~/.ctrlx/vault/providers.json` so `CtrlX` GUI
/// and `ctrlx vault ls` can display Vault bindings without touching Keychain.
public struct VaultProviderMetadata: Codable, Sendable, Equatable, Identifiable {
    public var id: String {
        "\(pluginID).\(providerID)"
    }

    public let pluginID: String
    public let providerID: String
    public let allowedBaseUrl: String
    public let authHeader: VaultAuthHeader
    public let updatedAt: Date
    /// Monotonic per-write token minted by `CtrlXVault set` so migration
    /// checkpoints (`R23`) and conflict rollbacks (`R36`) verify exact write
    /// provenance instead of matching only `(allowedBaseUrl, authHeader)`.
    public let revision: String?

    public init(
        pluginID: String,
        providerID: String,
        allowedBaseUrl: String,
        authHeader: VaultAuthHeader,
        updatedAt: Date = Date(),
        revision: String? = nil
    ) {
        self.pluginID = pluginID
        self.providerID = providerID
        self.allowedBaseUrl = allowedBaseUrl
        self.authHeader = authHeader
        self.updatedAt = updatedAt
        self.revision = revision
    }

    private enum CodingKeys: String, CodingKey {
        case pluginID = "plugin_id"
        case providerID = "provider_id"
        case allowedBaseUrl = "allowed_base_url"
        case authHeader = "auth_header"
        case updatedAt = "updated_at"
        case revision
    }
}

public enum VaultUnavailableReason: Codable, Sendable, Equatable {
    case missingProvisioningProfile
    case missingEntitlements
    case unsupportedPlatform
    case helperNotFound
    case keychainError(Int32)

    public var message: String {
        switch self {
        case .missingProvisioningProfile:
            "CtrlXVault requires a signed macOS provisioning profile with keychain-access-groups. Community builds without a profile continue to support managed subscription accounts and local loopback providers."
        case .missingEntitlements:
            "CtrlXVault is missing required Data Protection Keychain entitlements."
        case .unsupportedPlatform:
            "CtrlXVault is available on macOS only."
        case .helperNotFound:
            "CtrlXVault.app helper was not found inside this CtrlX app bundle."
        case let .keychainError(status):
            "Keychain capability probe failed (OSStatus \(status))."
        }
    }
}

public enum VaultCapabilityStatus: Codable, Sendable, Equatable {
    case available(accessGroup: String, teamID: String)
    case unavailable(reason: VaultUnavailableReason)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

/// Preserves an underlying `VaultError` (and its structured `errorCode`) along
/// with enriched recovery text across module boundaries (e.g., when a plugin
/// catches a `VaultError` after an irreversible Fork/ACP mutation, `R11`).
public struct VaultWrappedError: Error, LocalizedError, Sendable {
    public let vaultError: VaultError
    public let descriptionText: String

    public init(vaultError: VaultError, descriptionText: String) {
        self.vaultError = vaultError
        self.descriptionText = descriptionText
    }

    public var errorDescription: String? {
        descriptionText
    }
}

public enum VaultProviderStorageMode: String, Codable, Sendable, Equatable {
    case vaultDataProtection = "vault_data_protection"
    case legacyLoginKeychain = "legacy_login_keychain"
    case directLoopback = "direct_loopback"
}

/// Constants and deterministic validation helpers shared by Host, CLI, plugins,
/// and `CtrlXVault.app`.
public enum VaultLaunchSpec {
    public static let bundleIdentifier = "com.gravtice.ctrlx.vault"
    public static let keychainService = "com.gravtice.ctrlx.vault.provider"
    public static let baseURLPlaceholder = "__CTRLX_VAULT_BASE_URL__"
    public static let tokenPrefix = "ctrlx-tok-"
    /// Codex appends `/app-server-control/app-server-control.sock` (43 bytes)
    /// to `$CODEX_HOME`; macOS `AF_UNIX` `SUN_LEN` is 104 bytes.
    public static let codexControlSocketSuffixBytes = 43
    public static let codexMaxSafeSocketPathBytes = 100

    public static func keychainAccount(pluginID: String, providerID: String) -> String {
        "agent-provider.\(pluginID).\(providerID)"
    }

    public static func vaultBinaryURL(relativeToAppBundle appURL: URL) -> URL {
        appURL.resolvingSymlinksInPath()
            .appendingPathComponent("Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault")
    }

    /// Resolves `CtrlXVault` from `CtrlX.app/Contents/MacOS/CtrlXCLI` without
    /// hardcoding `/Applications/CtrlX.app` and without following symlinks at
    /// execution time.
    public static func vaultBinaryURL(relativeToCLIBinary cliURL: URL) -> URL {
        let resolvedCLI = cliURL.resolvingSymlinksInPath()
        let contentsDir = resolvedCLI
            .deletingLastPathComponent() // MacOS
            .deletingLastPathComponent() // Contents
        return contentsDir
            .appendingPathComponent("Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault")
            .standardizedFileURL
    }

    public static func validateCodexSocketPathLimit(_ configRootPath: String) throws {
        let normalized = URL(fileURLWithPath: configRootPath).standardizedFileURL.path
        let total = normalized.utf8.count + codexControlSocketSuffixBytes
        guard total < codexMaxSafeSocketPathBytes else {
            throw VaultError.sunLenExceeded(path: normalized, socketBytes: total, maxBytes: codexMaxSafeSocketPathBytes)
        }
    }

    public static func isLoopbackBaseURL(_ urlString: String) -> Bool {
        guard
            let components = URLComponents(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = components.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    public static func validateExternalHTTPSBaseURL(_ urlString: String) throws -> URL {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            !trimmed.isEmpty,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
            let components = URLComponents(string: trimmed),
            components.scheme?.lowercased() == "https",
            let host = components.host, !host.isEmpty,
            components.user == nil, components.password == nil,
            components.query == nil, components.fragment == nil,
            let url = components.url else {
            throw VaultError.invalidURL("External Vault providers require an https:// URL with a valid host and no embedded credentials, query, or fragment.")
        }
        return url
    }

    /// Produces a canonical URL string for strict Key-Origin Binding comparison
    /// between Keychain `allowedBaseUrl` and launch `--expect-url`.
    public static func normalizedBaseURLString(_ urlString: String, allowLoopbackHTTP: Bool = false) throws -> String {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            !trimmed.isEmpty,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
            var components = URLComponents(string: trimmed),
            let rawScheme = components.scheme?.lowercased(),
            let rawHost = components.host?.lowercased(), !rawHost.isEmpty,
            components.user == nil, components.password == nil,
            components.query == nil, components.fragment == nil else {
            throw VaultError.invalidURL("Invalid provider base URL: '\(urlString)'.")
        }
        let isLoopback = rawHost == "127.0.0.1" || rawHost == "localhost" || rawHost == "::1" || rawHost == "[::1]"
        guard rawScheme == "https" || (allowLoopbackHTTP && rawScheme == "http" && isLoopback) else {
            throw VaultError.invalidURL("External Vault providers require an https:// URL.")
        }
        components.scheme = rawScheme
        components.host = rawHost
        if (rawScheme == "https" && components.port == 443) || (rawScheme == "http" && components.port == 80) {
            components.port = nil
        }
        var path = components.percentEncodedPath
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        if path == "/" {
            path = ""
        }
        components.percentEncodedPath = path
        guard let normalized = components.string else {
            throw VaultError.invalidURL("Could not normalize provider base URL.")
        }
        return normalized
    }

    /// Resolves and normalizes a client HTTP request target against an allowed
    /// base URL path prefix, blocking `..` / `%2e` / backslash path-traversal
    /// and absolute-URI proxy abuse.
    public static func resolveUpstreamRequestTarget(basePath: String, requestTarget: String) throws -> String {
        guard
            !requestTarget.isEmpty,
            requestTarget.hasPrefix("/"),
            !requestTarget.hasPrefix("//"),
            !requestTarget.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw VaultError.pathTraversalRejected(requestTarget)
        }
        let splitIndex = requestTarget.firstIndex(of: "?")
        let rawPath = splitIndex.map { String(requestTarget[..<$0]) } ?? requestTarget
        let query = splitIndex.map { String(requestTarget[$0...]) } ?? ""

        let lowerRaw = rawPath.lowercased()
        if lowerRaw.contains("\\") || lowerRaw.contains("%5c") || lowerRaw.contains("%00") || lowerRaw.contains("%2f") {
            throw VaultError.pathTraversalRejected(requestTarget)
        }
        for segment in rawPath.split(separator: "/", omittingEmptySubsequences: false) {
            let decoded = String(segment).removingPercentEncoding ?? String(segment)
            if decoded == ".." || decoded == "." || decoded.contains("/") || decoded.contains("\\") || decoded.contains("\0") {
                throw VaultError.pathTraversalRejected(requestTarget)
            }
        }

        var prefix = basePath
        while prefix.hasSuffix("/") {
            prefix.removeLast()
        }
        if !prefix.isEmpty && !prefix.hasPrefix("/") {
            prefix = "/" + prefix
        }

        let joined: String
        if prefix.isEmpty {
            joined = rawPath
        } else if rawPath == prefix || rawPath.hasPrefix(prefix + "/") {
            // Avoid duplicating the base prefix when an SDK already includes it
            // (e.g. allowedBaseUrl ends with /v1 and request is /v1/responses).
            joined = rawPath
        } else {
            joined = prefix + rawPath
        }
        guard prefix.isEmpty || joined == prefix || joined.hasPrefix(prefix + "/") else {
            throw VaultError.pathTraversalRejected(requestTarget)
        }
        return joined + query
    }

    public static func buildProxyArguments(
        pluginID: String,
        providerID: String,
        expectURL: String,
        envKey: String,
        baseURLEnvKey: String? = nil,
        unsetKeys: [String] = [],
        statusFilePath: String? = nil,
        errorFormat: String? = nil,
        targetCommand: String,
        targetArguments: [String]
    ) -> [String] {
        var args = [
            "proxy",
            "--plugin", pluginID,
            "--provider", providerID,
            "--expect-url", expectURL,
            "--env-key", envKey,
        ]
        if let baseURLEnvKey, !baseURLEnvKey.isEmpty {
            args += ["--base-url-env", baseURLEnvKey]
        }
        if !unsetKeys.isEmpty {
            args += ["--unset", unsetKeys.joined(separator: ",")]
        }
        if let statusFilePath, !statusFilePath.isEmpty {
            args += ["--status-file", statusFilePath]
        }
        if let errorFormat, !errorFormat.isEmpty {
            args += ["--error-format", errorFormat]
        }
        args.append("--")
        args.append(targetCommand)
        args += targetArguments
        return args
    }

    public struct ProxyLaunchInfo: Sendable, Equatable {
        public let pluginID: String
        public let providerID: String
        public let expectURL: String
        public let envKey: String
        public let baseURLEnvKey: String?
        public let unsetKeys: [String]

        public init(
            pluginID: String,
            providerID: String,
            expectURL: String,
            envKey: String = "",
            baseURLEnvKey: String? = nil,
            unsetKeys: [String] = []
        ) {
            self.pluginID = pluginID
            self.providerID = providerID
            self.expectURL = expectURL
            self.envKey = envKey
            self.baseURLEnvKey = baseURLEnvKey
            self.unsetKeys = unsetKeys
        }
    }

    /// Extracts the inner command/arguments from a `CtrlXVault proxy ... -- <cmd> <args...>`
    /// invocation. Returns `nil` when `command` is not a CtrlXVault proxy command.
    public static func unwrapProxyInvocation(command: String, arguments: [String]) -> (command: String, arguments: [String])? {
        let baseName = URL(fileURLWithPath: command).lastPathComponent
        guard baseName == "CtrlXVault" || baseName == "CtrlxVault", arguments.first == "proxy" else {
            return nil
        }
        guard let separator = arguments.firstIndex(of: "--"), separator + 1 < arguments.count else {
            return nil
        }
        return (arguments[separator + 1], Array(arguments[(separator + 2)...]))
    }

    /// Extracts proxy flags from a `CtrlXVault proxy` invocation so Host
    /// launch/restart paths can run preflight checks, pre-authorize sessions,
    /// or attach a status handshake file.
    public static func parseProxyLaunchInfo(command: String, arguments: [String]) -> ProxyLaunchInfo? {
        guard unwrapProxyInvocation(command: command, arguments: arguments) != nil else {
            return nil
        }
        let separator = arguments.firstIndex(of: "--") ?? arguments.count
        let options = Array(arguments[1..<separator])
        func flagValue(_ name: String) -> String? {
            guard let idx = options.firstIndex(of: name), idx + 1 < options.count else { return nil }
            return options[idx + 1]
        }
        guard
            let pluginID = flagValue("--plugin"),
            let providerID = flagValue("--provider"),
            let expectURL = flagValue("--expect-url") else {
            return nil
        }
        let envKey = flagValue("--env-key") ?? ""
        let baseURLEnvKey = flagValue("--base-url-env")
        let unsetKeys = (flagValue("--unset") ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return ProxyLaunchInfo(
            pluginID: pluginID,
            providerID: providerID,
            expectURL: expectURL,
            envKey: envKey,
            baseURLEnvKey: baseURLEnvKey,
            unsetKeys: unsetKeys
        )
    }

    /// Inserts `--status-file <path>` before `--` in a `CtrlXVault proxy` argument array.
    public static func insertingProxyStatusFile(_ statusFilePath: String, into arguments: [String]) -> [String] {
        guard let separator = arguments.firstIndex(of: "--") else {
            return arguments
        }
        var updated = Array(arguments[..<separator])
        // Replace any existing --status-file entry if present.
        if let existing = updated.firstIndex(of: "--status-file"), existing + 1 < updated.count {
            updated[existing + 1] = statusFilePath
        } else {
            updated += ["--status-file", statusFilePath]
        }
        updated += arguments[separator...]
        return updated
    }
}

public struct VaultLaunchStatusEvent: Codable, Sendable, Equatable {
    public let state: String
    public let code: String?
    public let message: String?
    public let childPID: Int32?

    public var isReady: Bool {
        state == "ready"
    }

    public init(state: String, code: String? = nil, message: String? = nil, childPID: Int32? = nil) {
        self.state = state
        self.code = code
        self.message = message
        self.childPID = childPID
    }

    private enum CodingKeys: String, CodingKey {
        case state
        case code
        case message
        case childPID = "child_pid"
    }
}

public enum VaultError: Error, LocalizedError, Sendable, Equatable {
    case unavailable(VaultUnavailableReason)
    case touchIDRequired(String)
    case userCancelled
    case notFound(String)
    case invalidURL(String)
    case urlMismatch(expected: String, bound: String)
    case pathTraversalRejected(String)
    case invalidAlias(String)
    case duplicateAlias(String)
    case duplicateAccount(existingAlias: String, existingPath: String)
    case sunLenExceeded(path: String, socketBytes: Int, maxBytes: Int)
    case unsupportedPlugin(String)
    case nonInteractiveConfirmationRequired(String)
    case keychainFailure(OSStatus)
    case proxyFailure(String)
    case partialCommit(String)
    case revisionMismatch(String)
    case entryAlreadyExists(String)
    case processFailure(String)

    public var errorCode: String {
        switch self {
        case .unavailable: "vault_unavailable"
        case .touchIDRequired: "vault_touch_id_required"
        case .userCancelled: "vault_cancelled"
        case .notFound: "vault_not_found"
        case .invalidURL: "vault_invalid_url"
        case .urlMismatch: "vault_url_mismatch"
        case .pathTraversalRejected: "vault_path_traversal"
        case .invalidAlias: "vault_invalid_alias"
        case .duplicateAlias: "vault_duplicate_alias"
        case .duplicateAccount: "vault_duplicate_account"
        case .sunLenExceeded: "vault_sun_len_exceeded"
        case .unsupportedPlugin: "vault_unsupported_plugin"
        case .nonInteractiveConfirmationRequired: "vault_tty_required"
        case .keychainFailure: "vault_keychain_error"
        case .proxyFailure: "vault_proxy_error"
        case .partialCommit: "vault_partial_commit"
        case .revisionMismatch: "vault_revision_mismatch"
        case .entryAlreadyExists: "vault_entry_exists"
        case .processFailure: "vault_process_error"
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .unavailable(reason):
            reason.message
        case let .touchIDRequired(detail):
            detail
        case .userCancelled:
            "Authentication was cancelled."
        case let .notFound(detail):
            detail
        case let .invalidURL(detail):
            detail
        case let .urlMismatch(expected, bound):
            "Blocked launch: requested URL '\(expected)' does not match the Keychain-bound URL '\(bound)'."
        case let .pathTraversalRejected(target):
            "Blocked unsafe request path '\(target)'."
        case let .invalidAlias(detail):
            detail
        case let .duplicateAlias(alias):
            "An account with alias '\(alias)' already exists."
        case let .duplicateAccount(existingAlias, existingPath):
            "This official account is already signed in under '\(existingAlias)' (\(existingPath)). Avoid duplicating the same login across two directories."
        case let .sunLenExceeded(path, socketBytes, maxBytes):
            "Config directory path '\(path)' would exceed macOS Unix socket path limit (\(socketBytes) >= \(maxBytes) bytes). Use a shorter path under ~/.ctrlx/a/."
        case let .unsupportedPlugin(id):
            "Unsupported plugin '\(id)'. Supported plugins: codex, claude-code, antigravity."
        case let .nonInteractiveConfirmationRequired(detail):
            detail
        case let .keychainFailure(status):
            "CtrlXVault Keychain operation failed (OSStatus \(status))."
        case let .proxyFailure(detail):
            detail
        case let .partialCommit(detail):
            detail
        case let .revisionMismatch(detail):
            detail
        case let .entryAlreadyExists(detail):
            detail
        case let .processFailure(detail):
            detail
        }
    }
}
