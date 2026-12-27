import CtrlxVaultProtocol
import Darwin
import Foundation

/// Persists non-secret metadata (`plugin_id`, `provider_id`, `allowed_base_url`,
/// `auth_header`, `updated_at`) in `~/.ctrlx/vault/providers.json` (`0600`) so
/// the GUI and `ctrlx vault ls` can inspect Vault bindings without unlocking
/// Data Protection Keychain. Never stores API keys.
public struct VaultMetadataStore: Sendable {
    public struct StoreDocument: Codable, Sendable, Equatable {
        public var version: Int
        public var providers: [VaultProviderMetadata]

        public init(version: Int = 1, providers: [VaultProviderMetadata] = []) {
            self.version = version
            self.providers = providers
        }
    }

    public let fileURL: URL

    public init(ctrlxRootDirectory: URL? = nil) {
        let root = (ctrlxRootDirectory ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ctrlx", isDirectory: true))
            .standardizedFileURL
        self.fileURL = root.appendingPathComponent("vault/providers.json")
    }

    public func list() throws -> [VaultProviderMetadata] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let providers = try decoder.decode(StoreDocument.self, from: data).providers
        // R11: Reject duplicate `(plugin_id, provider_id)` records at the single
        // index-read boundary so malformed indexes fail with a clear diagnostic
        // instead of crashing callers or silently shadowing entries.
        var seen = Set<String>()
        for entry in providers {
            guard seen.insert(entry.id).inserted else {
                throw VaultError.processFailure(
                    "Vault metadata index \(fileURL.path) contains duplicate entries for \(entry.pluginID)/\(entry.providerID). Repair \(fileURL.path) and retry."
                )
            }
        }
        return providers
    }

    public func metadata(pluginID: String, providerID: String) -> VaultProviderMetadata? {
        (try? list())?.first(where: { $0.pluginID == pluginID && $0.providerID == providerID })
    }

    /// Throwing variant of `metadata(pluginID:providerID:)` so migration and
    /// helper verification can distinguish a confirmed absent entry (`nil`)
    /// from an unreadable or corrupt `providers.json` index (`R23`).
    public func metadataThrowing(pluginID: String, providerID: String) throws -> VaultProviderMetadata? {
        try list().first(where: { $0.pluginID == pluginID && $0.providerID == providerID })
    }

    public func upsert(_ entry: VaultProviderMetadata) throws {
        try withOperationLockSync {
            try withFileLock {
                var entries = try list()
                if let idx = entries.firstIndex(where: { $0.pluginID == entry.pluginID && $0.providerID == entry.providerID }) {
                    entries[idx] = entry
                } else {
                    entries.append(entry)
                }
                entries.sort { ($0.pluginID, $0.providerID) < ($1.pluginID, $1.providerID) }
                try writeUnlocked(entries)
            }
        }
    }

    public func remove(pluginID: String, providerID: String) throws {
        try withOperationLockSync {
            try withFileLock {
                var entries = try list()
                entries.removeAll { $0.pluginID == pluginID && $0.providerID == providerID }
                try writeUnlocked(entries)
            }
        }
    }

    /// Atomically validates and stages the metadata index update BEFORE mutating
    /// Keychain so corrupt `providers.json` or an unwritable vault directory
    /// fails cleanly without overwriting an existing Vault secret. Always mints
    /// a fresh unique `revision` token for this write.
    ///
    /// When `ifAbsent` is `true` (used by `ctrlx vault migrate`), verifies
    /// under `providers.lock` BEFORE touching Keychain that no entry exists yet
    /// in either `providers.json` or Keychain; throws `VaultError.entryAlreadyExists`
    /// if an independent `vault set` committed first (`R36`).
    ///
    /// When `record.accessPolicy == nil` and `defaultNewPolicyWhenUnset != nil`,
    /// resolves the policy under `providers.lock` strictly from Keychain:
    /// existing Keychain entries preserve their current policy (never silently
    /// downgraded), while brand-new entries adopt `defaultNewPolicyWhenUnset`.
    @discardableResult
    public func storeSecretAtomically(
        record: VaultProviderSecretRecord,
        reason: String,
        keychain: VaultKeychainClient,
        updatedAt: Date = Date(),
        revision: String = UUID().uuidString,
        ifAbsent: Bool = false,
        expectedRevision: VaultRevisionExpectation? = nil,
        expectedKeychainRevision: VaultRevisionExpectation? = nil,
        expectedCurrentPolicy: VaultCurrentPolicyExpectation = .any,
        defaultNewPolicyWhenUnset: VaultAccessPolicy? = nil,
        beforeCommit: (@Sendable () throws -> Void)? = nil
    ) async throws -> VaultProviderMetadata {
        let opFD = try await Self.acquireLockFileAsync(
            in: fileURL.deletingLastPathComponent(),
            fileName: "operation.lock",
            label: "Vault operation"
        )
        defer {
            _ = flock(opFD, LOCK_UN)
            close(opFD)
        }
        let fd = try await acquireFileLockAsync()
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }

        // Pre-validate index decodability and uniqueness BEFORE probing or mutating Keychain.
        let currentEntries = try list()
        let existingIndexEntry = currentEntries.first(where: { $0.pluginID == record.pluginID && $0.providerID == record.providerID })
        let effectiveIndexExpectation: VaultRevisionExpectation = expectedRevision ?? (ifAbsent ? .absent : .any)
        let effectiveKeychainExpectation: VaultRevisionExpectation
        if let expectedKeychainRevision {
            effectiveKeychainExpectation = expectedKeychainRevision
        } else {
            switch effectiveIndexExpectation {
            case .absent:
                if case .exact = expectedCurrentPolicy {
                    effectiveKeychainExpectation = .any
                } else {
                    effectiveKeychainExpectation = .absent
                }
            default:
                effectiveKeychainExpectation = effectiveIndexExpectation
            }
        }

        switch effectiveIndexExpectation {
        case .any:
            break
        case .absent:
            if existingIndexEntry != nil {
                if case .exact = expectedCurrentPolicy {
                    throw VaultError.revisionMismatch(
                        "CtrlXVault credential for \(record.pluginID)/\(record.providerID) was modified concurrently. Reload and retry."
                    )
                }
                throw VaultError.entryAlreadyExists(
                    "Refusing conditional Vault create for \(record.pluginID)/\(record.providerID): an entry already exists."
                )
            }
        case .legacyWithoutRevision:
            guard let existingIndexEntry, existingIndexEntry.revision == nil else {
                throw VaultError.revisionMismatch(
                    "CtrlXVault credential for \(record.pluginID)/\(record.providerID) was modified concurrently. Reload and retry."
                )
            }
        case let .exact(expectedRev):
            guard existingIndexEntry?.revision == expectedRev else {
                throw VaultError.revisionMismatch(
                    "CtrlXVault credential for \(record.pluginID)/\(record.providerID) was modified concurrently. Reload and retry."
                )
            }
        }

        let needsKeychainPolicyProbe = expectedCurrentPolicy != .any
            || effectiveKeychainExpectation == .absent
            || (record.accessPolicy == nil && defaultNewPolicyWhenUnset != nil)
        let currentKeychainPolicy: VaultAccessPolicy? = if needsKeychainPolicyProbe {
            try keychain.resolvedStoredPolicyThrowing(pluginID: record.pluginID, providerID: record.providerID)
        } else {
            nil
        }

        // R02 / R06: Verify live Keychain slot state under `providers.lock` so
        // stale GUI forms are rejected even if a concurrent CLI policy upgrade
        // hit an index `partialCommit` (Keychain upgraded, revision unchanged)
        // or restored a previously missing index entry.
        switch expectedCurrentPolicy {
        case .any:
            if effectiveKeychainExpectation == .absent, currentKeychainPolicy != nil {
                throw VaultError.entryAlreadyExists(
                    "Refusing conditional Vault create for \(record.pluginID)/\(record.providerID): a Keychain entry already exists."
                )
            }
        case .absent:
            if currentKeychainPolicy != nil {
                if case .absent = effectiveIndexExpectation {
                    throw VaultError.entryAlreadyExists(
                        "Refusing conditional Vault create for \(record.pluginID)/\(record.providerID): a Keychain entry already exists."
                    )
                }
                throw VaultError.revisionMismatch(
                    "CtrlXVault Keychain state for \(record.pluginID)/\(record.providerID) changed concurrently. Reload and retry."
                )
            }
        case let .exact(expectedPolicy):
            guard currentKeychainPolicy == expectedPolicy else {
                throw VaultError.revisionMismatch(
                    "CtrlXVault Keychain policy for \(record.pluginID)/\(record.providerID) changed concurrently. Reload and retry."
                )
            }
        }

        // Pre-check Keychain write revision non-interactively; fail fast on
        // confirmed mismatch, and defer `.unreadable` to authenticated `storeChecked`
        // (never treating `.unreadable` as `.legacyNoRevision`).
        if effectiveKeychainExpectation != .any {
            let revState = try keychain.storedRevisionStateThrowing(record.pluginID, record.providerID)
            try Self.precheckKeychainRevisionState(
                revState,
                expected: effectiveKeychainExpectation,
                indexExpectation: effectiveIndexExpectation,
                allowMissingOnExact: false,
                pluginID: record.pluginID,
                providerID: record.providerID
            )
        }

        let resolvedPolicy: VaultAccessPolicy
        if let explicit = record.accessPolicy {
            resolvedPolicy = explicit
        } else if let defaultNewPolicy = defaultNewPolicyWhenUnset {
            resolvedPolicy = currentKeychainPolicy ?? defaultNewPolicy
        } else {
            resolvedPolicy = record.effectiveAccessPolicy
        }

        let recordToStore = VaultProviderSecretRecord(
            version: record.version,
            pluginID: record.pluginID,
            providerID: record.providerID,
            allowedBaseUrl: record.allowedBaseUrl,
            authHeader: record.authHeader,
            secret: record.secret,
            accessPolicy: resolvedPolicy,
            revision: revision
        )
        let metadata = VaultProviderMetadata(
            pluginID: record.pluginID,
            providerID: record.providerID,
            allowedBaseUrl: record.allowedBaseUrl,
            authHeader: record.authHeader,
            updatedAt: updatedAt,
            revision: revision,
            accessPolicy: resolvedPolicy
        )

        var nextEntries = currentEntries
        if let idx = nextEntries.firstIndex(where: { $0.pluginID == metadata.pluginID && $0.providerID == metadata.providerID }) {
            nextEntries[idx] = metadata
        } else {
            nextEntries.append(metadata)
        }
        nextEntries.sort { ($0.pluginID, $0.providerID) < ($1.pluginID, $1.providerID) }

        let stagedURL = try stageWriteUnlocked(nextEntries)
        var committed = false
        defer {
            if !committed {
                _ = unlink(stagedURL.path)
            }
        }

        if effectiveKeychainExpectation != .any {
            try await keychain.storeChecked(recordToStore, effectiveKeychainExpectation, reason)
        } else {
            try await keychain.store(recordToStore, reason)
        }

        do {
            try beforeCommit?()
            guard Darwin.rename(stagedURL.path, fileURL.path) == 0 else {
                throw VaultError.processFailure(String(cString: strerror(errno)))
            }
            committed = true
        } catch {
            throw VaultError.partialCommit(
                "Keychain was already modified to store \(record.pluginID)/\(record.providerID), but committing \(fileURL.path) failed: \(error.localizedDescription). Repair the Vault metadata file and retry."
            )
        }
        return metadata
    }

    /// Switches a stored Vault credential's access policy under `providers.lock`
    /// using Keychain as the sole runtime authority:
    /// - Pre-validates `providers.json` decodability, optional CAS expectations
    ///   (`expectedRevision`, `expectedBaseURL`, `expectedAuthHeader`, `R06`),
    ///   directory writability, and Keychain item existence BEFORE prompting
    ///   Touch ID or mutating Keychain.
    /// - Mutates Keychain via `keychain.updatePolicyChecked` (writes destination
    ///   slot before removing source slot; plaintext never leaves Keychain layer).
    /// - Rebuilds the index entry from Keychain's authoritative binding and
    ///   commits atomically with a fresh `revision`.
    @discardableResult
    public func updatePolicyAtomically(
        pluginID: String,
        providerID: String,
        newPolicy: VaultAccessPolicy,
        reason: String,
        keychain: VaultKeychainClient,
        expectedRevision: String? = nil,
        revisionExpectation: VaultRevisionExpectation? = nil,
        expectedKeychainRevision: VaultRevisionExpectation? = nil,
        expectedCurrentPolicy: VaultCurrentPolicyExpectation = .any,
        expectedBaseURL: String? = nil,
        expectedAuthHeader: VaultAuthHeader? = nil,
        updatedAt: Date = Date(),
        revision: String = UUID().uuidString,
        beforeCommit: (@Sendable () throws -> Void)? = nil
    ) async throws -> VaultProviderMetadata {
        let opFD = try await Self.acquireLockFileAsync(
            in: fileURL.deletingLastPathComponent(),
            fileName: "operation.lock",
            label: "Vault operation"
        )
        defer {
            _ = flock(opFD, LOCK_UN)
            close(opFD)
        }
        let fd = try await acquireFileLockAsync()
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }

        // Pre-validate index decodability and Keychain presence BEFORE prompting.
        let currentEntries = try list()
        let existingIndexEntry = currentEntries.first(where: { $0.pluginID == pluginID && $0.providerID == providerID })
        let effectiveIndexExpectation: VaultRevisionExpectation = revisionExpectation
            ?? expectedRevision.map { .exact($0) }
            ?? .any
        let effectiveKeychainExpectation: VaultRevisionExpectation
        if let expectedKeychainRevision {
            effectiveKeychainExpectation = expectedKeychainRevision
        } else {
            effectiveKeychainExpectation = (effectiveIndexExpectation == .absent) ? .any : effectiveIndexExpectation
        }

        switch effectiveIndexExpectation {
        case .any:
            break
        case .absent:
            guard existingIndexEntry == nil else {
                throw VaultError.revisionMismatch(
                    "CtrlXVault credential for \(pluginID)/\(providerID) was modified concurrently. Reload and retry."
                )
            }
        case .legacyWithoutRevision:
            guard let existingIndexEntry, existingIndexEntry.revision == nil else {
                throw VaultError.revisionMismatch(
                    "CtrlXVault credential for \(pluginID)/\(providerID) was modified concurrently. Reload and retry."
                )
            }
        case let .exact(expectedRev):
            guard existingIndexEntry?.revision == expectedRev else {
                throw VaultError.revisionMismatch(
                    "CtrlXVault credential for \(pluginID)/\(providerID) was modified concurrently. Reload and retry."
                )
            }
        }
        if let expectedBaseURL {
            let normalizedExpected = try VaultLaunchSpec.normalizedBaseURLString(expectedBaseURL)
            if let existingIndexEntry {
                let normalizedIndexed = (try? VaultLaunchSpec.normalizedBaseURLString(existingIndexEntry.allowedBaseUrl))
                    ?? existingIndexEntry.allowedBaseUrl
                guard normalizedIndexed == normalizedExpected else {
                    throw VaultError.revisionMismatch(
                        "CtrlXVault credential URL for \(pluginID)/\(providerID) changed to \(normalizedIndexed). Reload and retry."
                    )
                }
            }
        }
        if let expectedAuthHeader, let existingIndexEntry, existingIndexEntry.authHeader != expectedAuthHeader {
            throw VaultError.revisionMismatch(
                "CtrlXVault credential auth header for \(pluginID)/\(providerID) changed. Reload and retry."
            )
        }

        let liveKeychainPolicy = try keychain.resolvedStoredPolicyThrowing(pluginID: pluginID, providerID: providerID)
        switch expectedCurrentPolicy {
        case .any:
            break
        case .absent:
            guard liveKeychainPolicy == nil else {
                throw VaultError.revisionMismatch(
                    "CtrlXVault Keychain state for \(pluginID)/\(providerID) changed concurrently. Reload and retry."
                )
            }
        case let .exact(expectedPolicy):
            guard liveKeychainPolicy == expectedPolicy else {
                throw VaultError.revisionMismatch(
                    "CtrlXVault Keychain policy for \(pluginID)/\(providerID) changed concurrently. Reload and retry."
                )
            }
        }
        guard liveKeychainPolicy != nil else {
            throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
        }
        if effectiveKeychainExpectation != .any {
            let revState = try keychain.storedRevisionStateThrowing(pluginID, providerID)
            try Self.precheckKeychainRevisionState(
                revState,
                expected: effectiveKeychainExpectation,
                indexExpectation: effectiveIndexExpectation,
                allowMissingOnExact: false,
                pluginID: pluginID,
                providerID: providerID
            )
        }
        // Pre-verify directory writability before mutating Keychain so read-only
        // vault directories fail cleanly without triggering Keychain changes.
        let probeURL = try stageWriteUnlocked(currentEntries)
        _ = unlink(probeURL.path)

        let binding = try await keychain.updatePolicyChecked(
            pluginID,
            providerID,
            newPolicy,
            expectedBaseURL,
            expectedAuthHeader,
            effectiveKeychainExpectation,
            revision,
            reason
        )
        let metadata = VaultProviderMetadata(
            pluginID: pluginID,
            providerID: providerID,
            allowedBaseUrl: binding.allowedBaseUrl,
            authHeader: binding.authHeader,
            updatedAt: updatedAt,
            revision: revision,
            accessPolicy: binding.accessPolicy
        )

        var nextEntries = currentEntries
        if let idx = nextEntries.firstIndex(where: { $0.pluginID == pluginID && $0.providerID == providerID }) {
            nextEntries[idx] = metadata
        } else {
            nextEntries.append(metadata)
        }
        nextEntries.sort { ($0.pluginID, $0.providerID) < ($1.pluginID, $1.providerID) }

        do {
            let stagedURL = try stageWriteUnlocked(nextEntries)
            var committed = false
            defer {
                if !committed {
                    _ = unlink(stagedURL.path)
                }
            }
            try beforeCommit?()
            guard Darwin.rename(stagedURL.path, fileURL.path) == 0 else {
                throw VaultError.processFailure(String(cString: strerror(errno)))
            }
            committed = true
        } catch {
            throw VaultError.partialCommit(
                "Keychain was already updated to policy '\(newPolicy.rawValue)' for \(pluginID)/\(providerID), but committing \(fileURL.path) failed: \(error.localizedDescription). Run `ctrlx vault sync` or retry after repairing the Vault directory."
            )
        }
        return metadata
    }

    private static func evaluateBindingConsistency(
        entry: VaultProviderMetadata,
        bindingState: VaultStoredBindingState,
        revisionDrifted: Bool
    ) -> (mismatch: Bool, unverifiable: Bool) {
        let normalizedIndexURL = try? VaultLaunchSpec.normalizedBaseURLString(entry.allowedBaseUrl)
        switch bindingState {
        case let .binding(liveBinding):
            guard
                let normalizedIndexURL,
                let normalizedLiveURL = try? VaultLaunchSpec.normalizedBaseURLString(liveBinding.allowedBaseUrl),
                normalizedLiveURL == normalizedIndexURL,
                liveBinding.authHeader == entry.authHeader else {
                return (mismatch: true, unverifiable: false)
            }
            return (mismatch: false, unverifiable: false)
        case .legacyNoBinding:
            // Pre-upgrade `.touchID` entries written before `kSecAttrLabel` existed:
            // keep healthy unchanged entries green, but fail closed whenever
            // revision drifted so sync never adopts a new revision without proving
            // URL/auth-header still match (`R05`).
            return (mismatch: false, unverifiable: revisionDrifted)
        case .unreadable,
             .itemNotFound:
            return (mismatch: false, unverifiable: true)
        }
    }

    /// Non-prompting comparison of `providers.json` entries (plus optional
    /// settings-configured `vault_data_protection` providers) against the
    /// authoritative Keychain slots (`R05`), checking access policy, write
    /// revision, AND non-secret URL/auth-header binding. Never reads secret
    /// plaintext.
    public func inspectPolicies(
        keychain: VaultKeychainClient,
        pluginID: String? = nil,
        additionalProviders: [(pluginID: String, providerID: String)] = []
    ) throws -> [VaultPolicySyncEntry] {
        try withFileLock {
            let entries = try list().filter { pluginID == nil || $0.pluginID == pluginID }
            var seen = Set<String>()
            var results: [VaultPolicySyncEntry] = []
            for entry in entries {
                seen.insert(entry.id)
                let livePolicy = try keychain.resolvedStoredPolicyThrowing(
                    pluginID: entry.pluginID,
                    providerID: entry.providerID
                )
                let revState = try keychain.storedRevisionStateThrowing(entry.pluginID, entry.providerID)
                let kcRev: String? = if case let .revision(rev) = revState { rev } else { nil }
                let kcRevUnreadable = revState.isUnreadableOrPending
                let kcPendingRev = revState.pendingTargetRevision
                let bindingMismatch: Bool
                let bindingUnverifiable: Bool
                if livePolicy != nil {
                    let bindingState = try keychain.storedBindingStateThrowing(entry.pluginID, entry.providerID)
                    let revisionDrifted = (kcRev != nil && entry.revision != kcRev) || kcPendingRev != nil
                    let bindingCheck = Self.evaluateBindingConsistency(
                        entry: entry,
                        bindingState: bindingState,
                        revisionDrifted: revisionDrifted
                    )
                    bindingMismatch = bindingCheck.mismatch
                    bindingUnverifiable = bindingCheck.unverifiable
                } else {
                    bindingMismatch = false
                    bindingUnverifiable = false
                }
                results.append(VaultPolicySyncEntry(
                    pluginID: entry.pluginID,
                    providerID: entry.providerID,
                    indexPolicy: entry.effectiveAccessPolicy,
                    keychainPolicy: livePolicy,
                    indexRevision: entry.revision,
                    keychainRevision: kcRev,
                    keychainRevisionUnreadable: kcRevUnreadable,
                    keychainPendingRevision: kcPendingRev,
                    bindingMismatch: bindingMismatch,
                    bindingUnverifiable: bindingUnverifiable
                ))
            }
            for extra in additionalProviders {
                if let pluginID, extra.pluginID != pluginID { continue }
                let key = "\(extra.pluginID).\(extra.providerID)"
                guard seen.insert(key).inserted else { continue }
                let livePolicy = try keychain.resolvedStoredPolicyThrowing(
                    pluginID: extra.pluginID,
                    providerID: extra.providerID
                )
                let revState = try keychain.storedRevisionStateThrowing(extra.pluginID, extra.providerID)
                let kcRev: String? = if case let .revision(rev) = revState { rev } else { nil }
                let kcRevUnreadable = revState.isUnreadableOrPending
                let kcPendingRev = revState.pendingTargetRevision
                results.append(VaultPolicySyncEntry(
                    pluginID: extra.pluginID,
                    providerID: extra.providerID,
                    indexPolicy: nil,
                    keychainPolicy: livePolicy,
                    indexRevision: nil,
                    keychainRevision: kcRev,
                    keychainRevisionUnreadable: kcRevUnreadable,
                    keychainPendingRevision: kcPendingRev
                ))
            }
            return results
        }
    }

    /// Non-prompting index recovery (`R05`): reconciles `providers.json`
    /// `access_policy` fields from Keychain's authoritative slots under
    /// `providers.lock` without touching Keychain or reading secret plaintext.
    /// Entries missing from Keychain or missing from `providers.json` are
    /// reported in `unresolved` rather than falsely counted as synced.
    @discardableResult
    public func syncPoliciesFromKeychain(
        keychain: VaultKeychainClient,
        pluginID: String? = nil,
        providerID: String? = nil,
        additionalProviders: [(pluginID: String, providerID: String)] = [],
        updatedAt: Date = Date()
    ) throws -> VaultPolicySyncResult {
        try withOperationLockSync {
            try withFileLock {
            var entries = try list()
            var changed = false
            var synced: [VaultProviderMetadata] = []
            var unresolved: [VaultPolicySyncEntry] = []
            var indexedKeys = Set<String>()

            for idx in entries.indices {
                let entry = entries[idx]
                indexedKeys.insert(entry.id)
                if let pluginID, entry.pluginID != pluginID { continue }
                if let providerID, entry.providerID != providerID { continue }
                guard let livePolicy = try keychain.resolvedStoredPolicyThrowing(
                    pluginID: entry.pluginID,
                    providerID: entry.providerID
                ) else {
                    unresolved.append(VaultPolicySyncEntry(
                        pluginID: entry.pluginID,
                        providerID: entry.providerID,
                        indexPolicy: entry.effectiveAccessPolicy,
                        keychainPolicy: nil
                    ))
                    continue
                }
                let revState = try keychain.storedRevisionStateThrowing(entry.pluginID, entry.providerID)
                let bindingState = try keychain.storedBindingStateThrowing(entry.pluginID, entry.providerID)
                if revState.isUnreadableOrPending {
                    let bindingCheck = Self.evaluateBindingConsistency(
                        entry: entry,
                        bindingState: bindingState,
                        revisionDrifted: true
                    )
                    unresolved.append(VaultPolicySyncEntry(
                        pluginID: entry.pluginID,
                        providerID: entry.providerID,
                        indexPolicy: entry.effectiveAccessPolicy,
                        keychainPolicy: livePolicy,
                        indexRevision: entry.revision,
                        keychainRevision: nil,
                        keychainRevisionUnreadable: true,
                        keychainPendingRevision: revState.pendingTargetRevision,
                        bindingMismatch: bindingCheck.mismatch,
                        bindingUnverifiable: bindingCheck.unverifiable
                    ))
                    continue
                }
                let liveRevision: String? = if case let .revision(rev) = revState { rev } else { nil }
                let revisionDrifted = (liveRevision != nil && entry.revision != liveRevision)
                // R05: Confirm Keychain's actual `(allowedBaseUrl, authHeader)` matches
                // `providers.json` BEFORE updating revision or reporting synced, so a
                // URL/auth-header re-bind `partialCommit` can never falsely clear out-of-sync.
                let bindingCheck = Self.evaluateBindingConsistency(
                    entry: entry,
                    bindingState: bindingState,
                    revisionDrifted: revisionDrifted
                )
                if bindingCheck.mismatch || bindingCheck.unverifiable {
                    unresolved.append(VaultPolicySyncEntry(
                        pluginID: entry.pluginID,
                        providerID: entry.providerID,
                        indexPolicy: entry.effectiveAccessPolicy,
                        keychainPolicy: livePolicy,
                        indexRevision: entry.revision,
                        keychainRevision: liveRevision,
                        keychainRevisionUnreadable: false,
                        bindingMismatch: bindingCheck.mismatch,
                        bindingUnverifiable: bindingCheck.unverifiable
                    ))
                    continue
                }
                if entry.effectiveAccessPolicy != livePolicy || revisionDrifted {
                    let updated = VaultProviderMetadata(
                        pluginID: entry.pluginID,
                        providerID: entry.providerID,
                        allowedBaseUrl: entry.allowedBaseUrl,
                        authHeader: entry.authHeader,
                        updatedAt: updatedAt,
                        revision: liveRevision ?? entry.revision ?? UUID().uuidString,
                        accessPolicy: livePolicy
                    )
                    entries[idx] = updated
                    synced.append(updated)
                    changed = true
                } else {
                    synced.append(entry)
                }
            }

            var seenExtra = Set<String>()
            var probeTargets = additionalProviders
            if let pluginID, let providerID, !providerID.isEmpty {
                probeTargets.append((pluginID: pluginID, providerID: providerID))
            }
            // R05: Process explicitly configured / targeted providers FIRST so
            // cross-plugin `--provider <id>` sync never drops a configured
            // missing entry due to an earlier orphan sweep marking `seenExtra`.
            for extra in probeTargets {
                if let pluginID, extra.pluginID != pluginID { continue }
                if let providerID, extra.providerID != providerID { continue }
                let key = "\(extra.pluginID).\(extra.providerID)"
                guard !indexedKeys.contains(key), seenExtra.insert(key).inserted else { continue }
                let livePolicy = try keychain.resolvedStoredPolicyThrowing(
                    pluginID: extra.pluginID,
                    providerID: extra.providerID
                )
                unresolved.append(VaultPolicySyncEntry(
                    pluginID: extra.pluginID,
                    providerID: extra.providerID,
                    indexPolicy: nil,
                    keychainPolicy: livePolicy
                ))
            }
            // Then sweep remaining unconfigured plugins for orphaned Keychain
            // credentials when `--provider` was given without `--plugin`.
            if pluginID == nil, let providerID, !providerID.isEmpty {
                for plugin in ManagedAccountPlugin.allCases {
                    let key = "\(plugin.pluginID).\(providerID)"
                    guard !indexedKeys.contains(key), seenExtra.insert(key).inserted else { continue }
                    if let livePolicy = try keychain.resolvedStoredPolicyThrowing(
                        pluginID: plugin.pluginID,
                        providerID: providerID
                    ) {
                        unresolved.append(VaultPolicySyncEntry(
                            pluginID: plugin.pluginID,
                            providerID: providerID,
                            indexPolicy: nil,
                            keychainPolicy: livePolicy
                        ))
                    }
                }
            }

            if pluginID == nil, let providerID, !providerID.isEmpty, synced.isEmpty, unresolved.isEmpty {
                throw VaultError.notFound("No CtrlXVault credential or index entry found for provider '\(providerID)'.")
            }

            if changed {
                try writeUnlocked(entries)
            }
            return VaultPolicySyncResult(synced: synced, unresolved: unresolved)
            }
        }
    }

    /// Atomically validates and stages the metadata index removal BEFORE deleting
    /// from Keychain so corrupt `providers.json` or an unwritable vault directory
    /// fails cleanly without deleting an existing Vault secret.
    ///
    /// When `expectedRevision` is provided, verifies under `providers.lock`
    /// BEFORE touching Keychain that the stored entry's `revision` still matches
    /// (atomic compare-and-delete); throws `VaultError.revisionMismatch` without
    /// modifying Keychain or metadata if another write superseded it.
    public func removeSecretAtomically(
        pluginID: String,
        providerID: String,
        reason: String,
        keychain: VaultKeychainClient,
        expectedRevision: String? = nil,
        beforeCommit: (@Sendable () throws -> Void)? = nil
    ) async throws {
        try await commitWithKeychain(
            operationLabel: "remove \(pluginID)/\(providerID)",
            mutateMetadata: { entries in
                if let expectedRevision {
                    guard
                        let existing = entries.first(where: { $0.pluginID == pluginID && $0.providerID == providerID }),
                        existing.revision == expectedRevision else {
                        throw VaultError.revisionMismatch(
                            "Refusing conditional Vault delete for \(pluginID)/\(providerID): stored revision no longer matches '\(expectedRevision)'."
                        )
                    }
                    let revState = try keychain.storedRevisionStateThrowing(pluginID, providerID)
                    try Self.precheckKeychainRevisionState(
                        revState,
                        expected: .exact(expectedRevision),
                        indexExpectation: .exact(expectedRevision),
                        allowMissingOnExact: true,
                        pluginID: pluginID,
                        providerID: providerID
                    )
                }
                return entries.filter { !($0.pluginID == pluginID && $0.providerID == providerID) }
            },
            mutateKeychain: {
                if let expectedRevision {
                    try await keychain.deleteChecked(pluginID, providerID, .exact(expectedRevision), reason)
                } else {
                    try await keychain.delete(pluginID, providerID, reason)
                }
            },
            beforeCommit: beforeCommit
        )
    }

    private static func precheckKeychainRevisionState(
        _ state: VaultStoredRevisionState,
        expected: VaultRevisionExpectation,
        indexExpectation: VaultRevisionExpectation,
        allowMissingOnExact: Bool,
        pluginID: String,
        providerID: String
    ) throws {
        switch expected {
        case .any:
            return
        case .absent:
            switch state {
            case .itemNotFound:
                return
            case .legacyNoRevision,
                 .revision,
                 .pending,
                 .unreadable:
                if case .absent = indexExpectation {
                    throw VaultError.entryAlreadyExists(
                        "Refusing conditional Vault create for \(pluginID)/\(providerID): a Keychain entry already exists."
                    )
                }
                throw VaultError.revisionMismatch(
                    "CtrlXVault Keychain state for \(pluginID)/\(providerID) changed concurrently. Reload and retry."
                )
            }
        case .legacyWithoutRevision:
            switch state {
            case .legacyNoRevision:
                return
            case .pending,
                 .unreadable:
                // Defer to authenticated Keychain read (never assume legacy).
                return
            case .itemNotFound,
                 .revision:
                throw VaultError.revisionMismatch(
                    "CtrlXVault Keychain revision for \(pluginID)/\(providerID) was modified concurrently. Reload and retry."
                )
            }
        case let .exact(expectedRev):
            switch state {
            case let .revision(kcRev):
                guard kcRev == expectedRev else {
                    throw VaultError.revisionMismatch(
                        "CtrlXVault Keychain revision for \(pluginID)/\(providerID) was modified concurrently. Reload and retry."
                    )
                }
            case .legacyNoRevision:
                return
            case let .pending(targetRev, priorRev):
                // R05 / R06: Allow authorized recovery when the pending dual-write
                // matches the opened form's expectation; defer final verification
                // to the authenticated Keychain secret read.
                if let targetRev, targetRev != expectedRev, priorRev != expectedRev {
                    throw VaultError.revisionMismatch(
                        "CtrlXVault Keychain revision for \(pluginID)/\(providerID) was modified concurrently. Reload and retry."
                    )
                }
                return
            case .unreadable:
                // Defer to authenticated Keychain read (never assume legacy).
                return
            case .itemNotFound:
                if allowMissingOnExact {
                    return
                }
                throw VaultError.revisionMismatch(
                    "CtrlXVault Keychain item for \(pluginID)/\(providerID) was removed concurrently. Reload and retry."
                )
            }
        }
    }

    private func commitWithKeychain(
        operationLabel: String,
        mutateMetadata: ([VaultProviderMetadata]) throws -> [VaultProviderMetadata],
        mutateKeychain: () async throws -> Void,
        beforeCommit: (@Sendable () throws -> Void)?
    ) async throws {
        // Strict two-level lock order (`R03` / `R06`):
        // outer `operation.lock` -> inner `providers.lock`.
        // Writers acquire both; `VaultExistsEvaluator` / `inspectPolicies`
        // acquire only inner `providers.lock`; `VaultMigrationEngine` acquires
        // only outer `operation.lock` around `exists + maybeDeleteLegacy`.
        let opFD = try await Self.acquireLockFileAsync(
            in: fileURL.deletingLastPathComponent(),
            fileName: "operation.lock",
            label: "Vault operation"
        )
        defer {
            _ = flock(opFD, LOCK_UN)
            close(opFD)
        }
        let fd = try await acquireFileLockAsync()
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }

        // Pre-validate index decodability and stage the new index bytes in the
        // same directory BEFORE touching Keychain or prompting Touch ID.
        let currentEntries = try list()
        let nextEntries = try mutateMetadata(currentEntries)
        let stagedURL = try stageWriteUnlocked(nextEntries)
        var committed = false
        defer {
            if !committed {
                _ = unlink(stagedURL.path)
            }
        }

        try await mutateKeychain()

        do {
            try beforeCommit?()
            guard Darwin.rename(stagedURL.path, fileURL.path) == 0 else {
                throw VaultError.processFailure(String(cString: strerror(errno)))
            }
            committed = true
        } catch {
            throw VaultError.partialCommit(
                "Keychain was already modified to \(operationLabel), but committing \(fileURL.path) failed: \(error.localizedDescription). Repair the Vault metadata file and retry."
            )
        }
    }

    private static func acquireLockFile(in directory: URL, fileName: String, label: String) throws -> Int32 {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockURL = directory.appendingPathComponent(fileName)
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw VaultError.processFailure("Failed to open \(label) lock: \(String(cString: strerror(errno)))")
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            let code = errno
            close(fd)
            throw VaultError.processFailure("Failed to lock \(label): \(String(cString: strerror(code)))")
        }
        return fd
    }

    private static func acquireLockFileAsync(in directory: URL, fileName: String, label: String) async throws -> Int32 {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockURL = directory.appendingPathComponent(fileName)
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw VaultError.processFailure("Failed to open \(label) lock: \(String(cString: strerror(errno)))")
        }
        do {
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                if code == EINTR { continue }
                if code == EWOULDBLOCK {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .milliseconds(5))
                    continue
                }
                throw VaultError.processFailure("Failed to lock \(label): \(String(cString: strerror(code)))")
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private func acquireFileLock() throws -> Int32 {
        try Self.acquireLockFile(
            in: fileURL.deletingLastPathComponent(),
            fileName: "providers.lock",
            label: "Vault metadata"
        )
    }

    private func acquireFileLockAsync() async throws -> Int32 {
        try await Self.acquireLockFileAsync(
            in: fileURL.deletingLastPathComponent(),
            fileName: "providers.lock",
            label: "Vault metadata"
        )
    }

    private func withOperationLockSync<T>(_ body: () throws -> T) throws -> T {
        let fd = try Self.acquireLockFile(
            in: fileURL.deletingLastPathComponent(),
            fileName: "operation.lock",
            label: "Vault operation"
        )
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        return try body()
    }

    /// Acquires the outer `operation.lock` for `vaultDirectory` so cross-process
    /// migration verification + legacy Keychain deletion (`R03` / `R06`)
    /// serializes cleanly against all `VaultMetadataStore` writers without
    /// deadlocking inner `providers.lock` readers (`exists`, `inspectPolicies`).
    public static func withOperationLock<T>(
        in vaultDirectory: URL,
        _ body: () async throws -> T
    ) async throws -> T {
        let fd = try await acquireLockFileAsync(
            in: vaultDirectory,
            fileName: "operation.lock",
            label: "Vault operation"
        )
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        return try await body()
    }

    internal func withFileLock<T>(_ body: () throws -> T) throws -> T {
        let fd = try acquireFileLock()
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        return try body()
    }

    private func stageWriteUnlocked(_ entries: [VaultProviderMetadata]) throws -> URL {
        let parent = fileURL.deletingLastPathComponent()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(StoreDocument(providers: entries))
        let tempURL = parent.appendingPathComponent("providers.json.tmp.\(UUID().uuidString)")
        let fd = open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else {
            throw VaultError.processFailure("Failed to stage Vault metadata file: \(String(cString: strerror(errno)))")
        }
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let n = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw VaultError.processFailure("Failed to write staged Vault metadata: \(String(cString: strerror(errno)))")
                    }
                    written += n
                }
            }
            if fsync(fd) != 0 {
                throw VaultError.processFailure("Failed to sync staged Vault metadata: \(String(cString: strerror(errno)))")
            }
            _ = fchmod(fd, 0o600)
            close(fd)
            return tempURL
        } catch {
            close(fd)
            _ = unlink(tempURL.path)
            throw error
        }
    }

    private func writeUnlocked(_ entries: [VaultProviderMetadata]) throws {
        let stagedURL = try stageWriteUnlocked(entries)
        guard Darwin.rename(stagedURL.path, fileURL.path) == 0 else {
            let code = errno
            _ = unlink(stagedURL.path)
            throw VaultError.processFailure("Failed to commit Vault metadata: \(String(cString: strerror(code)))")
        }
    }
}

/// Non-prompting evaluation result of `CtrlXVault exists` (`R03` / `R06`).
public struct VaultExistsEvaluation: Sendable, Equatable {
    public let accessPolicy: VaultAccessPolicy?
    public let exists: Bool
    public let metadataMatches: Bool
    /// `true` when index/policy checks matched but Keychain's non-secret
    /// revision or binding attributes were transiently unreadable
    /// (`errSecInteractionNotAllowed`), so callers treat this as retryable
    /// verification failure rather than retiring valid migration checkpoints (`R03` / `R06`).
    public let revisionUnreadable: Bool

    public init(
        accessPolicy: VaultAccessPolicy?,
        exists: Bool,
        metadataMatches: Bool,
        revisionUnreadable: Bool = false
    ) {
        self.accessPolicy = accessPolicy
        self.exists = exists
        self.metadataMatches = metadataMatches
        self.revisionUnreadable = revisionUnreadable
    }

    /// Evaluates match outcome using the same retryable-error semantics as
    /// `VaultHelperClient.runExistsCheck`: throws when Keychain attributes were
    /// transiently unreadable instead of collapsing them to `false` (`.mismatch`).
    public func requireVerifiedMatch(pluginID: String, providerID: String) throws -> Bool {
        if revisionUnreadable {
            throw VaultError.processFailure(
                "CtrlXVault could not read Keychain revision non-interactively for \(pluginID)/\(providerID); unlock Mac and retry."
            )
        }
        return exists && metadataMatches
    }
}

/// Shared non-prompting evaluator for `CtrlXVault exists` so migration resume
/// paths verify `providers.json`, Keychain's stored write revision, AND
/// Keychain's non-secret URL/auth-header binding (`R03` / `R05` / `R06`),
/// preventing legacy secret deletion after a same-policy key replacement or
/// URL re-bind `partialCommit`, while distinguishing transient attribute
/// unreadability as retryable instead of permanent mismatch.
public enum VaultExistsEvaluator {
    public static func evaluate(
        pluginID: String,
        providerID: String,
        expectedURL: String,
        expectedAuth: VaultAuthHeader,
        expectedRevision: String?,
        expectedPolicy: VaultAccessPolicy?,
        keychain: VaultKeychainClient,
        metadataStore: VaultMetadataStore
    ) throws -> VaultExistsEvaluation {
        let capability = keychain.capabilityStatus()
        if case let .unavailable(reason) = capability {
            throw VaultError.unavailable(reason)
        }
        let normalizedExpected = try VaultLaunchSpec.normalizedBaseURLString(expectedURL)
        // R03 / R06: Serialize `exists` evaluation on `providers.lock` with all
        // `VaultMetadataStore` writers (`storeSecretAtomically`, `updatePolicyAtomically`,
        // `removeSecretAtomically`, `syncPoliciesFromKeychain`) and re-verify
        // Keychain revision after reading `providers.json` so a concurrent
        // same-policy rotation + `beforeCommit` failure can never produce a
        // torn confirmation of the old revision.
        return try metadataStore.withFileLock {
            let storedPolicy = try keychain.resolvedStoredPolicyThrowing(pluginID: pluginID, providerID: providerID)
            let keychainExists = storedPolicy != nil
            let policyMatches = expectedPolicy == nil || storedPolicy == expectedPolicy
            let revisionState = try keychain.storedRevisionStateThrowing(pluginID, providerID)
            let bindingState = try keychain.storedBindingStateThrowing(pluginID, providerID)

            let metadataMatches: Bool
            let revisionUnreadable: Bool
            if let meta = try metadataStore.metadataThrowing(pluginID: pluginID, providerID: providerID),
               let normalizedBound = try? VaultLaunchSpec.normalizedBaseURLString(meta.allowedBaseUrl) {
                let revisionStateAfter = try keychain.storedRevisionStateThrowing(pluginID, providerID)
                if revisionStateAfter != revisionState {
                    return VaultExistsEvaluation(
                        accessPolicy: storedPolicy,
                        exists: keychainExists,
                        metadataMatches: false,
                        revisionUnreadable: revisionStateAfter.isUnreadableOrPending
                    )
                }
                let indexRevisionMatches = expectedRevision == nil || (meta.revision != nil && meta.revision == expectedRevision)
                let keychainRevisionMatches: Bool
                let confirmedRevisionMismatch: Bool
                if let expectedRevision {
                    switch revisionState {
                    case let .revision(kcRev):
                        keychainRevisionMatches = (kcRev == expectedRevision)
                        confirmedRevisionMismatch = !keychainRevisionMatches
                    case .legacyNoRevision:
                        keychainRevisionMatches = true
                        confirmedRevisionMismatch = false
                    case .itemNotFound:
                        keychainRevisionMatches = false
                        confirmedRevisionMismatch = true
                    case .pending,
                         .unreadable:
                        keychainRevisionMatches = false
                        confirmedRevisionMismatch = false
                    }
                } else {
                    switch revisionState {
                    case let .revision(kcRev):
                        keychainRevisionMatches = (meta.revision == kcRev)
                        confirmedRevisionMismatch = !keychainRevisionMatches
                    case .legacyNoRevision:
                        keychainRevisionMatches = true
                        confirmedRevisionMismatch = false
                    case .itemNotFound:
                        keychainRevisionMatches = !keychainExists
                        confirmedRevisionMismatch = keychainExists
                    case .pending,
                         .unreadable:
                        keychainRevisionMatches = false
                        confirmedRevisionMismatch = false
                    }
                }

                let keychainBindingMatches: Bool
                let confirmedBindingMismatch: Bool
                let bindingUnreadable: Bool
                switch bindingState {
                case let .binding(kcBinding):
                    if let normalizedKCBound = try? VaultLaunchSpec.normalizedBaseURLString(kcBinding.allowedBaseUrl) {
                        keychainBindingMatches = (normalizedKCBound == normalizedExpected && kcBinding.authHeader == expectedAuth)
                    } else {
                        keychainBindingMatches = false
                    }
                    confirmedBindingMismatch = !keychainBindingMatches
                    bindingUnreadable = false
                case .legacyNoBinding:
                    keychainBindingMatches = true
                    confirmedBindingMismatch = false
                    bindingUnreadable = false
                case .itemNotFound:
                    keychainBindingMatches = !keychainExists
                    confirmedBindingMismatch = keychainExists
                    bindingUnreadable = false
                case .unreadable:
                    keychainBindingMatches = false
                    confirmedBindingMismatch = false
                    bindingUnreadable = true
                }

                let indexMatchesKeychainPolicy = storedPolicy == nil || meta.effectiveAccessPolicy == storedPolicy
                let indexChecksMatch = normalizedBound == normalizedExpected
                    && meta.authHeader == expectedAuth
                    && indexRevisionMatches
                    && policyMatches
                    && indexMatchesKeychainPolicy
                metadataMatches = indexChecksMatch
                    && keychainRevisionMatches
                    && keychainBindingMatches
                revisionUnreadable = keychainExists
                    && indexChecksMatch
                    && !confirmedRevisionMismatch
                    && !confirmedBindingMismatch
                    && (revisionState.isUnreadableOrPending || bindingUnreadable)
            } else {
                metadataMatches = false
                revisionUnreadable = false
            }
            return VaultExistsEvaluation(
                accessPolicy: storedPolicy,
                exists: keychainExists,
                metadataMatches: metadataMatches,
                revisionUnreadable: revisionUnreadable
            )
        }
    }
}
