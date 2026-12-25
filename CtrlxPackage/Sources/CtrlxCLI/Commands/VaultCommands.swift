import ArgumentParser
import CryptoKit
import CtrlxVaultCore
import CtrlxVaultProtocol
import Darwin
import Foundation
import Security

enum LegacyLoginKeychain {
    static let service = "com.gravtice.ctrlx.e2ee"

    enum ReadResult: Sendable, Equatable {
        case found(String)
        case notFound
        case failed(OSStatus)
    }

    static func readSecretResult(account: String) -> ReadResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return .notFound
        }
        guard status == errSecSuccess else {
            return .failed(status)
        }
        guard let data = result as? Data, let value = String(bytes: data, encoding: .utf8) else {
            return .failed(errSecDecode)
        }
        return .found(value)
    }

    static func readSecret(account: String) -> String? {
        if case let .found(value) = readSecretResult(account: account) {
            return value
        }
        return nil
    }

    @discardableResult
    static func deleteSecret(account: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        return SecItemDelete(query as CFDictionary)
    }
}

struct VaultCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vault",
        abstract: "Manage Tier-3 Data Protection Keychain API credentials via CtrlXVault.app (local offline)",
        subcommands: [
            VaultStatusCommand.self,
            VaultSetCommand.self,
            VaultListCommand.self,
            VaultRemoveCommand.self,
            VaultMigrateCommand.self,
        ]
    )
}

struct VaultStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Inspect CtrlXVault.app availability and Data Protection Keychain capability"
    )
    @OptionGroup var options: GlobalOptions

    func run() async throws {
        try rejectRemoteHost(options, command: "vault status")
        let helper = VaultHelperClient.liveValue
        let binaryPath = helper.resolveBinaryURL()?.path
        let status = await helper.status()

        var payload: [String: JSONValue] = [
            "helper_path": binaryPath.map(JSONValue.string) ?? .null,
            "available": .bool(status.isAvailable),
        ]
        switch status {
        case let .available(accessGroup, teamID):
            payload["access_group"] = .string(accessGroup)
            payload["team_id"] = .string(teamID)
        case let .unavailable(reason):
            payload["reason"] = .string(reason.message)
        }
        let resp = JSONRPCResponse(id: UUID().uuidString, result: payload)
        if options.json {
            printResponse(resp, json: true)
        } else {
            switch status {
            case let .available(accessGroup, teamID):
                print("CtrlXVault available (team: \(teamID), access group: \(accessGroup))")
            case let .unavailable(reason):
                print("CtrlXVault unavailable: \(reason.message)")
            }
        }
    }
}

struct VaultSetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Store an HTTPS-bound API key in CtrlXVault (requires Touch ID; reads secret from TTY or stdin)"
    )
    @Option(name: .long, help: "Plugin ID: codex, claude-code, or antigravity") var plugin: String
    @Option(name: .long, help: "Custom provider ID (must not use reserved subscription prefixes)") var provider: String
    @Option(name: .long, help: "Pinned upstream HTTPS base URL") var url: String
    @Option(name: .long, help: "Auth header: bearer, api-key, auth-token, or x-goog-api-key") var auth: String
    @OptionGroup var options: GlobalOptions

    func run() async throws {
        try rejectRemoteHost(options, command: "vault set")
        guard let resolvedPlugin = ManagedAccountPlugin(rawValue: plugin) else {
            throw ValidationError(VaultError.unsupportedPlugin(plugin).localizedDescription)
        }
        guard !provider.isEmpty, !ManagedSubscriptionProviderID.isReservedCustomProviderID(provider, pluginID: plugin) else {
            throw ValidationError("Invalid custom provider ID '\(provider)'.")
        }
        guard let parsedAuth = VaultAuthHeader.fromCLIFlag(auth) else {
            throw ValidationError("Unsupported --auth '\(auth)'. Use bearer, api-key, auth-token, or x-goog-api-key.")
        }
        let authHeader: VaultAuthHeader
        switch resolvedPlugin {
        case .codex:
            guard parsedAuth == .authorizationBearer else {
                throw ValidationError("Codex providers only support --auth bearer.")
            }
            authHeader = .authorizationBearer
        case .claudeCode:
            guard parsedAuth != .xGoogAPIKey else {
                throw ValidationError("Claude Code providers support --auth api-key or --auth auth-token.")
            }
            // Normalize `--auth bearer` for Claude Code to `.anthropicAuthToken`
            // so `ANTHROPIC_AUTH_TOKEN` and the proxy's `Authorization: Bearer`
            // header always stay aligned.
            authHeader = parsedAuth == .xAPIKey ? .xAPIKey : .anthropicAuthToken
        case .antigravity:
            guard parsedAuth == .xGoogAPIKey else {
                throw ValidationError("Antigravity providers only support --auth x-goog-api-key.")
            }
            authHeader = .xGoogAPIKey
        }
        let normalizedURL: String
        do {
            normalizedURL = try VaultLaunchSpec.normalizedBaseURLString(url)
        } catch let error as VaultError {
            try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
        }

        let secret: String
        if isatty(STDIN_FILENO) == 0 {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            // swiftlint:disable:next optional_data_string_conversion - Preserve replacement decoding for arbitrary stdin bytes.
            secret = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            guard let cStr = getpass("API key for \(plugin)/\(provider) (\(normalizedURL)): ") else {
                try emitCLIError(code: "vault_error", message: "Could not read API key from terminal.", json: options.json)
            }
            defer {
                let len = strlen(cStr)
                if len > 0 { _ = memset_s(cStr, len, 0, len) }
            }
            secret = String(cString: cStr).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !secret.isEmpty else {
            try emitCLIError(code: "validation_error", message: "API key cannot be empty.", json: options.json)
        }

        do {
            let metadata = try await VaultHelperClient.liveValue.setSecret(plugin, provider, normalizedURL, authHeader, secret)
            let resp = JSONRPCResponse(id: UUID().uuidString, result: [
                "stored": .bool(true),
                "plugin_id": .string(metadata.pluginID),
                "provider_id": .string(metadata.providerID),
                "allowed_base_url": .string(metadata.allowedBaseUrl),
                "auth_header": .string(metadata.authHeader.rawValue),
            ])
            if options.json {
                printResponse(resp, json: true)
            } else {
                print("Stored \(metadata.pluginID)/\(metadata.providerID) -> \(metadata.allowedBaseUrl) in CtrlXVault.")
            }
        } catch let error as VaultError {
            try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
        }
    }
}

struct VaultListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ls",
        abstract: "List non-secret CtrlXVault provider bindings"
    )
    @Option(name: .long, help: "Filter by plugin ID: codex, claude-code, or antigravity") var plugin: String?
    @OptionGroup var options: GlobalOptions

    func run() async throws {
        try rejectRemoteHost(options, command: "vault ls")
        if let plugin, ManagedAccountPlugin(rawValue: plugin) == nil {
            throw ValidationError(VaultError.unsupportedPlugin(plugin).localizedDescription)
        }
        let entries = try VaultMetadataStore().list().filter { plugin == nil || $0.pluginID == plugin }
        let items: [JSONValue] = entries.map { entry in
            .object([
                "plugin_id": .string(entry.pluginID),
                "provider_id": .string(entry.providerID),
                "allowed_base_url": .string(entry.allowedBaseUrl),
                "auth_header": .string(entry.authHeader.rawValue),
            ])
        }
        let resp = JSONRPCResponse(id: UUID().uuidString, result: ["providers": .array(items)])
        if options.json {
            printResponse(resp, json: true)
        } else if entries.isEmpty {
            print("No providers stored in CtrlXVault.")
        } else {
            for entry in entries {
                print("\(entry.pluginID)\t\(entry.providerID)\t\(entry.authHeader.rawValue)\t\(entry.allowedBaseUrl)")
            }
        }
    }
}

struct VaultRemoveCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rm",
        abstract: "Delete a stored API key from CtrlXVault (requires Touch ID)"
    )
    @Option(name: .long, help: "Plugin ID: codex, claude-code, or antigravity") var plugin: String
    @Option(name: .long, help: "Provider ID") var provider: String
    @OptionGroup var options: GlobalOptions

    func run() async throws {
        try rejectRemoteHost(options, command: "vault rm")
        guard ManagedAccountPlugin(rawValue: plugin) != nil else {
            throw ValidationError(VaultError.unsupportedPlugin(plugin).localizedDescription)
        }
        do {
            try await VaultHelperClient.liveValue.removeSecret(plugin, provider)
            let resp = JSONRPCResponse(id: UUID().uuidString, result: [
                "removed": .bool(true),
                "plugin_id": .string(plugin),
                "provider_id": .string(provider),
            ])
            if options.json {
                printResponse(resp, json: true)
            } else {
                print("Removed \(plugin)/\(provider) from CtrlXVault.")
            }
        } catch let error as VaultError {
            try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
        }
    }
}

struct VaultMigrateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "migrate",
        abstract: "Interactively migrate legacy login.keychain-db provider API keys into CtrlXVault"
    )
    @Option(name: .long, help: "Optional plugin filter: codex, claude-code, or antigravity") var plugin: String?
    @Flag(name: .customLong("delete-legacy"), help: "Delete legacy login Keychain entry after confirmed Vault migration") var deleteLegacy = false
    @OptionGroup var options: GlobalOptions

    func run() async throws {
        try rejectRemoteHost(options, command: "vault migrate")
        let plugins: [ManagedAccountPlugin]
        if let plugin {
            guard let resolved = ManagedAccountPlugin(rawValue: plugin) else {
                throw ValidationError(VaultError.unsupportedPlugin(plugin).localizedDescription)
            }
            plugins = [resolved]
        } else {
            plugins = ManagedAccountPlugin.allCases
        }

        let engine = VaultMigrationEngine(
            settingsURLForPlugin: { pluginID in
                FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".ctrlx/state/plugins/\(pluginID)/settings.json")
            },
            metadataForProvider: { pluginID, providerID in
                try VaultMetadataStore().metadataThrowing(pluginID: pluginID, providerID: providerID)
            },
            verifyVaultExists: { pluginID, providerID, url, auth, expectedRevision in
                try await VaultHelperClient.liveValue.existsWithRevision(pluginID, providerID, url, auth, expectedRevision)
            },
            storeVaultSecret: { pluginID, providerID, url, auth, secret in
                try await VaultHelperClient.liveValue.setSecretIfAbsent(pluginID, providerID, url, auth, secret)
            },
            removeVaultSecretIfRevision: { pluginID, providerID, expectedRevision in
                try await VaultHelperClient.liveValue.removeSecretIfRevision(pluginID, providerID, expectedRevision)
            },
            readLegacySecret: { account in
                LegacyLoginKeychain.readSecret(account: account)
            },
            readLegacySecretResult: { account in
                LegacyLoginKeychain.readSecretResult(account: account)
            },
            deleteLegacySecret: { account in
                LegacyLoginKeychain.deleteSecret(account: account)
            },
            checkpointFileURL: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".ctrlx/vault/.migrate-pending.json"),
            logProgress: { message in
                if !options.json {
                    print(message)
                }
            }
        )

        let outcome: VaultMigrationEngine.Outcome
        do {
            outcome = try await engine.migrate(plugins: plugins, deleteLegacy: deleteLegacy)
        } catch let error as VaultError {
            try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
        } catch let error as VaultMigrationEngine.Failure {
            try emitCLIError(code: error.code, message: error.message, json: options.json)
        }

        let resp = JSONRPCResponse(id: UUID().uuidString, result: [
            "migrated": .array(outcome.migrated),
            "skipped": .array(outcome.skipped),
        ])
        if options.json {
            printResponse(resp, json: true)
        } else {
            print(Self.formatTextSummary(outcome, pluginFilter: plugin, deleteLegacy: deleteLegacy))
        }
    }

    static func formatTextSummary(
        _ outcome: VaultMigrationEngine.Outcome,
        pluginFilter: String? = nil,
        deleteLegacy: Bool = false
    ) -> String {
        var lines = ["Migrated \(outcome.migrated.count) provider(s), skipped \(outcome.skipped.count)."]
        var retryablePending = 0
        var changedSkipped = 0

        for item in outcome.migrated {
            guard let obj = item.objectValue else { continue }
            if obj["legacy_delete_error"]?.stringValue != nil
                || obj["legacy_delete_skipped"]?.stringValue == "vault_verification_failed" {
                retryablePending += 1
            } else if obj["legacy_delete_skipped"]?.stringValue == "legacy_secret_changed" {
                changedSkipped += 1
            }
        }
        for item in outcome.skipped {
            guard let reason = item.objectValue?["reason"]?.stringValue else { continue }
            if reason == "legacy_delete_failed"
                || reason == "vault_verification_failed"
                || reason == "legacy_read_failed" {
                retryablePending += 1
            } else if reason == "legacy_secret_changed" {
                changedSkipped += 1
            }
        }

        if retryablePending > 0 {
            var retryParts = ["ctrlx vault migrate"]
            if let pluginFilter, !pluginFilter.isEmpty {
                retryParts.append("--plugin \(pluginFilter)")
            }
            if deleteLegacy {
                retryParts.append("--delete-legacy")
            }
            let retryCmd = retryParts.joined(separator: " ")
            let pendingKind = deleteLegacy
                ? "pending verification or legacy Keychain cleanup"
                : "pending verification"
            lines.append("Warning: \(retryablePending) provider(s) still have \(pendingKind); re-run `\(retryCmd)` to retry.")
        }
        if changedSkipped > 0 {
            lines.append("Note: \(changedSkipped) provider(s) kept their legacy Keychain entry because the legacy secret changed during migration.")
        }
        return lines.joined(separator: "\n")
    }
}

/// Core per-provider migration engine for `ctrlx vault migrate`.
///
/// Guarantees:
/// - Loopback & HTTPS validation run BEFORE checking existing Vault metadata.
/// - Resuming an interrupted migration (`storage_mode != vault_data_protection`
///   with existing metadata) requires an explicit per-migration checkpoint
///   (non-secret SHA-256 digest of the legacy secret) matching the current
///   legacy Keychain value, exact URL & auth header match, AND confirmed
///   existence in Keychain via `CtrlXVault exists`; an independent `vault set`
///   record with the same endpoint never deletes the legacy Keychain entry.
/// - Re-reads `settings.json` fresh before storing and after Touch ID, merges
///   ONLY `storage_mode` when unchanged, and rolls back its own uncommitted
///   Vault binding on concurrent conflict so concurrent edits to URL B are
///   never hijacked by a stale binding for URL A.
struct VaultMigrationEngine: Sendable {
    struct Failure: Error {
        let code: String
        let message: String
    }

    struct Outcome: Sendable {
        let migrated: [JSONValue]
        let skipped: [JSONValue]
    }

    struct PendingMigrationEntry: Codable, Sendable, Equatable {
        let pluginID: String
        let providerID: String
        let allowedBaseURL: String
        let authHeader: VaultAuthHeader
        let legacySecretSHA256: String
        /// Exact `VaultProviderMetadata.revision` minted by `CtrlXVault set`
        /// during this migration (`R23`). Any independent `vault set` or `rm`
        /// changes/clears `revision` and immediately invalidates this checkpoint.
        let vaultRevision: String

        var key: String {
            "\(pluginID)/\(providerID)"
        }
    }

    let settingsURLForPlugin: @Sendable (String) -> URL
    let metadataForProvider: @Sendable (String, String) throws -> VaultProviderMetadata?
    let verifyVaultExists: @Sendable (String, String, String, VaultAuthHeader, String?) async throws -> Bool
    let storeVaultSecret: @Sendable (String, String, String, VaultAuthHeader, String) async throws -> VaultProviderMetadata
    let removeVaultSecretIfRevision: @Sendable (String, String, String) async throws -> Bool
    let readLegacySecret: @Sendable (String) -> String?
    var readLegacySecretResult: (@Sendable (String) -> LegacyLoginKeychain.ReadResult)?
    let deleteLegacySecret: @Sendable (String) -> OSStatus
    let checkpointFileURL: URL?
    let logProgress: @Sendable (String) -> Void

    init(
        settingsURLForPlugin: @escaping @Sendable (String) -> URL,
        metadataForProvider: @escaping @Sendable (String, String) throws -> VaultProviderMetadata?,
        verifyVaultExists: @escaping @Sendable (String, String, String, VaultAuthHeader, String?) async throws -> Bool,
        storeVaultSecret: @escaping @Sendable (String, String, String, VaultAuthHeader, String) async throws -> VaultProviderMetadata,
        removeVaultSecretIfRevision: @escaping @Sendable (String, String, String) async throws -> Bool = { _, _, _ in false },
        readLegacySecret: @escaping @Sendable (String) -> String?,
        readLegacySecretResult: (@Sendable (String) -> LegacyLoginKeychain.ReadResult)? = nil,
        deleteLegacySecret: @escaping @Sendable (String) -> OSStatus,
        checkpointFileURL: URL? = nil,
        logProgress: @escaping @Sendable (String) -> Void
    ) {
        self.settingsURLForPlugin = settingsURLForPlugin
        self.metadataForProvider = metadataForProvider
        self.verifyVaultExists = verifyVaultExists
        self.storeVaultSecret = storeVaultSecret
        self.removeVaultSecretIfRevision = removeVaultSecretIfRevision
        self.readLegacySecret = readLegacySecret
        self.readLegacySecretResult = readLegacySecretResult
        self.deleteLegacySecret = deleteLegacySecret
        self.checkpointFileURL = checkpointFileURL
        self.logProgress = logProgress
    }

    static func sha256Hex(_ secret: String) -> String {
        let digest = SHA256.hash(data: Data(secret.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func migrate(plugins: [ManagedAccountPlugin], deleteLegacy: Bool) async throws -> Outcome {
        var migrated: [JSONValue] = []
        var skipped: [JSONValue] = []

        for item in plugins {
            let settingsURL = settingsURLForPlugin(item.pluginID)
            let initialState = readSettingsState(at: settingsURL)
            var candidateIDs: [String]
            switch initialState {
            case .invalid:
                continue
            case .missing:
                candidateIDs = []
            case let .loaded(_, providers):
                candidateIDs = providers.compactMap { $0["id"] as? String }
            }
            // D04: Legacy single-key Antigravity configs have no `providers[]`
            // entry yet; synthesize the official "gemini" candidate whenever a
            // legacy Keychain item or pending checkpoint exists.
            if item == .antigravity, !candidateIDs.contains(Self.legacyGeminiProviderID) {
                let legacyAccount = VaultLaunchSpec.keychainAccount(
                    pluginID: item.pluginID,
                    providerID: Self.legacyGeminiProviderID
                )
                let hasCheckpoint = loadCheckpoint(
                    pluginID: item.pluginID,
                    providerID: Self.legacyGeminiProviderID
                ) != nil
                let shouldSynthesize: Bool = if hasCheckpoint {
                    true
                } else {
                    switch readLegacy(legacyAccount) {
                    case let .found(secret): !secret.isEmpty
                    case .failed: true
                    case .notFound: false
                    }
                }
                if shouldSynthesize {
                    candidateIDs.append(Self.legacyGeminiProviderID)
                }
            }
            guard !candidateIDs.isEmpty else {
                continue
            }

            for providerID in candidateIDs {
                // Re-read fresh settings before each item so prior or concurrent
                // edits are respected.
                guard
                    let profile = resolveCandidateProfile(at: settingsURL, plugin: item, providerID: providerID),
                    let baseURL = profile["base_url"] as? String else {
                    skipped.append(.object([
                        "plugin_id": .string(item.pluginID),
                        "provider_id": .string(providerID),
                        "reason": .string("provider_removed"),
                    ]))
                    continue
                }

                // Step 1: Validate loopback / HTTPS BEFORE trusting any existing
                // Vault metadata so local endpoints never get marked Vault-backed.
                if VaultLaunchSpec.isLoopbackBaseURL(baseURL) {
                    skipped.append(.object([
                        "plugin_id": .string(item.pluginID),
                        "provider_id": .string(providerID),
                        "reason": .string("loopback_direct"),
                    ]))
                    continue
                }
                guard let normalized = try? VaultLaunchSpec.normalizedBaseURLString(baseURL) else {
                    skipped.append(.object([
                        "plugin_id": .string(item.pluginID),
                        "provider_id": .string(providerID),
                        "reason": .string("non_https_url"),
                    ]))
                    continue
                }

                let expectedAuth = expectedAuthHeader(plugin: item, profile: profile)
                let currentStorageMode = profile["storage_mode"] as? String
                let account = VaultLaunchSpec.keychainAccount(pluginID: item.pluginID, providerID: providerID)

                // Step 2: Existing metadata present — ONLY resume when backed by
                // a migration checkpoint whose non-secret SHA-256 matches the
                // current legacy Keychain secret (proving this entry originated
                // from an interrupted `vault migrate`, NOT an independent
                // `ctrlx vault set` for the same endpoint).
                let existingMeta: VaultProviderMetadata?
                do {
                    existingMeta = try metadataForProvider(item.pluginID, providerID)
                } catch {
                    skipped.append(.object([
                        "plugin_id": .string(item.pluginID),
                        "provider_id": .string(providerID),
                        "reason": .string("vault_verification_failed"),
                        "error": .string(error.localizedDescription),
                    ]))
                    continue
                }

                if let existingMeta {
                    let boundNormalized = try? VaultLaunchSpec.normalizedBaseURLString(existingMeta.allowedBaseUrl)
                    let metadataConsistent = boundNormalized == normalized && existingMeta.authHeader == expectedAuth
                    let checkpoint = loadCheckpoint(pluginID: item.pluginID, providerID: providerID)
                    let checkpointMatchesBinding = checkpoint?.allowedBaseURL == normalized
                        && checkpoint?.authHeader == expectedAuth
                    let revisionMatches: Bool = if let checkpoint, !checkpoint.vaultRevision.isEmpty,
                                                   let currentRev = existingMeta.revision, !currentRev.isEmpty {
                        currentRev == checkpoint.vaultRevision
                    } else {
                        false
                    }
                    let legacyRead = readLegacy(account)

                    if currentStorageMode == VaultProviderStorageMode.vaultDataProtection.rawValue {
                        // R23 / R62: If settings were already flipped to Vault mode
                        // on an earlier run whose post-merge verification or legacy
                        // deletion failed transiently under `--delete-legacy`, retry
                        // the deferred legacy cleanup once the helper/Keychain recovers.
                        if deleteLegacy, let checkpoint {
                            switch legacyRead {
                            case let .failed(status):
                                // Keep checkpoint so retry can clean up once Keychain is accessible.
                                skipped.append(.object([
                                    "plugin_id": .string(item.pluginID),
                                    "provider_id": .string(providerID),
                                    "reason": .string("legacy_delete_failed"),
                                    "deleted_legacy": .bool(false),
                                    "legacy_delete_error": .string("OSStatus \(status)"),
                                ]))
                                continue
                            case .notFound:
                                removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                            case let .found(currentLegacy):
                                if currentLegacy.isEmpty {
                                    removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                                } else if !metadataConsistent || !checkpointMatchesBinding || !revisionMatches {
                                    removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                                    skipped.append(.object([
                                        "plugin_id": .string(item.pluginID),
                                        "provider_id": .string(providerID),
                                        "reason": .string("vault_binding_conflict"),
                                    ]))
                                    continue
                                } else if Self.sha256Hex(currentLegacy) != checkpoint.legacySecretSHA256 {
                                    // Legacy secret rotated — protect the new value and retire stale checkpoint.
                                    removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                                    skipped.append(.object([
                                        "plugin_id": .string(item.pluginID),
                                        "provider_id": .string(providerID),
                                        "reason": .string("legacy_secret_changed"),
                                        "deleted_legacy": .bool(false),
                                        "legacy_delete_skipped": .string("legacy_secret_changed"),
                                    ]))
                                    continue
                                } else {
                                    switch await verifyCommittedRevision(
                                        pluginID: item.pluginID,
                                        providerID: providerID,
                                        normalizedURL: normalized,
                                        authHeader: expectedAuth,
                                        expectedRevision: checkpoint.vaultRevision
                                    ) {
                                    case .confirmed:
                                        switch maybeDeleteLegacy(
                                            account: account,
                                            deleteLegacy: true,
                                            expectedLegacySHA256: checkpoint.legacySecretSHA256
                                        ) {
                                        case .deleted:
                                            removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                                            migrated.append(.object([
                                                "plugin_id": .string(item.pluginID),
                                                "provider_id": .string(providerID),
                                                "allowed_base_url": .string(normalized),
                                                "deleted_legacy": .bool(true),
                                                "completed_legacy_cleanup": .bool(true),
                                            ]))
                                        case .alreadyAbsent:
                                            removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                                            migrated.append(.object([
                                                "plugin_id": .string(item.pluginID),
                                                "provider_id": .string(providerID),
                                                "allowed_base_url": .string(normalized),
                                                "deleted_legacy": .bool(false),
                                                "completed_legacy_cleanup": .bool(true),
                                            ]))
                                        case .skippedChanged:
                                            removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                                            skipped.append(.object([
                                                "plugin_id": .string(item.pluginID),
                                                "provider_id": .string(providerID),
                                                "reason": .string("legacy_secret_changed"),
                                                "deleted_legacy": .bool(false),
                                                "legacy_delete_skipped": .string("legacy_secret_changed"),
                                            ]))
                                        case let .failed(errorMessage):
                                            // Keep checkpoint so the caller can retry `--delete-legacy` (`R62`).
                                            skipped.append(.object([
                                                "plugin_id": .string(item.pluginID),
                                                "provider_id": .string(providerID),
                                                "reason": .string("legacy_delete_failed"),
                                                "deleted_legacy": .bool(false),
                                                "legacy_delete_error": .string(errorMessage),
                                            ]))
                                        }
                                        continue
                                    case .mismatch:
                                        removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                                        skipped.append(.object([
                                            "plugin_id": .string(item.pluginID),
                                            "provider_id": .string(providerID),
                                            "reason": .string("vault_binding_conflict"),
                                        ]))
                                        continue
                                    case let .verificationFailed(message):
                                        // Keep checkpoint so the caller can retry once the helper recovers.
                                        skipped.append(.object([
                                            "plugin_id": .string(item.pluginID),
                                            "provider_id": .string(providerID),
                                            "reason": .string("vault_verification_failed"),
                                            "error": .string(message),
                                        ]))
                                        continue
                                    }
                                }
                            }
                        } else if checkpoint != nil, case .notFound = legacyRead {
                            removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                        }
                        skipped.append(.object([
                            "plugin_id": .string(item.pluginID),
                            "provider_id": .string(providerID),
                            "reason": .string("already_in_vault"),
                        ]))
                        continue
                    }

                    if checkpoint != nil, case let .failed(status) = legacyRead {
                        // Do not misclassify a transient Keychain read error as an absent legacy secret.
                        skipped.append(.object([
                            "plugin_id": .string(item.pluginID),
                            "provider_id": .string(providerID),
                            "reason": .string("legacy_read_failed"),
                            "error": .string("OSStatus \(status)"),
                        ]))
                        continue
                    }

                    let checkpointMatchesLegacy: Bool = if let checkpoint {
                        switch legacyRead {
                        case let .found(currentLegacy) where !currentLegacy.isEmpty:
                            Self.sha256Hex(currentLegacy) == checkpoint.legacySecretSHA256
                        case .notFound,
                             .found:
                            // Legacy secret confirmed absent (deleted on an earlier attempt).
                            true
                        case .failed:
                            false
                        }
                    } else {
                        false
                    }

                    guard metadataConsistent && checkpointMatchesBinding && revisionMatches && checkpointMatchesLegacy,
                          let expectedLegacySHA = checkpoint?.legacySecretSHA256,
                          let expectedRev = checkpoint?.vaultRevision else {
                        if checkpoint != nil && !revisionMatches {
                            // An independent `vault set` or `rm` superseded the
                            // interrupted migration — retire the stale checkpoint.
                            removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                        }
                        skipped.append(.object([
                            "plugin_id": .string(item.pluginID),
                            "provider_id": .string(providerID),
                            "reason": .string("vault_binding_conflict"),
                        ]))
                        continue
                    }

                    switch await verifyCommittedRevision(
                        pluginID: item.pluginID,
                        providerID: providerID,
                        normalizedURL: normalized,
                        authHeader: expectedAuth,
                        expectedRevision: expectedRev
                    ) {
                    case .confirmed:
                        break
                    case .mismatch:
                        removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                        skipped.append(.object([
                            "plugin_id": .string(item.pluginID),
                            "provider_id": .string(providerID),
                            "reason": .string("vault_binding_conflict"),
                        ]))
                        continue
                    case let .verificationFailed(message):
                        // Transient helper failure: preserve checkpoint so retry succeeds cleanly (`R23`).
                        skipped.append(.object([
                            "plugin_id": .string(item.pluginID),
                            "provider_id": .string(providerID),
                            "reason": .string("vault_verification_failed"),
                            "error": .string(message),
                        ]))
                        continue
                    }

                    switch try mergeStorageModeIfUnchanged(
                        at: settingsURL,
                        plugin: item,
                        providerID: providerID,
                        expectedNormalizedURL: normalized,
                        expectedAuthHeader: expectedAuth
                    ) {
                    case .updated:
                        let entry = await finalizeAfterSettingsUpdated(
                            pluginID: item.pluginID,
                            providerID: providerID,
                            normalizedURL: normalized,
                            authHeader: expectedAuth,
                            expectedRevision: expectedRev,
                            account: account,
                            deleteLegacy: deleteLegacy,
                            expectedLegacySHA256: expectedLegacySHA,
                            repairedSettings: true
                        )
                        migrated.append(.object(entry))
                    case .conflict:
                        skipped.append(.object([
                            "plugin_id": .string(item.pluginID),
                            "provider_id": .string(providerID),
                            "reason": .string("settings_changed_concurrently"),
                        ]))
                    }
                    continue
                }

                // Step 3: Fresh migration from legacy login Keychain.
                let legacySecret: String
                switch readLegacy(account) {
                case let .found(secret) where !secret.isEmpty:
                    legacySecret = secret
                case .notFound,
                     .found:
                    skipped.append(.object([
                        "plugin_id": .string(item.pluginID),
                        "provider_id": .string(providerID),
                        "reason": .string("no_legacy_secret"),
                    ]))
                    continue
                case let .failed(status):
                    skipped.append(.object([
                        "plugin_id": .string(item.pluginID),
                        "provider_id": .string(providerID),
                        "reason": .string("legacy_read_failed"),
                        "error": .string("OSStatus \(status)"),
                    ]))
                    continue
                }

                // Re-verify settings and absence of metadata immediately before
                // mutating Keychain so an earlier concurrent edit to URL B never
                // gets overwritten by A.
                let preStoreMeta: VaultProviderMetadata?
                do {
                    preStoreMeta = try metadataForProvider(item.pluginID, providerID)
                } catch {
                    skipped.append(.object([
                        "plugin_id": .string(item.pluginID),
                        "provider_id": .string(providerID),
                        "reason": .string("vault_verification_failed"),
                        "error": .string(error.localizedDescription),
                    ]))
                    continue
                }
                guard
                    isSettingsUnchanged(
                        at: settingsURL,
                        plugin: item,
                        providerID: providerID,
                        expectedNormalizedURL: normalized,
                        expectedAuthHeader: expectedAuth
                    ),
                    preStoreMeta == nil else {
                    skipped.append(.object([
                        "plugin_id": .string(item.pluginID),
                        "provider_id": .string(providerID),
                        "reason": .string("settings_changed_concurrently"),
                    ]))
                    continue
                }

                let legacyDigest = Self.sha256Hex(legacySecret)
                logProgress("Migrating \(item.pluginID)/\(providerID) (\(normalized)) to CtrlXVault...")
                let committedMetadata: VaultProviderMetadata
                do {
                    committedMetadata = try await storeVaultSecret(item.pluginID, providerID, normalized, expectedAuth, legacySecret)
                } catch VaultError.entryAlreadyExists {
                    // An independent `ctrlx vault set` committed while we waited
                    // for `providers.lock` (`R36`) — preserve it and skip cleanly.
                    skipped.append(.object([
                        "plugin_id": .string(item.pluginID),
                        "provider_id": .string(providerID),
                        "reason": .string("vault_binding_conflict"),
                    ]))
                    continue
                }
                let writtenRevision = committedMetadata.revision ?? ""
                if !writtenRevision.isEmpty {
                    saveCheckpoint(PendingMigrationEntry(
                        pluginID: item.pluginID,
                        providerID: providerID,
                        allowedBaseURL: normalized,
                        authHeader: expectedAuth,
                        legacySecretSHA256: legacyDigest,
                        vaultRevision: writtenRevision
                    ))
                }

                // Step 4: Re-read fresh settings AND verify the exact written
                // Vault revision AFTER Touch ID (`R23`, `R36`).
                // - If settings changed concurrently, roll back ONLY our exact
                //   `writtenRevision` via CAS.
                // - If settings stayed unchanged but Vault was concurrently
                //   deleted or replaced (`writtenRevision` no longer live),
                //   retire the checkpoint, do NOT write `vault_data_protection`,
                //   and NEVER delete the legacy secret (`R23`).
                let settingsStillMatch = isSettingsUnchanged(
                    at: settingsURL,
                    plugin: item,
                    providerID: providerID,
                    expectedNormalizedURL: normalized,
                    expectedAuthHeader: expectedAuth
                )
                if settingsStillMatch {
                    switch await verifyCommittedRevision(
                        pluginID: item.pluginID,
                        providerID: providerID,
                        normalizedURL: normalized,
                        authHeader: expectedAuth,
                        expectedRevision: writtenRevision
                    ) {
                    case .confirmed:
                        break
                    case .mismatch:
                        removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                        skipped.append(.object([
                            "plugin_id": .string(item.pluginID),
                            "provider_id": .string(providerID),
                            "reason": .string("vault_binding_conflict"),
                        ]))
                        continue
                    case let .verificationFailed(message):
                        // Transient helper error: keep checkpoint intact so a retry resumes cleanly (`R23`).
                        skipped.append(.object([
                            "plugin_id": .string(item.pluginID),
                            "provider_id": .string(providerID),
                            "reason": .string("vault_verification_failed"),
                            "error": .string(message),
                        ]))
                        continue
                    }
                }

                switch try mergeStorageModeIfUnchanged(
                    at: settingsURL,
                    plugin: item,
                    providerID: providerID,
                    expectedNormalizedURL: normalized,
                    expectedAuthHeader: expectedAuth
                ) {
                case .updated:
                    let entry = await finalizeAfterSettingsUpdated(
                        pluginID: item.pluginID,
                        providerID: providerID,
                        normalizedURL: normalized,
                        authHeader: expectedAuth,
                        expectedRevision: writtenRevision,
                        account: account,
                        deleteLegacy: deleteLegacy,
                        expectedLegacySHA256: legacyDigest,
                        repairedSettings: false
                    )
                    migrated.append(.object(entry))
                case .conflict:
                    removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                    var rolledBack = false
                    var rollbackFailed = false
                    // Atomic compare-and-delete under `providers.lock` by exact
                    // `writtenRevision` (`R36`): never deletes a newer Vault
                    // write even if it targets the exact same URL & auth header.
                    if !writtenRevision.isEmpty {
                        do {
                            rolledBack = try await removeVaultSecretIfRevision(item.pluginID, providerID, writtenRevision)
                        } catch {
                            rollbackFailed = true
                        }
                    }
                    var skippedEntry: [String: JSONValue] = [
                        "plugin_id": .string(item.pluginID),
                        "provider_id": .string(providerID),
                        "reason": .string("settings_changed_concurrently"),
                        "rolled_back_vault": .bool(rolledBack),
                    ]
                    if rollbackFailed {
                        skippedEntry["vault_rollback_failed"] = .bool(true)
                    }
                    skipped.append(.object(skippedEntry))
                }
            }
        }

        return Outcome(migrated: migrated, skipped: skipped)
    }

    private enum RevisionVerification: Equatable {
        case confirmed
        case mismatch
        case verificationFailed(String)
    }

    private func verifyCommittedRevision(
        pluginID: String,
        providerID: String,
        normalizedURL: String,
        authHeader: VaultAuthHeader,
        expectedRevision: String
    ) async -> RevisionVerification {
        guard !expectedRevision.isEmpty else { return .mismatch }
        let meta: VaultProviderMetadata?
        do {
            meta = try metadataForProvider(pluginID, providerID)
        } catch {
            return .verificationFailed(error.localizedDescription)
        }
        guard let meta,
              meta.revision == expectedRevision,
              let boundURL = try? VaultLaunchSpec.normalizedBaseURLString(meta.allowedBaseUrl),
              boundURL == normalizedURL,
              meta.authHeader == authHeader else {
            return .mismatch
        }
        do {
            return try await verifyVaultExists(pluginID, providerID, normalizedURL, authHeader, expectedRevision)
                ? .confirmed
                : .mismatch
        } catch {
            return .verificationFailed(error.localizedDescription)
        }
    }

    private func finalizeAfterSettingsUpdated(
        pluginID: String,
        providerID: String,
        normalizedURL: String,
        authHeader: VaultAuthHeader,
        expectedRevision: String,
        account: String,
        deleteLegacy: Bool,
        expectedLegacySHA256: String,
        repairedSettings: Bool
    ) async -> [String: JSONValue] {
        var entry: [String: JSONValue] = [
            "plugin_id": .string(pluginID),
            "provider_id": .string(providerID),
            "allowed_base_url": .string(normalizedURL),
        ]
        if repairedSettings {
            entry["repaired_settings"] = .bool(true)
        }
        guard deleteLegacy else {
            removeCheckpoint(pluginID: pluginID, providerID: providerID)
            entry["deleted_legacy"] = .bool(false)
            return entry
        }

        switch await verifyCommittedRevision(
            pluginID: pluginID,
            providerID: providerID,
            normalizedURL: normalizedURL,
            authHeader: authHeader,
            expectedRevision: expectedRevision
        ) {
        case .confirmed:
            switch maybeDeleteLegacy(
                account: account,
                deleteLegacy: true,
                expectedLegacySHA256: expectedLegacySHA256
            ) {
            case .deleted:
                removeCheckpoint(pluginID: pluginID, providerID: providerID)
                entry["deleted_legacy"] = .bool(true)
            case .alreadyAbsent:
                removeCheckpoint(pluginID: pluginID, providerID: providerID)
                entry["deleted_legacy"] = .bool(false)
            case .skippedChanged:
                removeCheckpoint(pluginID: pluginID, providerID: providerID)
                entry["deleted_legacy"] = .bool(false)
                entry["legacy_delete_skipped"] = .string("legacy_secret_changed")
            case let .failed(errorMessage):
                // Keep checkpoint so a retry with `--delete-legacy` can complete cleanup (`R62`).
                entry["deleted_legacy"] = .bool(false)
                entry["legacy_delete_error"] = .string(errorMessage)
            }
        case .mismatch:
            removeCheckpoint(pluginID: pluginID, providerID: providerID)
            entry["deleted_legacy"] = .bool(false)
            entry["legacy_delete_skipped"] = .string("vault_revision_changed")
        case let .verificationFailed(message):
            // Keep checkpoint so a subsequent `vault migrate --delete-legacy` can
            // finish legacy cleanup once the helper recovers (`R23`).
            entry["deleted_legacy"] = .bool(false)
            entry["legacy_delete_skipped"] = .string("vault_verification_failed")
            entry["legacy_delete_error"] = .string(message)
        }
        return entry
    }

    private static let legacyGeminiProviderID = "gemini"
    private static let officialGeminiBaseURL = "https://generativelanguage.googleapis.com"

    private static func synthesizedGeminiProfileDict(storageMode: String? = nil) -> [String: Any] {
        var dict: [String: Any] = [
            "id": legacyGeminiProviderID,
            "name": "Gemini API",
            "base_url": officialGeminiBaseURL,
            "model": "",
            "environment_key": "GEMINI_API_KEY",
        ]
        if let storageMode {
            dict["storage_mode"] = storageMode
        }
        return dict
    }

    private func isSettingsUnchanged(
        at url: URL,
        plugin: ManagedAccountPlugin,
        providerID: String,
        expectedNormalizedURL: String,
        expectedAuthHeader: VaultAuthHeader
    ) -> Bool {
        guard
            let profile = resolveCandidateProfile(at: url, plugin: plugin, providerID: providerID),
            let currentBaseURL = profile["base_url"] as? String,
            let currentNormalized = try? VaultLaunchSpec.normalizedBaseURLString(currentBaseURL) else {
            return false
        }
        return currentNormalized == expectedNormalizedURL
            && self.expectedAuthHeader(plugin: plugin, profile: profile) == expectedAuthHeader
    }

    private func loadCheckpoint(pluginID: String, providerID: String) -> PendingMigrationEntry? {
        guard let url = checkpointFileURL,
              let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([String: PendingMigrationEntry].self, from: data) else {
            return nil
        }
        return entries["\(pluginID)/\(providerID)"]
    }

    private func saveCheckpoint(_ entry: PendingMigrationEntry) {
        guard let url = checkpointFileURL else { return }
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var map = (try? Data(contentsOf: url)).flatMap {
            try? JSONDecoder().decode([String: PendingMigrationEntry].self, from: $0)
        } ?? [:]
        map[entry.key] = entry
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let encoded = try? encoder.encode(map) {
            try? encoded.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    private func removeCheckpoint(pluginID: String, providerID: String) {
        guard let url = checkpointFileURL,
              let data = try? Data(contentsOf: url),
              var map = try? JSONDecoder().decode([String: PendingMigrationEntry].self, from: data) else {
            return
        }
        guard map.removeValue(forKey: "\(pluginID)/\(providerID)") != nil else { return }
        if map.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let encoded = try? encoder.encode(map) {
                try? encoded.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
    }

    private enum MergeOutcome {
        case updated
        case conflict
    }

    private enum SettingsReadState {
        case missing
        case invalid
        case loaded(root: [String: Any], providers: [[String: Any]])
    }

    private func readSettingsState(at url: URL) -> SettingsReadState {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .missing
        }
        guard
            let data = try? Data(contentsOf: url),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .invalid
        }
        if let rawProviders = root["providers"] {
            guard let providers = rawProviders as? [[String: Any]] else {
                return .invalid
            }
            return .loaded(root: root, providers: providers)
        }
        return .loaded(root: root, providers: [])
    }

    private func resolveCandidateProfile(
        at url: URL,
        plugin: ManagedAccountPlugin,
        providerID: String
    ) -> [String: Any]? {
        switch readSettingsState(at: url) {
        case .invalid:
            return nil
        case .missing:
            if plugin == .antigravity && providerID == Self.legacyGeminiProviderID {
                return Self.synthesizedGeminiProfileDict()
            }
            return nil
        case let .loaded(_, providers):
            if let existing = providers.first(where: { ($0["id"] as? String) == providerID }) {
                return existing
            }
            if plugin == .antigravity && providerID == Self.legacyGeminiProviderID {
                return Self.synthesizedGeminiProfileDict()
            }
            return nil
        }
    }

    private func expectedAuthHeader(plugin: ManagedAccountPlugin, profile: [String: Any]) -> VaultAuthHeader {
        switch plugin {
        case .claudeCode:
            let kind = profile["auth_kind"] as? String
            return kind == "auth_token" ? .anthropicAuthToken : .xAPIKey
        case .antigravity:
            return .xGoogAPIKey
        case .codex:
            return .authorizationBearer
        }
    }

    private func mergeStorageModeIfUnchanged(
        at url: URL,
        plugin: ManagedAccountPlugin,
        providerID: String,
        expectedNormalizedURL: String,
        expectedAuthHeader: VaultAuthHeader
    ) throws -> MergeOutcome {
        var root: [String: Any]
        var providers: [[String: Any]]
        switch readSettingsState(at: url) {
        case .invalid:
            return .conflict
        case .missing:
            guard plugin == .antigravity && providerID == Self.legacyGeminiProviderID else {
                return .conflict
            }
            root = [:]
            providers = []
        case let .loaded(loadedRoot, loadedProviders):
            root = loadedRoot
            providers = loadedProviders
        }

        if let idx = providers.firstIndex(where: { ($0["id"] as? String) == providerID }) {
            guard
                let currentBaseURL = providers[idx]["base_url"] as? String,
                let currentNormalized = try? VaultLaunchSpec.normalizedBaseURLString(currentBaseURL),
                currentNormalized == expectedNormalizedURL,
                self.expectedAuthHeader(plugin: plugin, profile: providers[idx]) == expectedAuthHeader else {
                return .conflict
            }
            providers[idx]["storage_mode"] = VaultProviderStorageMode.vaultDataProtection.rawValue
        } else if plugin == .antigravity && providerID == Self.legacyGeminiProviderID {
            guard
                expectedNormalizedURL == Self.officialGeminiBaseURL,
                expectedAuthHeader == .xGoogAPIKey else {
                return .conflict
            }
            providers.append(Self.synthesizedGeminiProfileDict(storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue))
            if root["default_provider_id"] == nil,
               (root["native_authentication"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == Self.legacyGeminiProviderID {
                root["default_provider_id"] = Self.legacyGeminiProviderID
                root.removeValue(forKey: "native_authentication")
            }
        } else {
            return .conflict
        }
        root["providers"] = providers
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let encoded = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
            try encoded.write(to: url, options: .atomic)
            return .updated
        } catch {
            throw Failure(
                code: "settings_write_failed",
                message: "Stored '\(providerID)' in CtrlXVault but failed to update \(url.path); legacy Keychain item was preserved: \(error.localizedDescription)"
            )
        }
    }

    private enum LegacyDeleteOutcome: Equatable {
        case deleted
        case alreadyAbsent
        case skippedChanged
        case failed(String)
    }

    private func readLegacy(_ account: String) -> LegacyLoginKeychain.ReadResult {
        if let readLegacySecretResult {
            return readLegacySecretResult(account)
        }
        if let value = readLegacySecret(account), !value.isEmpty {
            return .found(value)
        }
        return .notFound
    }

    private func maybeDeleteLegacy(
        account: String,
        deleteLegacy: Bool,
        expectedLegacySHA256: String
    ) -> LegacyDeleteOutcome {
        guard deleteLegacy else { return .alreadyAbsent }
        // R48 / R62: Re-read the legacy Keychain entry immediately before
        // deletion, distinguishing confirmed absence (`errSecItemNotFound`),
        // transient read failure (keep checkpoint for retry), and rotation
        // (protect the newer value).
        switch readLegacy(account) {
        case .notFound:
            return .alreadyAbsent
        case let .failed(status):
            return .failed("OSStatus \(status)")
        case let .found(currentLegacy):
            guard !currentLegacy.isEmpty else { return .alreadyAbsent }
            guard Self.sha256Hex(currentLegacy) == expectedLegacySHA256 else {
                return .skippedChanged
            }
            let status = deleteLegacySecret(account)
            if status == errSecSuccess {
                return .deleted
            }
            if status == errSecItemNotFound {
                return .alreadyAbsent
            }
            return .failed("OSStatus \(status)")
        }
    }
}
