import AntigravityPluginCore
import ClaudeCodePluginCore
import CodexPluginCore
import CryptoKit
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Foundation

/// Non-secret canonical scope key for sharing CLI model catalogs across tabs,
/// conversations, Forks, Restarts, Orbie, and Settings.
///
/// Secrets (API keys, OAuth tokens) are NEVER stored in the key or written to
/// disk:
/// - In-memory isolation between distinct non-empty credential env vars uses an
///   ephemeral per-process random HMAC key (`processAuthKey`) that never leaves
///   RAM.
/// - Any scope relying on env-injected credentials forces `diskEligible = false`
///   so credential-derived digests are never persisted to disk.
/// - On-disk auth/config files are only `stat()`-ed (inode/size/mtime), never
///   opened or read.
package struct AgentModelCatalogScopeKey: Hashable, Sendable {
    package let pluginID: String
    package let digest: String
    package let diskEligible: Bool

    private static let processAuthKey = SymmetricKey(size: .bits256)

    package struct FileStamp: Hashable, Codable, Sendable {
        package let device: UInt32
        package let inode: UInt64
        package let size: Int64
        package let modifiedSeconds: Int64
        package let modifiedNanoseconds: Int64
        package let changedSeconds: Int64
        package let changedNanoseconds: Int64

        package static func read(_ path: String) -> Self? {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            return Self(
                device: UInt32(bitPattern: info.st_dev),
                inode: info.st_ino,
                size: info.st_size,
                modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
                modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                changedSeconds: Int64(info.st_ctimespec.tv_sec),
                changedNanoseconds: Int64(info.st_ctimespec.tv_nsec)
            )
        }
    }

    private struct CanonicalPayload: Encodable {
        package struct NamedValue: Encodable {
            package let key: String
            package let value: String
        }

        package struct NamedStamp: Encodable {
            package let path: String
            package let stamp: FileStamp?
        }

        package let schemaVersion: Int
        package let pluginID: String
        package let executablePath: String
        package let executableStamp: FileStamp?
        package let discoveryVersion: String
        package let providerID: String
        package let configurationRoots: [NamedValue]
        package let configFileStamps: [NamedStamp]
        package let pluginSettingsDigest: String
        package let modelArguments: [String]
        package let modelEnvironment: [NamedValue]
    }

    package static func make(
        pluginID: String,
        context: AgentModelContext,
        pluginSettingsData: Data
    ) -> Self {
        let executablePath = URL(fileURLWithPath: context.discoveryExecutable).standardizedFileURL.path
        let executableStamp = FileStamp.read(executablePath)
        var diskEligible = executableStamp != nil

        let sortedRoots = context.invocation.configurationRoots
            .map { CanonicalPayload.NamedValue(key: $0.key, value: URL(fileURLWithPath: $0.value).standardizedFileURL.path) }
            .sorted { $0.key < $1.key }

        let configPaths = relevantConfigAndAuthFilePaths(
            pluginID: pluginID,
            roots: context.invocation.configurationRoots,
            directory: context.directory,
            environment: context.environment
        )
        let configStamps = configPaths.map { path in
            CanonicalPayload.NamedStamp(path: path, stamp: FileStamp.read(path))
        }

        let (modelArgs, argsDiskEligible) = relevantArguments(
            pluginID: pluginID,
            arguments: context.invocation.arguments,
            liveSession: context.liveSession
        )
        if !argsDiskEligible {
            diskEligible = false
        }

        let (modelEnv, envDiskEligible) = relevantEnvironmentScope(
            pluginID: pluginID,
            providerID: context.invocation.providerID,
            arguments: modelArgs,
            environment: context.environment,
            pluginSettingsData: pluginSettingsData
        )
        if !envDiskEligible {
            diskEligible = false
        }

        let settingsDigest = sha256Hex(pluginSettingsData)
        let payload = CanonicalPayload(
            schemaVersion: 2,
            pluginID: pluginID,
            executablePath: executablePath,
            executableStamp: executableStamp,
            discoveryVersion: context.discoveryVersion ?? "",
            providerID: context.invocation.providerID ?? "",
            configurationRoots: sortedRoots,
            configFileStamps: configStamps,
            pluginSettingsDigest: settingsDigest,
            modelArguments: modelArgs,
            modelEnvironment: modelEnv
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = (try? encoder.encode(payload)) ?? Data()
        return Self(
            pluginID: pluginID,
            digest: sha256Hex(encoded),
            diskEligible: diskEligible
        )
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func authHMACHex(_ pairs: [(String, String)]) -> String {
        var bytes = Data()
        for (key, value) in pairs {
            bytes.append(Data(key.utf8))
            bytes.append(0x3D) // '='
            bytes.append(Data(value.utf8))
            bytes.append(0x00)
        }
        let code = HMAC<SHA256>.authenticationCode(for: bytes, using: processAuthKey)
        return code.map { String(format: "%02x", $0) }.joined()
    }

    private static func relevantConfigAndAuthFilePaths(
        pluginID: String,
        roots: [String: String],
        directory: String,
        environment: [String: String]
    ) -> [String] {
        let home = environment["HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        let projectDir = URL(fileURLWithPath: directory).standardizedFileURL.path
        var candidates: [String] = []

        func append(_ path: String) {
            candidates.append(URL(fileURLWithPath: path).standardizedFileURL.path)
        }

        func appendIfPresent(_ path: String) {
            let std = URL(fileURLWithPath: path).standardizedFileURL.path
            if FileManager.default.fileExists(atPath: std) {
                candidates.append(std)
            }
        }

        switch pluginID {
        case "codex":
            let root = roots["CODEX_HOME"] ?? "\(home)/.codex"
            append("\(root)/config.toml")
            appendIfPresent("\(projectDir)/.codex/config.toml")
        case "traex":
            let root = roots["TRAE_HOME"] ?? "\(home)/.trae"
            append("\(root)/config.toml")
            appendIfPresent("\(projectDir)/.trae/config.toml")
        case "claude-code":
            let root = roots["CLAUDE_CONFIG_DIR"] ?? "\(home)/.claude"
            append("\(root)/settings.json")
            append("\(root)/settings.local.json")
            appendIfPresent("\(projectDir)/.claude/settings.json")
            appendIfPresent("\(projectDir)/.claude/settings.local.json")
        case "antigravity":
            let root = roots["ANTIGRAVITY_GEMINI_DIR"] ?? "\(home)/.gemini"
            // R02: Antigravity CLI persists settings under `<geminiRoot>/antigravity-cli/settings.json`
            // (and `<appDataRoot>/settings.json` when relocated via `--app_data_dir`).
            // Note: Do NOT stat rotating OAuth session token files (`antigravity-oauth-token*`,
            // `codex/auth.json`, `claude/.credentials.json`) here — routine access-token
            // refreshes rewrite those files every few minutes for the same account and would
            // spuriously invalidate both cross-tab RAM reuse and 24h offline/restart SWR.
            append("\(root)/antigravity-cli/settings.json")
            appendIfPresent("\(root)/settings.json")
            if let appData = roots["ANTIGRAVITY_APP_DATA_DIR"], appData.hasPrefix("/") {
                append("\(appData)/settings.json")
            }
            if let adc = environment["GOOGLE_APPLICATION_CREDENTIALS"], adc.hasPrefix("/") {
                append(adc)
            }
        case "opencode":
            if let explicit = roots["OPENCODE_CONFIG"] {
                append(explicit)
            }
            if let configDir = roots["OPENCODE_CONFIG_DIR"] {
                append("\(configDir)/opencode.json")
                append("\(configDir)/opencode.jsonc")
            }
            let xdgConfig = roots["XDG_CONFIG_HOME"] ?? "\(home)/.config"
            append("\(xdgConfig)/opencode/opencode.json")
            append("\(xdgConfig)/opencode/opencode.jsonc")
            let xdgData = roots["XDG_DATA_HOME"] ?? "\(home)/.local/share"
            append("\(xdgData)/opencode/auth.json")
            appendIfPresent("\(projectDir)/opencode.json")
            appendIfPresent("\(projectDir)/opencode.jsonc")
        case "pi":
            let root = roots["PI_CODING_AGENT_DIR"] ?? "\(home)/.pi/agent"
            append("\(root)/models.json")
            append("\(root)/auth.json")
            appendIfPresent("\(projectDir)/.pi/models.json")
        default:
            break
        }
        return Array(Set(candidates)).sorted()
    }

    private static func relevantArguments(
        pluginID: String,
        arguments: [String],
        liveSession: AgentModelContext.LiveSession?
    ) -> ([String], Bool) {
        switch pluginID {
        case "codex",
             "traex":
            var extracted: [String] = []
            var idx = 0
            while idx < arguments.count {
                let value = arguments[idx]
                if ["-c", "--config", "-p", "--profile"].contains(value), idx + 1 < arguments.count {
                    extracted.append(value)
                    extracted.append(arguments[idx + 1])
                    idx += 2
                } else if value.hasPrefix("--config=") || value.hasPrefix("--profile=") {
                    extracted.append(value)
                    idx += 1
                } else {
                    idx += 1
                }
            }
            return (extracted, true)
        case "claude-code":
            let selectors = ["--model", "--setting-sources", "--effort", "--settings"]
            var extracted: [String] = []
            var diskEligible = true
            var idx = 0
            while idx < arguments.count {
                let value = arguments[idx]
                if selectors.contains(value), idx + 1 < arguments.count {
                    if value == "--settings" {
                        diskEligible = false
                    }
                    extracted.append(value)
                    extracted.append(arguments[idx + 1])
                    idx += 2
                } else if selectors.contains(where: { value.hasPrefix($0 + "=") }) {
                    if value.hasPrefix("--settings=") {
                        diskEligible = false
                    }
                    extracted.append(value)
                    idx += 1
                } else {
                    idx += 1
                }
            }
            return (extracted, diskEligible)
        case "antigravity":
            switch AntigravityPluginCore.effectiveModelSettings(from: arguments) {
            case .none:
                return ([], true)
            case let .inline(modelProvider, canonicalCustomModelsJSON, _):
                var extracted: [String] = []
                if let modelProvider {
                    extracted.append("--settings:modelProvider=\(modelProvider)")
                }
                if let canonicalCustomModelsJSON {
                    extracted.append("--settings:customModelsConfig=\(canonicalCustomModelsJSON)")
                }
                return (extracted, true)
            case let .unreplayable(rawValue):
                // R02: Unverified/file-backed `--settings` (e.g. relative `./agy.json`
                // across directories or mutated files) cannot safely share RAM caches
                // across processes; isolate by `runtimeID` when live and disable
                // cross-call reuse when `liveSession` is absent.
                let isolationToken = liveSession.map { "runtime=\($0.runtimeID)" }
                    ?? "ephemeral=\(UUID().uuidString)"
                return (["--settings:\(rawValue)", "--settings:isolation=\(isolationToken)"], false)
            }
        default:
            return ([], true)
        }
    }

    /// Extracts env-key names from Codex `-c model_providers.<id>.env_key="FOO"` flags.
    private static func codexConfigEnvKeys(from arguments: [String]) -> [String] {
        var keys: [String] = []
        var idx = 0
        while idx < arguments.count {
            let entry: String?
            if ["-c", "--config"].contains(arguments[idx]), idx + 1 < arguments.count {
                entry = arguments[idx + 1]
                idx += 2
            } else if arguments[idx].hasPrefix("--config=") {
                entry = String(arguments[idx].dropFirst("--config=".count))
                idx += 1
            } else {
                entry = nil
                idx += 1
            }
            if let entry, let eq = entry.firstIndex(of: "=") {
                let lhs = entry[..<eq].trimmingCharacters(in: .whitespaces)
                if lhs.hasSuffix(".env_key") || lhs == "env_key" {
                    let rawVal = entry[entry.index(after: eq)...]
                        .trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    if !rawVal.isEmpty {
                        keys.append(rawVal)
                    }
                }
            }
        }
        return keys
    }

    private static func isGenericProviderCredentialOrEndpointKey(_ key: String) -> Bool {
        let upper = key.uppercased()
        if upper.hasPrefix("CTRLX_") || upper.hasPrefix("SSH_") || upper.hasPrefix("TERM") || upper.hasPrefix("TMUX") || upper.hasPrefix("XPC_") || upper.hasPrefix("APPLE_") || upper.hasPrefix("LAUNCHD_") {
            return false
        }
        let suffixes = [
            "_API_KEY",
            "_AUTH_TOKEN",
            "_ACCESS_TOKEN",
            "_SECRET_KEY",
            "_SECRET_ACCESS_KEY",
            "_SESSION_TOKEN",
            "_BEARER_TOKEN",
            "_TOKEN",
            "_API_BASE",
            "_BASE_URL",
        ]
        if suffixes.contains(where: { upper.hasSuffix($0) }) {
            return true
        }
        return [
            "AWS_ACCESS_KEY_ID",
            "AWS_PROFILE",
            "AWS_REGION",
            "GOOGLE_APPLICATION_CREDENTIALS",
            "GOOGLE_CLOUD_PROJECT",
            "CLOUD_ML_REGION",
        ].contains(upper)
    }

    private static func relevantEnvironmentScope(
        pluginID: String,
        providerID: String?,
        arguments: [String],
        environment: [String: String],
        pluginSettingsData: Data
    ) -> ([CanonicalPayload.NamedValue], Bool) {
        var values: [CanonicalPayload.NamedValue] = []
        var secretPairs: [(String, String)] = []
        var diskEligible = true

        func addAllowlisted(_ keys: [String]) {
            for key in keys {
                if let val = environment[key], !val.isEmpty {
                    values.append(.init(key: key, value: val))
                }
            }
        }

        func addSecretKeys(_ keys: Set<String>) {
            for key in keys.sorted() {
                if let val = environment[key], !val.isEmpty {
                    secretPairs.append((key, val))
                }
            }
        }

        switch pluginID {
        case "codex",
             "traex":
            addAllowlisted(["OPENAI_BASE_URL", "CODEX_API_BASE", "OPENAI_ORG_ID", "OPENAI_ORGANIZATION", "OPENAI_PROJECT"])
            var secretKeys: Set<String> = ["OPENAI_API_KEY", "CODEX_API_KEY"]
            let codexSettings = CodexSettings.decode(from: pluginSettingsData)
            for profile in codexSettings.providers where !profile.environmentKey.isEmpty {
                secretKeys.insert(profile.environmentKey)
            }
            for envKey in codexConfigEnvKeys(from: arguments) {
                secretKeys.insert(envKey)
            }
            addSecretKeys(secretKeys)
        case "claude-code":
            addAllowlisted([
                "ANTHROPIC_BASE_URL",
                "ANTHROPIC_MODEL",
                "ANTHROPIC_SMALL_FAST_MODEL",
                "ANTHROPIC_DEFAULT_OPUS_MODEL",
                "ANTHROPIC_DEFAULT_SONNET_MODEL",
                "ANTHROPIC_DEFAULT_HAIKU_MODEL",
                "CLAUDE_CODE_USE_BEDROCK",
                "CLAUDE_CODE_USE_VERTEX",
                "CLAUDE_CODE_USE_FOUNDRY",
                "CLAUDE_CODE_EFFORT_LEVEL",
                "CLOUD_ML_REGION",
                "AWS_REGION",
                "AWS_PROFILE",
                "GOOGLE_APPLICATION_CREDENTIALS",
                "GOOGLE_CLOUD_PROJECT",
                "ANTHROPIC_VERTEX_PROJECT_ID",
                "ANTHROPIC_FOUNDRY_BASE_URL",
            ])
            var secretKeys: Set<String> = [
                "ANTHROPIC_API_KEY",
                "ANTHROPIC_AUTH_TOKEN",
                "CLAUDE_CODE_OAUTH_TOKEN",
                "AWS_ACCESS_KEY_ID",
                "AWS_SECRET_ACCESS_KEY",
                "AWS_SESSION_TOKEN",
                "AWS_BEARER_TOKEN_BEDROCK",
                "ANTHROPIC_AWS_API_KEY",
                "ANTHROPIC_FOUNDRY_API_KEY",
                "AZURE_OPENAI_API_KEY",
            ]
            let claudeSettings = ClaudeCodeSettings.decode(from: pluginSettingsData)
            for profile in claudeSettings.providers where !profile.environmentKey.isEmpty {
                secretKeys.insert(profile.environmentKey)
            }
            addSecretKeys(secretKeys)
        case "antigravity":
            addAllowlisted([
                "AGY_ADC_AUTH",
                "GOOGLE_APPLICATION_CREDENTIALS",
                "GOOGLE_CLOUD_PROJECT",
                "GEMINI_API_BASE_URL",
                "GOOGLE_GEMINI_BASE_URL",
                "AGY_CLI_FORCE_FILE_TOKEN_STORAGE",
            ])
            // Antigravity explicitly strips API-key env vars for official Google
            // subscription and ADC queries (`AntigravityModels.swift:204-216`).
            let ignoresAPIKeys: Bool = if let providerID, !providerID.isEmpty {
                providerID == AntigravitySettings.adcProviderID
                    || providerID == AntigravitySettings.builtInProviderID
                    || providerID == AntigravitySettings.legacyCLIProviderID
                    || providerID.hasPrefix("\(AntigravitySettings.builtInProviderID):")
            } else {
                false
            }
            if !ignoresAPIKeys {
                var secretKeys: Set<String> = ["GEMINI_API_KEY", "GOOGLE_API_KEY"]
                let agySettings = AntigravitySettings.decode(from: pluginSettingsData)
                for profile in agySettings.providers where !profile.environmentKey.isEmpty {
                    secretKeys.insert(profile.environmentKey)
                }
                addSecretKeys(secretKeys)
            }
        case "opencode":
            addAllowlisted(["OPENCODE_MODEL", "OPENCODE_PROVIDER"])
            if let inline = environment["OPENCODE_CONFIG_CONTENT"], !inline.isEmpty {
                diskEligible = false
                values.append(.init(key: "_inline_config_sha256", value: sha256Hex(Data(inline.utf8))))
            }
            var secretKeys: Set<String> = []
            for key in environment.keys where isGenericProviderCredentialOrEndpointKey(key) {
                secretKeys.insert(key)
            }
            addSecretKeys(secretKeys)
        case "pi":
            addAllowlisted(["PI_MODEL", "PI_PROVIDER"])
            var secretKeys: Set<String> = []
            for key in environment.keys where isGenericProviderCredentialOrEndpointKey(key) {
                secretKeys.insert(key)
            }
            addSecretKeys(secretKeys)
        default:
            break
        }

        // R01: Fold non-empty credential env vars via ephemeral process-local HMAC
        // and refuse disk persistence so distinct keys never collide in RAM and no
        // credential-derived fingerprint is ever written to disk.
        if !secretPairs.isEmpty {
            diskEligible = false
            values.append(.init(key: "_auth_env_hmac", value: authHMACHex(secretPairs)))
        }

        values.sort { $0.key < $1.key }
        return (values, diskEligible)
    }
}

/// Shared Host-side model catalog cache with:
/// - In-memory fresh TTL (5 min) shared across tabs, Forks, Restarts, Orbie, and Settings
/// - Reference-counted single-flight deduplication across concurrent readers
/// - Monotonic publish ordering (preventing slower/superseded/cancelled flights from
///   overwriting newer forced refreshes)
/// - Global + per-plugin generations (so `invalidateAll()` catches brand-new first loads
///   and `invalidate(pluginID:)` leaves unrelated plugins untouched)
/// - Bounded, `0600` non-secret disk warm cache (24h SWR, background-encoded within
///   `maxDiskBytes`) with per-plugin 60s offline retry cooldown
@MainActor
final package class AgentModelCatalogCache {
    package static let defaultFreshTTL: Duration = .seconds(300)
    package static let staleUsableTTL: TimeInterval = 24 * 60 * 60
    package static let defaultBackgroundRetryCooldown: Duration = .seconds(60)
    package static let maxEntries = 64
    package static let defaultMaxDiskBytes = 2 * 1_024 * 1_024

    package let freshTTL: Duration
    package let backgroundRetryCooldown: Duration
    package let maxDiskBytes: Int

    package init(
        freshTTL: Duration = defaultFreshTTL,
        backgroundRetryCooldown: Duration = defaultBackgroundRetryCooldown,
        maxDiskBytes: Int = defaultMaxDiskBytes
    ) {
        self.freshTTL = freshTTL
        self.backgroundRetryCooldown = backgroundRetryCooldown
        self.maxDiskBytes = maxDiskBytes
    }

    package struct Resolution: Sendable {
        package let models: [AgentModelOption]
        package let scopeDigest: String
        /// Monotonic cache version (`0` when an invalidated/superseded flight
        /// completed without publishing into the cache).
        package let version: UInt64
        package let fromStaleCache: Bool

        package init(models: [AgentModelOption], scopeDigest: String, version: UInt64, fromStaleCache: Bool) {
            self.models = models
            self.scopeDigest = scopeDigest
            self.version = version
            self.fromStaleCache = fromStaleCache
        }
    }

    package struct GenerationToken: Equatable, Sendable {
        package let global: UInt64
        package let plugin: UInt64
    }

    package struct EntrySnapshot: Sendable {
        package let models: [AgentModelOption]
        package let version: UInt64
        package let isStale: Bool
        package let needsBackgroundRetry: Bool
    }

    package enum CachedOrWarmingResolution: Sendable {
        case hit(Resolution)
        case warming
    }

    private struct CacheEntry {
        package let pluginID: String
        package let models: [AgentModelOption]
        package let updatedAt: Date
        /// `nil` for disk-loaded entries so cold Host startup always returns
        /// immediately and schedules a single-flight background refresh (SWR).
        package let monotonicUpdatedAt: ContinuousClock.Instant?
        package let diskEligible: Bool
        package let version: UInt64
    }

    private struct DiskStore: Codable, Sendable {
        package struct Record: Codable, Sendable {
            package let scopeDigest: String
            package let pluginID: String
            package let updatedAt: Date
            package let models: [AgentModelOption]
        }

        package let schemaVersion: Int
        package let entries: [Record]
    }

    private struct FlightKey: Hashable {
        package let digest: String
        package let globalGeneration: UInt64
        package let pluginGeneration: UInt64
        package let forced: Bool
        /// Optional in-flight lane separating process-specific live LS reads
        /// (e.g. distinct Antigravity `runtimeID`s vs cold CLI probes) while
        /// still sharing cached `entries[digest]` across all callers (R01).
        package let lane: String?
    }

    private struct CooldownKey: Hashable {
        package let digest: String
        package let lane: String?
    }

    @MainActor
    private final class InFlight {
        package let key: FlightKey
        package let pluginID: String
        package let sequence: UInt64
        package var task: Task<[AgentModelOption], Error>?
        package var waiters: [UUID: CheckedContinuation<Resolution, Error>] = [:]
        package var isBackgroundRefresh: Bool
        package var isCancelled = false
        package var completedResult: Result<Resolution, Error>?

        package init(key: FlightKey, pluginID: String, sequence: UInt64, isBackgroundRefresh: Bool) {
            self.key = key
            self.pluginID = pluginID
            self.sequence = sequence
            self.isBackgroundRefresh = isBackgroundRefresh
        }

        package func finishWaiters(with result: Result<Resolution, Error>) {
            guard completedResult == nil else { return }
            completedResult = result
            let pending = waiters
            waiters.removeAll()
            for (_, continuation) in pending {
                continuation.resume(with: result)
            }
        }
    }

    private struct CooldownEntry {
        package let pluginID: String
        package let retryAfter: ContinuousClock.Instant
    }

    private var entries: [String: CacheEntry] = [:]
    private var globalGeneration: UInt64 = 0
    private var pluginGenerations: [String: UInt64] = [:]
    private var nextFlightSequence: UInt64 = 0
    private var nextEntryVersion: UInt64 = 0
    private var latestPublishedSequence: [String: UInt64] = [:]
    private var inFlight: [FlightKey: InFlight] = [:]
    private var backgroundRetryAfter: [CooldownKey: CooldownEntry] = [:]
    private var loadedDiskPath: String?
    private var diskSaveTask: Task<Void, Never>?

    /// Returns the combined global + per-plugin invalidation token so callers can
    /// verify that neither `invalidateAll()` nor `invalidate(pluginID:)` occurred
    /// without being disturbed by unrelated plugins saving settings (R05).
    package func generationToken(forPluginID pluginID: String) -> GenerationToken {
        GenerationToken(global: globalGeneration, plugin: pluginGenerations[pluginID, default: 0])
    }

    /// O(1) non-blocking inspection used by pane polls (R03) to promote a
    /// freshly completed background SWR catalog without re-running `modelContext`.
    package func currentEntry(
        forDigest digest: String,
        flightLane: String? = nil,
        nowMono: ContinuousClock.Instant = .now
    ) -> EntrySnapshot? {
        guard let entry = entries[digest] else { return nil }
        let isFresh = entry.monotonicUpdatedAt.map { nowMono - $0 < freshTTL } ?? false
        let cooldownKey = CooldownKey(digest: digest, lane: flightLane)
        let isCoolingDown = backgroundRetryAfter[cooldownKey].map { nowMono < $0.retryAfter } ?? false
        let hasActiveFlight = inFlight.values.contains {
            $0.key.digest == digest && $0.key.lane == flightLane && !$0.isCancelled
        }
        return EntrySnapshot(
            models: entry.models,
            version: entry.version,
            isStale: !isFresh,
            needsBackgroundRetry: !isFresh && !isCoolingDown && !hasActiveFlight
        )
    }

    package func resolve(
        key: AgentModelCatalogScopeKey,
        forceRefresh: Bool,
        diskURL: URL?,
        flightLane: String? = nil,
        fetch: @escaping @Sendable () async throws -> [AgentModelOption]
    ) async throws -> Resolution {
        loadDiskCacheIfNeeded(from: diskURL)
        let nowMono = ContinuousClock.now
        let nowWall = Date()
        let startGlobal = globalGeneration
        let startPlugin = pluginGenerations[key.pluginID, default: 0]

        if !forceRefresh, let entry = entries[key.digest] {
            if let mono = entry.monotonicUpdatedAt, nowMono - mono < freshTTL {
                return Resolution(
                    models: entry.models,
                    scopeDigest: key.digest,
                    version: entry.version,
                    fromStaleCache: false
                )
            }
            if nowWall.timeIntervalSince(entry.updatedAt) < Self.staleUsableTTL {
                scheduleBackgroundRefreshIfAllowed(
                    key: key,
                    globalGen: startGlobal,
                    pluginGen: startPlugin,
                    flightLane: flightLane,
                    diskURL: diskURL,
                    nowMono: nowMono,
                    fetch: fetch
                )
                return Resolution(
                    models: entry.models,
                    scopeDigest: key.digest,
                    version: entry.version,
                    fromStaleCache: true
                )
            }
            entries.removeValue(forKey: key.digest)
        }

        return try await runSingleFlight(
            key: key,
            globalGen: startGlobal,
            pluginGen: startPlugin,
            forced: forceRefresh,
            flightLane: flightLane,
            diskURL: diskURL,
            fetch: fetch
        )
    }

    /// Non-blocking resolution used by `Checking source…` (`prepareAgentForkSourceContext`):
    /// returns immediately on fresh or stale-usable RAM/disk cache hits (scheduling
    /// background SWR when stale), and on a cold miss kicks off a background
    /// single-flight discovery without blocking the Fork dialog for multi-second
    /// CLI probes (`agy models` ~6.4s, `claude` ~0.5–1.2s). Subsequent callers
    /// (including `fork()` or Model Picker) coalesce onto that in-flight task.
    package func resolveCachedOrWarm(
        key: AgentModelCatalogScopeKey,
        diskURL: URL?,
        flightLane: String? = nil,
        fetch: @escaping @Sendable () async throws -> [AgentModelOption]
    ) -> CachedOrWarmingResolution {
        loadDiskCacheIfNeeded(from: diskURL)
        let nowMono = ContinuousClock.now
        let nowWall = Date()
        let startGlobal = globalGeneration
        let startPlugin = pluginGenerations[key.pluginID, default: 0]

        if let entry = entries[key.digest] {
            if let mono = entry.monotonicUpdatedAt, nowMono - mono < freshTTL {
                return .hit(Resolution(
                    models: entry.models,
                    scopeDigest: key.digest,
                    version: entry.version,
                    fromStaleCache: false
                ))
            }
            if nowWall.timeIntervalSince(entry.updatedAt) < Self.staleUsableTTL {
                scheduleBackgroundRefreshIfAllowed(
                    key: key,
                    globalGen: startGlobal,
                    pluginGen: startPlugin,
                    flightLane: flightLane,
                    diskURL: diskURL,
                    nowMono: nowMono,
                    fetch: fetch
                )
                return .hit(Resolution(
                    models: entry.models,
                    scopeDigest: key.digest,
                    version: entry.version,
                    fromStaleCache: true
                ))
            }
            entries.removeValue(forKey: key.digest)
        }

        scheduleBackgroundRefreshIfAllowed(
            key: key,
            globalGen: startGlobal,
            pluginGen: startPlugin,
            flightLane: flightLane,
            diskURL: diskURL,
            nowMono: nowMono,
            fetch: fetch
        )
        return .warming
    }

    package func invalidate(pluginID: String) {
        pluginGenerations[pluginID, default: 0] &+= 1
        let removedDigests = Set(entries.filter { $0.value.pluginID == pluginID }.keys)
        entries = entries.filter { $0.value.pluginID != pluginID }
        for digest in removedDigests {
            latestPublishedSequence.removeValue(forKey: digest)
        }
        // R05: Clear cooldowns and cancel background refreshes ONLY for `pluginID`.
        backgroundRetryAfter = backgroundRetryAfter.filter { $0.value.pluginID != pluginID }
        for (flightKey, flight) in inFlight where flight.pluginID == pluginID && flight.isBackgroundRefresh {
            flight.isCancelled = true
            flight.task?.cancel()
            inFlight.removeValue(forKey: flightKey)
        }
        persistToDiskIfConfigured()
    }

    package func invalidateAll() {
        // R05: Monotonic global generation catches even a brand-new plugin's first in-flight load.
        globalGeneration &+= 1
        entries.removeAll()
        latestPublishedSequence.removeAll()
        backgroundRetryAfter.removeAll()
        for (flightKey, flight) in inFlight where flight.isBackgroundRefresh {
            flight.isCancelled = true
            flight.task?.cancel()
            inFlight.removeValue(forKey: flightKey)
        }
        persistToDiskIfConfigured()
    }

    /// Awaits any pending background disk serialization (used by tests verifying persistence).
    package func flushDiskPersistenceForTesting() async {
        await diskSaveTask?.value
    }

    // MARK: - Single-Flight Coordination

    private func allocateSequence() -> UInt64 {
        nextFlightSequence &+= 1
        return nextFlightSequence
    }

    private func allocateVersion() -> UInt64 {
        nextEntryVersion &+= 1
        return nextEntryVersion
    }

    private func scheduleBackgroundRefreshIfAllowed(
        key: AgentModelCatalogScopeKey,
        globalGen: UInt64,
        pluginGen: UInt64,
        flightLane: String?,
        diskURL: URL?,
        nowMono: ContinuousClock.Instant,
        fetch: @escaping @Sendable () async throws -> [AgentModelOption]
    ) {
        let cooldownKey = CooldownKey(digest: key.digest, lane: flightLane)
        if let cooldown = backgroundRetryAfter[cooldownKey], nowMono < cooldown.retryAfter {
            return
        }
        let unforcedKey = FlightKey(digest: key.digest, globalGeneration: globalGen, pluginGeneration: pluginGen, forced: false, lane: flightLane)
        let forcedKey = FlightKey(digest: key.digest, globalGeneration: globalGen, pluginGeneration: pluginGen, forced: true, lane: flightLane)
        guard inFlight[unforcedKey] == nil, inFlight[forcedKey] == nil else {
            return
        }
        let flight = InFlight(
            key: unforcedKey,
            pluginID: key.pluginID,
            sequence: allocateSequence(),
            isBackgroundRefresh: true
        )
        inFlight[unforcedKey] = flight
        flight.task = Task { [weak self] in
            do {
                let models = try await fetch()
                await MainActor.run {
                    if let self {
                        self.completeFlight(flight, key: key, diskURL: diskURL, result: .success(models))
                    } else {
                        flight.finishWaiters(with: .success(Resolution(models: models, scopeDigest: key.digest, version: 0, fromStaleCache: true)))
                    }
                }
                return models
            } catch {
                await MainActor.run {
                    if let self {
                        self.completeFlight(flight, key: key, diskURL: diskURL, result: .failure(error))
                    } else {
                        flight.finishWaiters(with: .failure(error))
                    }
                }
                throw error
            }
        }
    }

    private func runSingleFlight(
        key: AgentModelCatalogScopeKey,
        globalGen: UInt64,
        pluginGen: UInt64,
        forced: Bool,
        flightLane: String?,
        diskURL: URL?,
        fetch: @escaping @Sendable () async throws -> [AgentModelOption]
    ) async throws -> Resolution {
        try Task.checkCancellation()
        if forced {
            // R04/R01: Supersede only older in-flight background refreshes on the
            // same flight lane so a forced refresh on one Antigravity pane never
            // cancels another pane's in-flight warm-up or fails its waiters.
            for (existingKey, existingFlight) in inFlight
                where existingKey.digest == key.digest
                && existingKey.lane == flightLane
                && existingFlight.isBackgroundRefresh
            {
                existingFlight.isCancelled = true
                existingFlight.task?.cancel()
                inFlight.removeValue(forKey: existingKey)
            }
        }

        let flightKey = FlightKey(digest: key.digest, globalGeneration: globalGen, pluginGeneration: pluginGen, forced: forced, lane: flightLane)
        let existing: InFlight? = if forced {
            inFlight[flightKey]
        } else {
            inFlight[FlightKey(digest: key.digest, globalGeneration: globalGen, pluginGeneration: pluginGen, forced: true, lane: flightLane)]
                ?? inFlight[flightKey]
        }
        let flight: InFlight
        if let existing {
            flight = existing
        } else {
            let created = InFlight(
                key: flightKey,
                pluginID: key.pluginID,
                sequence: allocateSequence(),
                isBackgroundRefresh: false
            )
            inFlight[flightKey] = created
            created.task = Task { [weak self] in
                do {
                    let models = try await fetch()
                    await MainActor.run {
                        if let self {
                            self.completeFlight(created, key: key, diskURL: diskURL, result: .success(models))
                        } else {
                            created.finishWaiters(with: .success(Resolution(models: models, scopeDigest: key.digest, version: 0, fromStaleCache: true)))
                        }
                    }
                    return models
                } catch {
                    await MainActor.run {
                        if let self {
                            self.completeFlight(created, key: key, diskURL: diskURL, result: .failure(error))
                        } else {
                            created.finishWaiters(with: .failure(error))
                        }
                    }
                    throw error
                }
            }
            flight = created
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler { @MainActor in
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let done = flight.completedResult {
                    continuation.resume(with: done)
                    return
                }
                flight.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(waiterID, on: flight)
            }
        }
    }

    private func cancelWaiter(_ waiterID: UUID, on flight: InFlight) {
        if let continuation = flight.waiters.removeValue(forKey: waiterID) {
            continuation.resume(throwing: CancellationError())
        }
        if flight.waiters.isEmpty, !flight.isBackgroundRefresh, flight.completedResult == nil {
            // R04: Mark cancelled so even an uncooperative fetch completing late cannot publish.
            flight.isCancelled = true
            flight.task?.cancel()
            if inFlight[flight.key] === flight {
                inFlight.removeValue(forKey: flight.key)
            }
        }
    }

    private func completeFlight(
        _ flight: InFlight,
        key: AgentModelCatalogScopeKey,
        diskURL: URL?,
        result: Result<[AgentModelOption], Error>
    ) {
        guard flight.completedResult == nil else { return }
        if inFlight[flight.key] === flight {
            inFlight.removeValue(forKey: flight.key)
        }
        let generationMatches = globalGeneration == flight.key.globalGeneration
            && pluginGenerations[flight.pluginID, default: 0] == flight.key.pluginGeneration
        let sequenceNewest = flight.sequence > (latestPublishedSequence[flight.key.digest] ?? 0)
        let canPublish = !flight.isCancelled && generationMatches && sequenceNewest

        switch result {
        case let .success(models):
            if !canPublish {
                // R04/R05: Never expose invalidated, cancelled, or stale superseded
                // models as a valid catalog to waiting callers.
                if flight.isCancelled {
                    flight.finishWaiters(with: .failure(CancellationError()))
                } else if generationMatches, !sequenceNewest, let newer = entries[key.digest] {
                    let nowMono = ContinuousClock.now
                    let isFresh = newer.monotonicUpdatedAt.map { nowMono - $0 < freshTTL } ?? false
                    flight.finishWaiters(with: .success(Resolution(
                        models: newer.models,
                        scopeDigest: key.digest,
                        version: newer.version,
                        fromStaleCache: !isFresh
                    )))
                } else {
                    flight.finishWaiters(with: .failure(
                        AgentModelError("Agent settings changed while loading models. Retry the request.")
                    ))
                }
            } else if !models.isEmpty {
                latestPublishedSequence[flight.key.digest] = flight.sequence
                backgroundRetryAfter = backgroundRetryAfter.filter { $0.key.digest != key.digest }
                let version = storeEntry(
                    key: key,
                    models: models,
                    diskURL: diskURL
                )
                flight.finishWaiters(with: .success(Resolution(
                    models: models,
                    scopeDigest: key.digest,
                    version: version,
                    fromStaleCache: false
                )))
            } else {
                // Legitimate empty catalog for an active, non-invalidated scope.
                flight.finishWaiters(with: .success(Resolution(
                    models: [],
                    scopeDigest: key.digest,
                    version: 0,
                    fromStaleCache: false
                )))
            }
        case let .failure(error):
            if flight.isBackgroundRefresh, canPublish {
                backgroundRetryAfter[CooldownKey(digest: key.digest, lane: flight.key.lane)] = CooldownEntry(
                    pluginID: flight.pluginID,
                    retryAfter: ContinuousClock.now + backgroundRetryCooldown
                )
            }
            flight.finishWaiters(with: .failure(error))
        }
    }

    @discardableResult
    private func storeEntry(
        key: AgentModelCatalogScopeKey,
        models: [AgentModelOption],
        diskURL: URL?
    ) -> UInt64 {
        let nowWall = Date()
        let version = allocateVersion()
        entries[key.digest] = CacheEntry(
            pluginID: key.pluginID,
            models: models,
            updatedAt: nowWall,
            monotonicUpdatedAt: ContinuousClock.now,
            diskEligible: key.diskEligible,
            version: version
        )
        if entries.count > Self.maxEntries {
            let sorted = entries.sorted { $0.value.updatedAt < $1.value.updatedAt }
            for (digest, _) in sorted.prefix(entries.count - Self.maxEntries) {
                entries.removeValue(forKey: digest)
                latestPublishedSequence.removeValue(forKey: digest)
            }
        }
        if key.diskEligible, let diskURL {
            loadedDiskPath = diskURL.path
            persistToDisk(url: diskURL)
        }
        return version
    }

    // MARK: - Bounded Non-Secret Disk Warm Cache

    private func loadDiskCacheIfNeeded(from diskURL: URL?) {
        guard let diskURL else { return }
        let path = diskURL.path
        guard loadedDiskPath != path else { return }
        loadedDiskPath = path

        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              st.st_mode & S_IFMT == S_IFREG,
              st.st_uid == getuid(),
              st.st_size > 0,
              st.st_size <= maxDiskBytes else {
            return
        }
        let totalBytes = Int(st.st_size)
        var bytes = [UInt8](repeating: 0, count: totalBytes)
        var offset = 0
        while offset < totalBytes {
            let n = bytes.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!.advanced(by: offset), totalBytes - offset)
            }
            if n <= 0 {
                if n < 0, errno == EINTR { continue }
                break
            }
            offset += n
        }
        guard offset == totalBytes,
              let store = try? JSONDecoder().decode(DiskStore.self, from: Data(bytes)),
              store.schemaVersion == 1 else {
            return
        }
        let now = Date()
        for record in store.entries.prefix(Self.maxEntries) {
            guard !record.models.isEmpty,
                  now.timeIntervalSince(record.updatedAt) < Self.staleUsableTTL,
                  entries[record.scopeDigest] == nil else {
                continue
            }
            entries[record.scopeDigest] = CacheEntry(
                pluginID: record.pluginID,
                models: record.models,
                updatedAt: record.updatedAt,
                monotonicUpdatedAt: nil,
                diskEligible: true,
                version: allocateVersion()
            )
        }
    }

    private func persistToDiskIfConfigured() {
        guard let loadedDiskPath else { return }
        persistToDisk(url: URL(fileURLWithPath: loadedDiskPath))
    }

    /// R08: Offloads JSON encoding to a background utility task and trims oldest
    /// entries until the encoded file fits strictly within `maxDiskBytes`.
    private func persistToDisk(url: URL) {
        let now = Date()
        let snapshotRecords = Array(
            entries.compactMap { digest, entry -> DiskStore.Record? in
                guard entry.diskEligible,
                      !entry.models.isEmpty,
                      now.timeIntervalSince(entry.updatedAt) < Self.staleUsableTTL else {
                    return nil
                }
                return DiskStore.Record(
                    scopeDigest: digest,
                    pluginID: entry.pluginID,
                    updatedAt: entry.updatedAt,
                    models: entry.models
                )
            }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(Self.maxEntries)
        )
        let budget = maxDiskBytes
        let previous = diskSaveTask
        diskSaveTask = Task.detached(priority: .utility) {
            _ = await previous?.value
            let encoder = JSONEncoder()
            var kept: [DiskStore.Record] = []
            // Fit newest records first while guaranteeing encoded payload <= `budget`.
            var encoded: Data?
            if let full = try? encoder.encode(DiskStore(schemaVersion: 1, entries: snapshotRecords)),
               full.count <= budget {
                encoded = full
            } else {
                for record in snapshotRecords {
                    var candidate = kept
                    candidate.append(record)
                    if let data = try? encoder.encode(DiskStore(schemaVersion: 1, entries: candidate)),
                       data.count <= budget {
                        kept = candidate
                        encoded = data
                    }
                }
                if encoded == nil {
                    encoded = try? encoder.encode(DiskStore(schemaVersion: 1, entries: []))
                }
            }
            guard let finalData = encoded, finalData.count <= budget else { return }
            let parent = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let tmp = parent.appendingPathComponent(".agent-model-catalogs-\(UUID().uuidString).tmp")
            let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            let wroteAll = finalData.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                var written = 0
                while written < finalData.count {
                    let n = Darwin.write(fd, base.advanced(by: written), finalData.count - written)
                    if n <= 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    written += n
                }
                return true
            }
            Darwin.close(fd)
            if !wroteAll || Darwin.rename(tmp.path, url.path) != 0 {
                try? FileManager.default.removeItem(at: tmp)
            }
        }
    }
}
