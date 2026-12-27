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
            VaultPolicyCommand.self,
            VaultSyncCommand.self,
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
    @Option(name: .long, help: "Access policy: unattended (default for new) or touch-id (omit when rotating to preserve current policy)") var policy: String?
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
        let parsedPolicy: VaultAccessPolicy?
        if let policy {
            guard let resolvedPolicy = VaultAccessPolicy.fromCLIFlag(policy) else {
                throw ValidationError("Unsupported --policy '\(policy)'. Use unattended or touch-id.")
            }
            parsedPolicy = resolvedPolicy
        } else {
            parsedPolicy = nil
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
            let metadata: VaultProviderMetadata = if let parsedPolicy {
                try await VaultHelperClient.liveValue.setSecretWithPolicy(
                    plugin,
                    provider,
                    normalizedURL,
                    authHeader,
                    secret,
                    parsedPolicy,
                    false
                )
            } else {
                try await VaultHelperClient.liveValue.setSecret(plugin, provider, normalizedURL, authHeader, secret)
            }
            let resp = JSONRPCResponse(id: UUID().uuidString, result: [
                "stored": .bool(true),
                "plugin_id": .string(metadata.pluginID),
                "provider_id": .string(metadata.providerID),
                "allowed_base_url": .string(metadata.allowedBaseUrl),
                "auth_header": .string(metadata.authHeader.rawValue),
                "access_policy": .string(metadata.effectiveAccessPolicy.rawValue),
            ])
            if options.json {
                printResponse(resp, json: true)
            } else {
                print("Stored \(metadata.pluginID)/\(metadata.providerID) -> \(metadata.allowedBaseUrl) in CtrlXVault (\(metadata.effectiveAccessPolicy.badgeTitle)).")
            }
        } catch let error as VaultError {
            try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
        }
    }
}

struct VaultPolicyCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "policy",
        abstract: "Switch a stored CtrlXVault provider's access policy between unattended (Remote) and touch-id (requires local Touch ID)"
    )
    @Option(name: .long, help: "Plugin ID: codex, claude-code, or antigravity") var plugin: String
    @Option(name: .long, help: "Provider ID") var provider: String
    @Option(name: .long, help: "Target access policy: unattended or touch-id") var policy: String
    @OptionGroup var options: GlobalOptions

    func run() async throws {
        try rejectRemoteHost(options, command: "vault policy")
        guard ManagedAccountPlugin(rawValue: plugin) != nil else {
            throw ValidationError(VaultError.unsupportedPlugin(plugin).localizedDescription)
        }
        guard !provider.isEmpty else {
            throw ValidationError("Provider ID cannot be empty.")
        }
        guard let parsedPolicy = VaultAccessPolicy.fromCLIFlag(policy) else {
            throw ValidationError("Unsupported --policy '\(policy)'. Use unattended or touch-id.")
        }

        do {
            let metadata = try await VaultHelperClient.liveValue.setPolicy(plugin, provider, parsedPolicy)
            var result: [String: JSONValue] = [
                "updated": .bool(true),
                "plugin_id": .string(metadata.pluginID),
                "provider_id": .string(metadata.providerID),
                "allowed_base_url": .string(metadata.allowedBaseUrl),
                "auth_header": .string(metadata.authHeader.rawValue),
                "access_policy": .string(metadata.effectiveAccessPolicy.rawValue),
            ]
            if let revision = metadata.revision {
                result["revision"] = .string(revision)
            }
            let resp = JSONRPCResponse(id: UUID().uuidString, result: result)
            if options.json {
                printResponse(resp, json: true)
            } else {
                print("Updated \(metadata.pluginID)/\(metadata.providerID) access policy to \(metadata.effectiveAccessPolicy.badgeTitle).")
            }
        } catch let error as VaultError {
            try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
        }
    }
}

struct VaultSyncCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sync",
        abstract: "Reconcile CtrlXVault metadata index policies with Data Protection Keychain without prompting Touch ID"
    )
    @Option(name: .long, help: "Optional plugin filter: codex, claude-code, or antigravity") var plugin: String?
    @Option(name: .long, help: "Optional provider ID filter") var provider: String?
    @OptionGroup var options: GlobalOptions

    static func configuredVaultProviders(
        pluginFilter: String?,
        stateRoot: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ctrlx/state/plugins", isDirectory: true)
    ) -> [(pluginID: String, providerID: String)] {
        let plugins: [ManagedAccountPlugin] = if let pluginFilter, let resolved = ManagedAccountPlugin(rawValue: pluginFilter) {
            [resolved]
        } else {
            ManagedAccountPlugin.allCases
        }
        var result: [(pluginID: String, providerID: String)] = []
        for item in plugins {
            let url = stateRoot.appendingPathComponent("\(item.pluginID)/settings.json")
            guard let data = try? Data(contentsOf: url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let providers = root["providers"] as? [[String: Any]] else {
                continue
            }
            for entry in providers {
                if (entry["storage_mode"] as? String) == VaultProviderStorageMode.vaultDataProtection.rawValue,
                   let id = entry["id"] as? String, !id.isEmpty {
                    result.append((pluginID: item.pluginID, providerID: id))
                }
            }
        }
        return result
    }

    static func formatSyncOutcome(_ result: VaultPolicySyncResult) -> (payload: [String: JSONValue], text: String) {
        let syncedItems: [JSONValue] = result.synced.map { entry in
            .object([
                "plugin_id": .string(entry.pluginID),
                "provider_id": .string(entry.providerID),
                "allowed_base_url": .string(entry.allowedBaseUrl),
                "auth_header": .string(entry.authHeader.rawValue),
                "access_policy": .string(entry.effectiveAccessPolicy.rawValue),
            ])
        }
        let unresolvedItems: [JSONValue] = result.unresolved.map { entry in
            let reason: String = if entry.bindingMismatch {
                "binding_mismatch"
            } else if entry.keychainRevisionUnreadable {
                "keychain_revision_unreadable"
            } else if entry.bindingUnverifiable {
                "binding_unverifiable"
            } else if entry.keychainPolicy == nil && entry.indexPolicy == nil {
                "missing_in_keychain_and_index"
            } else if entry.keychainPolicy == nil {
                "missing_in_keychain"
            } else {
                "missing_in_index"
            }
            return .object([
                "plugin_id": .string(entry.pluginID),
                "provider_id": .string(entry.providerID),
                "index_access_policy": entry.indexPolicy.map { .string($0.rawValue) } ?? .null,
                "keychain_access_policy": entry.keychainPolicy.map { .string($0.rawValue) } ?? .null,
                "reason": .string(reason),
            ])
        }
        var payload: [String: JSONValue] = [
            "synced": .bool(result.allResolved),
            "providers": .array(syncedItems),
        ]
        if !unresolvedItems.isEmpty {
            payload["unresolved"] = .array(unresolvedItems)
        }
        var lines = [
            "Synchronized \(result.synced.count) CtrlXVault metadata entr\(result.synced.count == 1 ? "y" : "ies") from Keychain.",
        ]
        if !result.unresolved.isEmpty {
            lines.append("Warning: \(result.unresolved.count) entr\(result.unresolved.count == 1 ? "y" : "ies") could not be reconciled automatically:")
            for item in result.unresolved {
                let detail: String = if item.bindingMismatch {
                    "Keychain credential is bound to a different Base URL or auth header (re-save via `ctrlx vault set` or Edit to re-bind)"
                } else if item.keychainRevisionUnreadable {
                    "Keychain revision could not be read non-interactively (unlock Mac or rewrite via `ctrlx vault set` / `ctrlx vault policy`)"
                } else if item.bindingUnverifiable {
                    "Keychain URL/auth binding could not be verified non-interactively (re-save via `ctrlx vault set` or Edit)"
                } else if let kc = item.keychainPolicy {
                    "missing in providers.json while Keychain holds \(kc.badgeTitle) (re-save via `ctrlx vault set` or `ctrlx vault policy`)"
                } else if item.indexPolicy != nil {
                    "missing in Keychain (re-enter key with `ctrlx vault set` or remove stale entry)"
                } else {
                    "missing in both Keychain and providers.json (re-enter key with `ctrlx vault set`)"
                }
                lines.append("  - \(item.pluginID)/\(item.providerID): \(detail)")
            }
        }
        return (payload, lines.joined(separator: "\n"))
    }

    func run() async throws {
        try rejectRemoteHost(options, command: "vault sync")
        if let plugin, ManagedAccountPlugin(rawValue: plugin) == nil {
            throw ValidationError(VaultError.unsupportedPlugin(plugin).localizedDescription)
        }
        do {
            let configured = Self.configuredVaultProviders(pluginFilter: plugin)
            let result = try await VaultHelperClient.liveValue.syncPolicies(plugin, provider, configured)
            let formatted = Self.formatSyncOutcome(result)
            let resp = JSONRPCResponse(id: UUID().uuidString, result: formatted.payload)
            if options.json {
                printResponse(resp, json: true)
            } else {
                print(formatted.text)
            }
            if !result.allResolved {
                throw ExitCode(1)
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

    static func formatListing(
        entries: [VaultProviderMetadata],
        livePolicies: [VaultPolicySyncEntry]?,
        configuredProviders: [(pluginID: String, providerID: String)] = [],
        verificationError: String? = nil
    ) -> (items: [JSONValue], textLines: [String], hasOutOfSync: Bool, isUnverified: Bool) {
        // R11: Never trap via `Dictionary(uniqueKeysWithValues:)` if malformed
        // live policy entries contain duplicates; preserve first & flag out-of-sync.
        var liveByID: [String: VaultPolicySyncEntry] = [:]
        var duplicateLiveIDs = Set<String>()
        for entry in livePolicies ?? [] {
            if liveByID[entry.id] != nil {
                duplicateLiveIDs.insert(entry.id)
            } else {
                liveByID[entry.id] = entry
            }
        }
        var items: [JSONValue] = []
        var textLines: [String] = []
        var hasOutOfSync = !duplicateLiveIDs.isEmpty
        var isUnverified = (livePolicies == nil) && (!entries.isEmpty || verificationError != nil)
        var seenIDs = Set<String>()

        for entry in entries {
            seenIDs.insert(entry.id)
            let live = liveByID[entry.id]
            if livePolicies == nil || live == nil {
                // R05: Never present unverified index policies as confirmed
                // Keychain enforcement (`touch_id`) when helper inspection fails.
                isUnverified = true
                items.append(.object([
                    "plugin_id": .string(entry.pluginID),
                    "provider_id": .string(entry.providerID),
                    "allowed_base_url": .string(entry.allowedBaseUrl),
                    "auth_header": .string(entry.authHeader.rawValue),
                    "access_policy": .string("unverified"),
                    "index_access_policy": .string(entry.effectiveAccessPolicy.rawValue),
                    "keychain_access_policy": .null,
                    "keychain_verified": .bool(false),
                ]))
                textLines.append("\(entry.pluginID)\t\(entry.providerID)\t\(entry.authHeader.rawValue)\tunverified(index=\(entry.effectiveAccessPolicy.rawValue))\t\(entry.allowedBaseUrl)")
                continue
            }
            let outOfSync = live?.isOutOfSync == true || duplicateLiveIDs.contains(entry.id)
            if outOfSync {
                hasOutOfSync = true
            }
            let reportedPolicy = live?.keychainPolicy?.rawValue ?? "missing"
            var obj: [String: JSONValue] = [
                "plugin_id": .string(entry.pluginID),
                "provider_id": .string(entry.providerID),
                "allowed_base_url": .string(entry.allowedBaseUrl),
                "auth_header": .string(entry.authHeader.rawValue),
                "access_policy": .string(reportedPolicy),
                "keychain_verified": .bool(true),
            ]
            if outOfSync {
                obj["index_access_policy"] = .string(entry.effectiveAccessPolicy.rawValue)
                obj["keychain_access_policy"] = live?.keychainPolicy.map { .string($0.rawValue) } ?? .null
                obj["index_out_of_sync"] = .bool(true)
                if live?.isRevisionOutOfSync == true {
                    obj["index_revision"] = entry.revision.map { .string($0) } ?? .null
                    obj["keychain_revision"] = live?.keychainRevision.map { .string($0) } ?? .null
                    if live?.keychainRevisionUnreadable == true {
                        obj["keychain_revision_unreadable"] = .bool(true)
                    }
                }
                if live?.bindingMismatch == true {
                    obj["binding_mismatch"] = .bool(true)
                }
                if live?.bindingUnverifiable == true {
                    obj["binding_unverifiable"] = .bool(true)
                }
            }
            items.append(.object(obj))

            let policyColumn: String = if outOfSync {
                if live?.bindingMismatch == true {
                    "out_of_sync(keychain=\(reportedPolicy),index=\(entry.effectiveAccessPolicy.rawValue),binding_mismatch)"
                } else if live?.bindingUnverifiable == true && live?.keychainRevisionUnreadable != true {
                    "out_of_sync(keychain=\(reportedPolicy),index=\(entry.effectiveAccessPolicy.rawValue),binding_unverifiable)"
                } else if live?.isRevisionOutOfSync == true && live?.keychainPolicy == entry.effectiveAccessPolicy {
                    "out_of_sync(keychain=\(reportedPolicy),index=\(entry.effectiveAccessPolicy.rawValue),\(live?.keychainRevisionUnreadable == true ? "revision_unreadable" : "revision_mismatch"))"
                } else {
                    "out_of_sync(keychain=\(reportedPolicy),index=\(entry.effectiveAccessPolicy.rawValue))"
                }
            } else {
                reportedPolicy
            }
            textLines.append("\(entry.pluginID)\t\(entry.providerID)\t\(entry.authHeader.rawValue)\t\(policyColumn)\t\(entry.allowedBaseUrl)")
        }

        // R05: Surface configured Vault providers missing from `providers.json`,
        // both when live inspection succeeded AND when inspection failed (`livePolicies == nil`).
        if let livePolicies {
            for live in livePolicies where !seenIDs.contains(live.id) && live.isOutOfSync {
                seenIDs.insert(live.id)
                hasOutOfSync = true
                let kc = live.keychainPolicy?.rawValue ?? "missing"
                items.append(.object([
                    "plugin_id": .string(live.pluginID),
                    "provider_id": .string(live.providerID),
                    "access_policy": .string(kc),
                    "index_access_policy": .null,
                    "keychain_access_policy": live.keychainPolicy.map { .string($0.rawValue) } ?? .null,
                    "index_out_of_sync": .bool(true),
                    "keychain_verified": .bool(true),
                ]))
                textLines.append("\(live.pluginID)\t\(live.providerID)\t-\tout_of_sync(keychain=\(kc),index=missing)\t-")
            }
        } else {
            for configured in configuredProviders {
                let key = "\(configured.pluginID).\(configured.providerID)"
                guard seenIDs.insert(key).inserted else { continue }
                hasOutOfSync = true
                isUnverified = true
                items.append(.object([
                    "plugin_id": .string(configured.pluginID),
                    "provider_id": .string(configured.providerID),
                    "access_policy": .string("unverified"),
                    "index_access_policy": .null,
                    "keychain_access_policy": .null,
                    "index_out_of_sync": .bool(true),
                    "keychain_verified": .bool(false),
                ]))
                textLines.append("\(configured.pluginID)\t\(configured.providerID)\t-\tunverified(keychain=unverified,index=missing)\t-")
            }
        }

        if hasOutOfSync {
            textLines.append("Warning: Vault metadata index is out of sync with Keychain; run `ctrlx vault sync` to reconcile.")
        }
        if isUnverified {
            let reasonSuffix = verificationError.map { " (\($0))" } ?? ""
            textLines.append("Warning: Could not verify Keychain policies against the Vault index\(reasonSuffix); displayed index policies are unverified.")
        }
        return (items, textLines, hasOutOfSync, isUnverified)
    }

    func run() async throws {
        try rejectRemoteHost(options, command: "vault ls")
        if let plugin, ManagedAccountPlugin(rawValue: plugin) == nil {
            throw ValidationError(VaultError.unsupportedPlugin(plugin).localizedDescription)
        }
        let entries = try VaultMetadataStore().list().filter { plugin == nil || $0.pluginID == plugin }
        let configured = VaultSyncCommand.configuredVaultProviders(pluginFilter: plugin)
        // R05: Non-prompting Keychain slot check; never swallow inspection
        // failures into silent `touch_id` promises.
        let livePolicies: [VaultPolicySyncEntry]?
        let verificationError: String?
        do {
            livePolicies = try await VaultHelperClient.liveValue.inspectPolicies(plugin, configured)
            verificationError = nil
        } catch {
            livePolicies = nil
            verificationError = error.localizedDescription
        }
        let formatted = Self.formatListing(
            entries: entries,
            livePolicies: livePolicies,
            configuredProviders: configured,
            verificationError: verificationError
        )
        var result: [String: JSONValue] = [
            "providers": .array(formatted.items),
            "keychain_verified": .bool(!formatted.isUnverified),
        ]
        if formatted.hasOutOfSync {
            result["index_out_of_sync"] = .bool(true)
        }
        if let verificationError {
            result["verification_error"] = .string(verificationError)
        }
        let resp = JSONRPCResponse(id: UUID().uuidString, result: result)
        if options.json {
            printResponse(resp, json: true)
        } else if formatted.items.isEmpty && formatted.textLines.isEmpty {
            print("No providers stored in CtrlXVault.")
        } else {
            if formatted.items.isEmpty {
                print("No providers listed in Vault index.")
            }
            for line in formatted.textLines {
                print(line)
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
    @Option(name: .long, help: "Only delete if the stored Vault revision still matches this token") var ifRevision: String?
    @OptionGroup var options: GlobalOptions

    static func executeRemove(
        plugin: String,
        provider: String,
        ifRevision: String?,
        removeSecret: @Sendable (String, String) async throws -> Void,
        removeSecretIfRevision: @Sendable (String, String, String) async throws -> Bool
    ) async throws {
        if let rawRevision = ifRevision {
            let trimmed = rawRevision.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ValidationError("Provide a non-empty value for --if-revision.")
            }
            let removed = try await removeSecretIfRevision(plugin, provider, trimmed)
            guard removed else {
                throw VaultError.revisionMismatch(
                    "Refusing to remove \(plugin)/\(provider): stored Vault revision no longer matches '\(trimmed)'. Inspect with `ctrlx vault ls` before retrying."
                )
            }
        } else {
            try await removeSecret(plugin, provider)
        }
    }

    func run() async throws {
        try rejectRemoteHost(options, command: "vault rm")
        guard ManagedAccountPlugin(rawValue: plugin) != nil else {
            throw ValidationError(VaultError.unsupportedPlugin(plugin).localizedDescription)
        }
        do {
            try await Self.executeRemove(
                plugin: plugin,
                provider: provider,
                ifRevision: ifRevision,
                removeSecret: VaultHelperClient.liveValue.removeSecret,
                removeSecretIfRevision: VaultHelperClient.liveValue.removeSecretIfRevision
            )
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
    @Option(name: .long, help: "Access policy for migrated providers: unattended (default) or touch-id") var policy: String?
    @Flag(name: .customLong("delete-legacy"), help: "Delete legacy login Keychain entry after confirmed Vault migration") var deleteLegacy = false
    @OptionGroup var options: GlobalOptions

    func run() async throws {
        try rejectRemoteHost(options, command: "vault migrate")
        let parsedPolicy: VaultAccessPolicy?
        if let policy {
            guard let resolvedPolicy = VaultAccessPolicy.fromCLIFlag(policy) else {
                throw ValidationError("Unsupported --policy '\(policy)'. Use unattended or touch-id.")
            }
            parsedPolicy = resolvedPolicy
        } else {
            parsedPolicy = nil
        }
        let plugins: [ManagedAccountPlugin]
        if let plugin {
            guard let resolved = ManagedAccountPlugin(rawValue: plugin) else {
                throw ValidationError(VaultError.unsupportedPlugin(plugin).localizedDescription)
            }
            plugins = [resolved]
        } else {
            plugins = ManagedAccountPlugin.allCases
        }

        let targetPolicy = parsedPolicy ?? .defaultForNewProvider
        let engine = VaultMigrationEngine(
            settingsURLForPlugin: { pluginID in
                FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".ctrlx/state/plugins/\(pluginID)/settings.json")
            },
            metadataForProvider: { pluginID, providerID in
                try VaultMetadataStore().metadataThrowing(pluginID: pluginID, providerID: providerID)
            },
            verifyVaultExists: { pluginID, providerID, url, auth, expectedRevision in
                try await VaultHelperClient.liveValue.existsWithRevisionAndPolicy(
                    pluginID,
                    providerID,
                    url,
                    auth,
                    expectedRevision,
                    targetPolicy
                )
            },
            verifyVaultExistsWithPolicy: { pluginID, providerID, url, auth, expectedRevision, expectedPolicy in
                try await VaultHelperClient.liveValue.existsWithRevisionAndPolicy(
                    pluginID,
                    providerID,
                    url,
                    auth,
                    expectedRevision,
                    expectedPolicy
                )
            },
            storeVaultSecret: { pluginID, providerID, url, auth, secret in
                try await VaultHelperClient.liveValue.setSecretWithPolicy(
                    pluginID,
                    providerID,
                    url,
                    auth,
                    secret,
                    targetPolicy,
                    true
                )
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
            targetPolicy: targetPolicy,
            explicitPolicyRequested: parsedPolicy != nil,
            checkpointFileURL: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".ctrlx/vault/.migrate-pending.json"),
            operationLockDirectoryURL: VaultMetadataStore().fileURL.deletingLastPathComponent(),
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
            print(Self.formatTextSummary(outcome, pluginFilter: plugin, policy: parsedPolicy, deleteLegacy: deleteLegacy))
        }
    }

    static func formatTextSummary(
        _ outcome: VaultMigrationEngine.Outcome,
        pluginFilter: String? = nil,
        policy: VaultAccessPolicy? = nil,
        deleteLegacy: Bool = false
    ) -> String {
        var lines = ["Migrated \(outcome.migrated.count) provider(s), skipped \(outcome.skipped.count)."]
        var retryablePending = 0
        var changedSkipped = 0
        var rollbackFailedCount = 0
        var rollbackFailedCommands: [String] = []
        var rollbackIndexStaleCount = 0
        var rollbackMetadataCleanupFailedCount = 0
        var rollbackMetadataCleanupCommands: [String] = []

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
            guard let obj = item.objectValue else { continue }
            let revisionGuardedRM: String? = if let p = obj["plugin_id"]?.stringValue,
                                                let id = obj["provider_id"]?.stringValue,
                                                let rev = obj["vault_rollback_revision"]?.stringValue,
                                                !p.isEmpty, !id.isEmpty, !rev.isEmpty {
                "ctrlx vault rm --plugin \(p) --provider \(id) --if-revision \(rev)"
            } else {
                nil
            }
            if obj["vault_rollback_metadata_cleanup_failed"]?.boolValue == true {
                rollbackMetadataCleanupFailedCount += 1
                if let cmd = revisionGuardedRM {
                    rollbackMetadataCleanupCommands.append(cmd)
                }
            } else if obj["vault_rollback_index_stale"]?.boolValue == true {
                rollbackIndexStaleCount += 1
            } else if obj["vault_rollback_failed"]?.boolValue == true {
                rollbackFailedCount += 1
                if let cmd = revisionGuardedRM {
                    rollbackFailedCommands.append(cmd)
                }
            }
            guard let reason = obj["reason"]?.stringValue else { continue }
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
            if let policy {
                retryParts.append("--policy \(policy.cliFlagValue)")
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
        if rollbackMetadataCleanupFailedCount > 0 {
            if rollbackMetadataCleanupCommands.count == rollbackMetadataCleanupFailedCount {
                let cmds = rollbackMetadataCleanupCommands.map { "`\($0)`" }.joined(separator: ", ")
                lines.append("Warning: \(rollbackMetadataCleanupFailedCount) provider(s) removed the rolled-back Keychain secret after a settings conflict, but cleaning up its companion Keychain metadata failed; run \(cmds) to complete revision-guarded cleanup without affecting newer credentials.")
            } else {
                lines.append("Warning: \(rollbackMetadataCleanupFailedCount) provider(s) removed the rolled-back Keychain secret after a settings conflict, but cleaning up its companion Keychain metadata failed; inspect with `ctrlx vault ls` before removing any stale entry.")
            }
        }
        if rollbackIndexStaleCount > 0 {
            lines.append("Warning: \(rollbackIndexStaleCount) provider(s) removed the rolled-back Keychain credential after a settings conflict, but updating providers.json failed; inspect with `ctrlx vault ls` and repair ~/.ctrlx/vault/providers.json to remove any stale index entry.")
        }
        if rollbackFailedCount > 0 {
            if rollbackFailedCommands.count == rollbackFailedCount {
                let cmds = rollbackFailedCommands.map { "`\($0)`" }.joined(separator: ", ")
                lines.append("Warning: \(rollbackFailedCount) provider(s) failed to roll back newly written CtrlXVault credentials after a settings conflict; inspect with `ctrlx vault ls` or remove with \(cmds) if unchanged.")
            } else {
                lines.append("Warning: \(rollbackFailedCount) provider(s) failed to roll back newly written CtrlXVault credentials after a settings conflict; inspect with `ctrlx vault ls` before removing any unwanted entry.")
            }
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
        /// Access policy written during this migration (`R03`). `nil` on legacy
        /// pre-policy checkpoints fails closed to `.touchID`.
        let accessPolicy: VaultAccessPolicy?

        var effectiveAccessPolicy: VaultAccessPolicy {
            accessPolicy ?? .touchID
        }

        init(
            pluginID: String,
            providerID: String,
            allowedBaseURL: String,
            authHeader: VaultAuthHeader,
            legacySecretSHA256: String,
            vaultRevision: String,
            accessPolicy: VaultAccessPolicy? = nil
        ) {
            self.pluginID = pluginID
            self.providerID = providerID
            self.allowedBaseURL = allowedBaseURL
            self.authHeader = authHeader
            self.legacySecretSHA256 = legacySecretSHA256
            self.vaultRevision = vaultRevision
            self.accessPolicy = accessPolicy
        }

        var key: String {
            "\(pluginID)/\(providerID)"
        }
    }

    let settingsURLForPlugin: @Sendable (String) -> URL
    let metadataForProvider: @Sendable (String, String) throws -> VaultProviderMetadata?
    let verifyVaultExists: @Sendable (String, String, String, VaultAuthHeader, String?) async throws -> Bool
    let verifyVaultExistsWithPolicy: (@Sendable (String, String, String, VaultAuthHeader, String?, VaultAccessPolicy?) async throws -> Bool)?
    let storeVaultSecret: @Sendable (String, String, String, VaultAuthHeader, String) async throws -> VaultProviderMetadata
    let removeVaultSecretIfRevision: @Sendable (String, String, String) async throws -> Bool
    let readLegacySecret: @Sendable (String) -> String?
    var readLegacySecretResult: (@Sendable (String) -> LegacyLoginKeychain.ReadResult)?
    let deleteLegacySecret: @Sendable (String) -> OSStatus
    let targetPolicy: VaultAccessPolicy
    let explicitPolicyRequested: Bool
    let checkpointFileURL: URL?
    let operationLockDirectoryURL: URL?
    let logProgress: @Sendable (String) -> Void

    init(
        settingsURLForPlugin: @escaping @Sendable (String) -> URL,
        metadataForProvider: @escaping @Sendable (String, String) throws -> VaultProviderMetadata?,
        verifyVaultExists: @escaping @Sendable (String, String, String, VaultAuthHeader, String?) async throws -> Bool,
        verifyVaultExistsWithPolicy: (@Sendable (String, String, String, VaultAuthHeader, String?, VaultAccessPolicy?) async throws -> Bool)? = nil,
        storeVaultSecret: @escaping @Sendable (String, String, String, VaultAuthHeader, String) async throws -> VaultProviderMetadata,
        removeVaultSecretIfRevision: @escaping @Sendable (String, String, String) async throws -> Bool = { _, _, _ in false },
        readLegacySecret: @escaping @Sendable (String) -> String?,
        readLegacySecretResult: (@Sendable (String) -> LegacyLoginKeychain.ReadResult)? = nil,
        deleteLegacySecret: @escaping @Sendable (String) -> OSStatus,
        targetPolicy: VaultAccessPolicy = .defaultForNewProvider,
        explicitPolicyRequested: Bool = false,
        checkpointFileURL: URL? = nil,
        operationLockDirectoryURL: URL? = nil,
        logProgress: @escaping @Sendable (String) -> Void
    ) {
        self.settingsURLForPlugin = settingsURLForPlugin
        self.metadataForProvider = metadataForProvider
        self.verifyVaultExists = verifyVaultExists
        self.verifyVaultExistsWithPolicy = verifyVaultExistsWithPolicy
        self.storeVaultSecret = storeVaultSecret
        self.removeVaultSecretIfRevision = removeVaultSecretIfRevision
        self.readLegacySecret = readLegacySecret
        self.readLegacySecretResult = readLegacySecretResult
        self.deleteLegacySecret = deleteLegacySecret
        self.targetPolicy = targetPolicy
        self.explicitPolicyRequested = explicitPolicyRequested
        self.checkpointFileURL = checkpointFileURL
        self.operationLockDirectoryURL = operationLockDirectoryURL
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
                    let checkpointPolicy: VaultAccessPolicy? = checkpoint?.effectiveAccessPolicy
                    // R03: Separate whether the checkpoint matches the actual
                    // Vault entry from whether the caller's `--policy` matches
                    // the checkpoint so a mistaken `--policy` retry never
                    // destroys a still-recoverable migration checkpoint.
                    let checkpointMatchesVaultBinding = checkpoint?.allowedBaseURL == normalized
                        && checkpoint?.authHeader == expectedAuth
                        && checkpointPolicy != nil
                        && existingMeta.effectiveAccessPolicy == checkpointPolicy
                    let requestedPolicyMatchesCheckpoint = !explicitPolicyRequested || checkpointPolicy == targetPolicy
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
                                } else if !metadataConsistent || !checkpointMatchesVaultBinding || !revisionMatches {
                                    removeCheckpoint(pluginID: item.pluginID, providerID: providerID)
                                    skipped.append(.object([
                                        "plugin_id": .string(item.pluginID),
                                        "provider_id": .string(providerID),
                                        "reason": .string("vault_binding_conflict"),
                                    ]))
                                    continue
                                } else if !requestedPolicyMatchesCheckpoint {
                                    // Preserve the still-valid checkpoint so retrying with the matching `--policy` succeeds (`R03`).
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
                                    // R03 / R06: Serialize final Vault verification + legacy Keychain
                                    // deletion under outer `operation.lock` so a concurrent Vault
                                    // replacement cannot slip between `exists` and `deleteLegacySecret`.
                                    switch await verifyAndDeleteLegacyAtomically(
                                        pluginID: item.pluginID,
                                        providerID: providerID,
                                        normalizedURL: normalized,
                                        authHeader: expectedAuth,
                                        expectedRevision: checkpoint.vaultRevision,
                                        expectedPolicy: checkpoint.effectiveAccessPolicy,
                                        account: account,
                                        expectedLegacySHA256: checkpoint.legacySecretSHA256
                                    ) {
                                    case let .confirmed(deleteOutcome):
                                        switch deleteOutcome {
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

                    guard metadataConsistent
                        && checkpointMatchesVaultBinding
                        && revisionMatches
                        && checkpointMatchesLegacy
                        && requestedPolicyMatchesCheckpoint,
                          let expectedLegacySHA = checkpoint?.legacySecretSHA256,
                          let expectedRev = checkpoint?.vaultRevision,
                          let expectedCheckpointPolicy = checkpoint?.effectiveAccessPolicy else {
                        if checkpoint != nil && (!revisionMatches || !metadataConsistent || !checkpointMatchesVaultBinding) {
                            // An independent `vault set` or `rm` superseded the
                            // interrupted migration — retire the stale checkpoint.
                            // Never retire when ONLY `requestedPolicyMatchesCheckpoint` failed (`R03`).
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
                        expectedRevision: expectedRev,
                        expectedPolicy: expectedCheckpointPolicy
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
                            accessPolicy: existingMeta.effectiveAccessPolicy,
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
                let writtenPolicy = committedMetadata.effectiveAccessPolicy
                if !writtenRevision.isEmpty {
                    saveCheckpoint(PendingMigrationEntry(
                        pluginID: item.pluginID,
                        providerID: providerID,
                        allowedBaseURL: normalized,
                        authHeader: expectedAuth,
                        legacySecretSHA256: legacyDigest,
                        vaultRevision: writtenRevision,
                        accessPolicy: writtenPolicy
                    ))
                }

                // Step 4: Re-read fresh settings AND verify the exact written
                // Vault revision & policy AFTER Touch ID (`R23`, `R36`, `R03`).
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
                        expectedRevision: writtenRevision,
                        expectedPolicy: writtenPolicy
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
                        accessPolicy: committedMetadata.effectiveAccessPolicy,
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
                    var rollbackIndexStale = false
                    var rollbackMetadataCleanupFailed = false
                    // Atomic compare-and-delete under `providers.lock` by exact
                    // `writtenRevision` (`R36`): never deletes a newer Vault
                    // write even if it targets the exact same URL & auth header.
                    if !writtenRevision.isEmpty {
                        do {
                            rolledBack = try await removeVaultSecretIfRevision(item.pluginID, providerID, writtenRevision)
                        } catch let error as VaultError where error.isCompanionMetadataCleanupPartialCommit {
                            // R04 / R08: Keychain secret was deleted, but companion metadata
                            // deletion failed before `providers.json` was updated; idempotent
                            // `ctrlx vault rm` cleans up both remaining records.
                            rollbackMetadataCleanupFailed = true
                        } catch VaultError.partialCommit {
                            // R08: Keychain secret was already deleted; only providers.json rename failed.
                            rollbackIndexStale = true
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
                    if rollbackMetadataCleanupFailed {
                        skippedEntry["vault_rollback_metadata_cleanup_failed"] = .bool(true)
                        if !writtenRevision.isEmpty {
                            skippedEntry["vault_rollback_revision"] = .string(writtenRevision)
                        }
                    } else if rollbackIndexStale {
                        skippedEntry["vault_rollback_index_stale"] = .bool(true)
                    } else if rollbackFailed {
                        skippedEntry["vault_rollback_failed"] = .bool(true)
                        if !writtenRevision.isEmpty {
                            skippedEntry["vault_rollback_revision"] = .string(writtenRevision)
                        }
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
        expectedRevision: String,
        expectedPolicy: VaultAccessPolicy? = nil
    ) async -> RevisionVerification {
        guard !expectedRevision.isEmpty else { return .mismatch }
        let meta: VaultProviderMetadata?
        do {
            meta = try metadataForProvider(pluginID, providerID)
        } catch {
            return .verificationFailed(error.localizedDescription)
        }
        let policyMatches = expectedPolicy == nil || meta?.effectiveAccessPolicy == expectedPolicy
        guard let meta,
              meta.revision == expectedRevision,
              let boundURL = try? VaultLaunchSpec.normalizedBaseURLString(meta.allowedBaseUrl),
              boundURL == normalizedURL,
              meta.authHeader == authHeader,
              policyMatches else {
            return .mismatch
        }
        do {
            let exists: Bool = if let verifyVaultExistsWithPolicy {
                try await verifyVaultExistsWithPolicy(pluginID, providerID, normalizedURL, authHeader, expectedRevision, expectedPolicy)
            } else {
                try await verifyVaultExists(pluginID, providerID, normalizedURL, authHeader, expectedRevision)
            }
            return exists ? .confirmed : .mismatch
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
        accessPolicy: VaultAccessPolicy,
        account: String,
        deleteLegacy: Bool,
        expectedLegacySHA256: String,
        repairedSettings: Bool
    ) async -> [String: JSONValue] {
        var entry: [String: JSONValue] = [
            "plugin_id": .string(pluginID),
            "provider_id": .string(providerID),
            "allowed_base_url": .string(normalizedURL),
            "access_policy": .string(accessPolicy.rawValue),
        ]
        if repairedSettings {
            entry["repaired_settings"] = .bool(true)
        }
        guard deleteLegacy else {
            removeCheckpoint(pluginID: pluginID, providerID: providerID)
            entry["deleted_legacy"] = .bool(false)
            return entry
        }

        // R03 / R06: Serialize final Vault verification + legacy Keychain
        // deletion under outer `operation.lock` so a concurrent Vault
        // replacement cannot slip between `exists` and `deleteLegacySecret`.
        switch await verifyAndDeleteLegacyAtomically(
            pluginID: pluginID,
            providerID: providerID,
            normalizedURL: normalizedURL,
            authHeader: authHeader,
            expectedRevision: expectedRevision,
            expectedPolicy: accessPolicy,
            account: account,
            expectedLegacySHA256: expectedLegacySHA256
        ) {
        case let .confirmed(deleteOutcome):
            switch deleteOutcome {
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

    private enum VerifiedLegacyDeleteResult: Equatable {
        case confirmed(LegacyDeleteOutcome)
        case mismatch
        case verificationFailed(String)
    }

    private func verifyAndDeleteLegacyAtomically(
        pluginID: String,
        providerID: String,
        normalizedURL: String,
        authHeader: VaultAuthHeader,
        expectedRevision: String,
        expectedPolicy: VaultAccessPolicy?,
        account: String,
        expectedLegacySHA256: String
    ) async -> VerifiedLegacyDeleteResult {
        let executeBody: () async -> VerifiedLegacyDeleteResult = {
            switch await verifyCommittedRevision(
                pluginID: pluginID,
                providerID: providerID,
                normalizedURL: normalizedURL,
                authHeader: authHeader,
                expectedRevision: expectedRevision,
                expectedPolicy: expectedPolicy
            ) {
            case .confirmed:
                return .confirmed(maybeDeleteLegacy(
                    account: account,
                    deleteLegacy: true,
                    expectedLegacySHA256: expectedLegacySHA256
                ))
            case .mismatch:
                return .mismatch
            case let .verificationFailed(message):
                return .verificationFailed(message)
            }
        }
        guard let lockDir = operationLockDirectoryURL ?? checkpointFileURL?.deletingLastPathComponent() else {
            return await executeBody()
        }
        do {
            return try await VaultMetadataStore.withOperationLock(in: lockDir) {
                await executeBody()
            }
        } catch {
            return .verificationFailed(error.localizedDescription)
        }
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
