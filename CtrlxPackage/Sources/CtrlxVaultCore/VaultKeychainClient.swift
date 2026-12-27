import CtrlxVaultProtocol
import Darwin
import Dependencies
import DependenciesMacros
import Foundation
import LocalAuthentication
import Security

/// Encapsulates macOS Data Protection Keychain operations for `CtrlXVault.app`
/// using two collision-free immutable-ACL account slots:
/// - `.touchID`: `WhenUnlockedThisDeviceOnly` + `.userPresence`
/// - `.unattended`: `AfterFirstUnlockThisDeviceOnly` (no `.userPresence` on launch)
///
/// All mutating operations (`store`, `updatePolicy`, `delete`) always require
/// explicit local device owner authentication regardless of slot policy.
@DependencyClient
public struct VaultKeychainClient: Sendable {
    public var capabilityStatus: @Sendable () -> VaultCapabilityStatus = {
        .unavailable(reason: .missingProvisioningProfile)
    }

    public var store: @Sendable (_ record: VaultProviderSecretRecord, _ promptReason: String) async throws -> Void
    /// CAS-protected store (`R02` / `R06`) that verifies the encrypted Keychain
    /// record's `revision` after local owner authentication BEFORE overwriting.
    public var storeChecked: @Sendable (
        _ record: VaultProviderSecretRecord,
        _ expectedKeychainRevision: VaultRevisionExpectation,
        _ promptReason: String
    ) async throws -> Void = { _, _, _ in
        throw VaultError.unavailable(.missingProvisioningProfile)
    }
    public var load: @Sendable (_ pluginID: String, _ providerID: String, _ promptReason: String) async throws -> VaultProviderSecretRecord
    public var delete: @Sendable (_ pluginID: String, _ providerID: String, _ promptReason: String) async throws -> Void
    /// CAS-protected delete (`R02` / `R06`) that verifies the encrypted Keychain
    /// record's `revision` after local owner authentication BEFORE deleting.
    public var deleteChecked: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ expectedKeychainRevision: VaultRevisionExpectation,
        _ promptReason: String
    ) async throws -> Void = { _, _, _, _ in
        throw VaultError.unavailable(.missingProvisioningProfile)
    }
    public var exists: @Sendable (_ pluginID: String, _ providerID: String) -> Bool = { _, _ in false }
    /// Throwing non-prompting existence check that distinguishes confirmed
    /// absence (`errSecItemNotFound` -> `false`) from transient Keychain
    /// unavailability (`errSecNotAvailable` -> throws `VaultError`, `R23`).
    public var existsThrowing: @Sendable (_ pluginID: String, _ providerID: String) throws -> Bool = { _, _ in false }
    /// Non-prompting authoritative Keychain slot probe. Always fails closed to
    /// `.touchID` if both slots exist simultaneously.
    public var storedPolicyThrowing: @Sendable (_ pluginID: String, _ providerID: String) throws -> VaultAccessPolicy? = { _, _ in nil }
    /// Non-prompting read of the Keychain slot's write `revision` state
    /// (`kSecAttrComment`) distinguishing `.legacyNoRevision` from `.unreadable`
    /// (`errSecInteractionNotAllowed`) so stale mutations never bypass CAS (`R02` / `R06`).
    public var storedRevisionStateThrowing: @Sendable (_ pluginID: String, _ providerID: String) throws -> VaultStoredRevisionState = { _, _ in .itemNotFound }
    /// Non-prompting read of Keychain's non-secret binding identity
    /// (`allowedBaseUrl` + `authHeader` stored in `kSecAttrLabel`, with
    /// non-interactive fallback for pre-upgrade `.unattended` items) so index
    /// sync and `exists` verification detect URL/auth-header drift after a
    /// `partialCommit` without prompting Touch ID (`R05`).
    public var storedBindingStateThrowing: @Sendable (_ pluginID: String, _ providerID: String) throws -> VaultStoredBindingState = { _, _ in .itemNotFound }
    /// Switches policy between `.touchID` and `.unattended` without deleting
    /// the original Keychain item before the destination slot is committed.
    /// Returns only non-secret binding fields so plaintext never leaves the
    /// Keychain layer.
    public var updatePolicy: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ newPolicy: VaultAccessPolicy,
        _ promptReason: String
    ) async throws -> VaultStoredBinding = { _, _, _, _ in
        throw VaultError.unavailable(.missingProvisioningProfile)
    }
    /// CAS-protected variant of `updatePolicy` (`R02` / `R06`) that verifies
    /// Keychain's actual `allowedBaseUrl`, `authHeader`, and `revision` match
    /// expected values BEFORE writing the destination slot with `newRevision`.
    public var updatePolicyChecked: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ newPolicy: VaultAccessPolicy,
        _ expectedBaseURL: String?,
        _ expectedAuthHeader: VaultAuthHeader?,
        _ expectedRevision: VaultRevisionExpectation?,
        _ newRevision: String?,
        _ promptReason: String
    ) async throws -> VaultStoredBinding = { _, _, _, _, _, _, _, _ in
        throw VaultError.unavailable(.missingProvisioningProfile)
    }
    /// Non-interactive probe of an `.unattended` Keychain slot used by
    /// `CtrlXVault preflight` to verify readability (after first unlock) and
    /// Keychain-authoritative URL binding without returning secret plaintext.
    public var preflightUnattendedBinding: @Sendable (
        _ pluginID: String,
        _ providerID: String
    ) throws -> VaultStoredBinding = { _, _ in
        throw VaultError.unavailable(.missingProvisioningProfile)
    }

    /// Fail-closed policy lookup: if a partial test double overrides only
    /// `existsThrowing` and leaves `storedPolicyThrowing` unset, treats any
    /// existing item as `.touchID`.
    public func resolvedStoredPolicyThrowing(pluginID: String, providerID: String) throws -> VaultAccessPolicy? {
        if let policy = try storedPolicyThrowing(pluginID, providerID) {
            return policy
        }
        if try existsThrowing(pluginID, providerID) {
            return .touchID
        }
        return nil
    }
    /// Convenience accessor returning the readable revision string (or `nil` when absent/legacy/unreadable).
    public func storedRevisionThrowing(_ pluginID: String, _ providerID: String) throws -> String? {
        if case let .revision(rev) = try storedRevisionStateThrowing(pluginID, providerID) {
            return rev
        }
        return nil
    }
}

public extension VaultKeychainClient {
    init(
        capabilityStatus: @escaping @Sendable () -> VaultCapabilityStatus,
        store: @escaping @Sendable (_ record: VaultProviderSecretRecord, _ promptReason: String) async throws -> Void,
        load: @escaping @Sendable (_ pluginID: String, _ providerID: String, _ promptReason: String) async throws -> VaultProviderSecretRecord,
        delete: @escaping @Sendable (_ pluginID: String, _ providerID: String, _ promptReason: String) async throws -> Void,
        exists: @escaping @Sendable (_ pluginID: String, _ providerID: String) -> Bool,
        existsThrowing: @escaping @Sendable (_ pluginID: String, _ providerID: String) throws -> Bool
    ) {
        self.init(
            capabilityStatus: capabilityStatus,
            store: store,
            storeChecked: { record, expectedRevision, reason in
                guard expectedRevision == .any else {
                    throw VaultError.unavailable(.missingProvisioningProfile)
                }
                try await store(record, reason)
            },
            load: load,
            delete: delete,
            deleteChecked: { pluginID, providerID, expectedRevision, reason in
                guard expectedRevision == .any else {
                    throw VaultError.unavailable(.missingProvisioningProfile)
                }
                try await delete(pluginID, providerID, reason)
            },
            exists: exists,
            existsThrowing: existsThrowing,
            storedPolicyThrowing: { pluginID, providerID in
                try existsThrowing(pluginID, providerID) ? .touchID : nil
            },
            storedRevisionStateThrowing: { pluginID, providerID in
                try existsThrowing(pluginID, providerID) ? .unreadable : .itemNotFound
            },
            storedBindingStateThrowing: { pluginID, providerID in
                try existsThrowing(pluginID, providerID) ? .legacyNoBinding : .itemNotFound
            },
            updatePolicy: { _, _, _, _ in
                throw VaultError.unavailable(.missingProvisioningProfile)
            },
            updatePolicyChecked: { _, _, _, _, _, _, _, _ in
                throw VaultError.unavailable(.missingProvisioningProfile)
            },
            preflightUnattendedBinding: { _, _ in
                throw VaultError.unavailable(.missingProvisioningProfile)
            }
        )
    }

    static func inMemory(
        capability: VaultCapabilityStatus = .available(accessGroup: "TESTTEAM.com.gravtice.ctrlx.vault", teamID: "TESTTEAM"),
        requirePresenceResult: Result<Void, VaultError> = .success(()),
        onPresenceCheck: (@Sendable () -> Void)? = nil
    ) -> VaultKeychainClient {
        let backing = InMemoryVaultStore(
            capability: capability,
            presenceResult: requirePresenceResult,
            onPresenceCheck: onPresenceCheck
        )
        return VaultKeychainClient(
            capabilityStatus: { backing.capability },
            store: { record, _ in
                try await backing.store(record, expectedRevision: .any)
            },
            storeChecked: { record, expectedRevision, _ in
                try await backing.store(record, expectedRevision: expectedRevision)
            },
            load: { pluginID, providerID, _ in
                try await backing.load(pluginID: pluginID, providerID: providerID)
            },
            delete: { pluginID, providerID, _ in
                try await backing.delete(pluginID: pluginID, providerID: providerID, expectedRevision: .any)
            },
            deleteChecked: { pluginID, providerID, expectedRevision, _ in
                try await backing.delete(pluginID: pluginID, providerID: providerID, expectedRevision: expectedRevision)
            },
            exists: { pluginID, providerID in
                backing.existsSync(pluginID: pluginID, providerID: providerID)
            },
            existsThrowing: { pluginID, providerID in
                try backing.existsThrowingSync(pluginID: pluginID, providerID: providerID)
            },
            storedPolicyThrowing: { pluginID, providerID in
                try backing.storedPolicyThrowingSync(pluginID: pluginID, providerID: providerID)
            },
            storedRevisionStateThrowing: { pluginID, providerID in
                try backing.storedRevisionStateThrowingSync(pluginID: pluginID, providerID: providerID)
            },
            storedBindingStateThrowing: { pluginID, providerID in
                try backing.storedBindingStateThrowingSync(pluginID: pluginID, providerID: providerID)
            },
            updatePolicy: { pluginID, providerID, newPolicy, _ in
                try await backing.updatePolicy(
                    pluginID: pluginID,
                    providerID: providerID,
                    newPolicy: newPolicy,
                    expectedBaseURL: nil,
                    expectedAuthHeader: nil,
                    expectedRevision: nil,
                    newRevision: nil
                )
            },
            updatePolicyChecked: { pluginID, providerID, newPolicy, expectedBaseURL, expectedAuthHeader, expectedRevision, newRevision, _ in
                try await backing.updatePolicy(
                    pluginID: pluginID,
                    providerID: providerID,
                    newPolicy: newPolicy,
                    expectedBaseURL: expectedBaseURL,
                    expectedAuthHeader: expectedAuthHeader,
                    expectedRevision: expectedRevision,
                    newRevision: newRevision
                )
            },
            preflightUnattendedBinding: { pluginID, providerID in
                try backing.preflightUnattendedBindingSync(pluginID: pluginID, providerID: providerID)
            }
        )
    }
}

private final class InMemoryVaultStore: @unchecked Sendable {
    let capability: VaultCapabilityStatus
    private let presenceResult: Result<Void, VaultError>
    private let onPresenceCheck: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var touchIDRecords: [String: VaultProviderSecretRecord] = [:]
    private var unattendedRecords: [String: VaultProviderSecretRecord] = [:]

    init(
        capability: VaultCapabilityStatus,
        presenceResult: Result<Void, VaultError>,
        onPresenceCheck: (@Sendable () -> Void)? = nil
    ) {
        self.capability = capability
        self.presenceResult = presenceResult
        self.onPresenceCheck = onPresenceCheck
    }

    private func slotKey(_ pluginID: String, _ providerID: String) -> String {
        VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID)
    }

    private func requireAvailable() throws {
        guard case .available = capability else {
            if case let .unavailable(reason) = capability {
                throw VaultError.unavailable(reason)
            }
            throw VaultError.unavailable(.missingProvisioningProfile)
        }
    }

    private func requirePresence() throws {
        onPresenceCheck?()
        try presenceResult.get()
    }

    func store(_ record: VaultProviderSecretRecord, expectedRevision: VaultRevisionExpectation) async throws {
        try requireAvailable()
        try requirePresence()
        let normalizedURL = try VaultLaunchSpec.normalizedBaseURLString(record.allowedBaseUrl)
        let policy = record.effectiveAccessPolicy
        let normalized = VaultProviderSecretRecord(
            version: record.version,
            pluginID: record.pluginID,
            providerID: record.providerID,
            allowedBaseUrl: normalizedURL,
            authHeader: record.authHeader,
            secret: record.secret,
            accessPolicy: policy,
            revision: record.revision
        )
        let key = slotKey(record.pluginID, record.providerID)
        try lock.withLock {
            let existing = touchIDRecords[key] ?? unattendedRecords[key]
            try LiveVaultKeychain.verifyStoredRecordRevision(
                existing,
                expectedRevision: expectedRevision,
                allowMissingOnExact: false,
                pluginID: record.pluginID,
                providerID: record.providerID
            )
            switch policy {
            case .touchID:
                touchIDRecords[key] = normalized
                unattendedRecords.removeValue(forKey: key)
            case .unattended:
                unattendedRecords[key] = normalized
                touchIDRecords.removeValue(forKey: key)
            }
        }
    }

    func updatePolicy(
        pluginID: String,
        providerID: String,
        newPolicy: VaultAccessPolicy,
        expectedBaseURL: String?,
        expectedAuthHeader: VaultAuthHeader?,
        expectedRevision: VaultRevisionExpectation?,
        newRevision: String?
    ) async throws -> VaultStoredBinding {
        try requireAvailable()
        try requirePresence()
        let key = slotKey(pluginID, providerID)
        return try lock.withLock {
            // Fail closed: touchID slot takes precedence if both exist.
            guard let existing = touchIDRecords[key] ?? unattendedRecords[key] else {
                throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
            }
            if let expectedRevision {
                try LiveVaultKeychain.verifyStoredRecordRevision(
                    existing,
                    expectedRevision: expectedRevision,
                    allowMissingOnExact: false,
                    pluginID: pluginID,
                    providerID: providerID
                )
            }
            let normalizedURL = try VaultLaunchSpec.normalizedBaseURLString(existing.allowedBaseUrl)
            if let expectedBaseURL {
                let normalizedExpected = try VaultLaunchSpec.normalizedBaseURLString(expectedBaseURL)
                guard normalizedExpected == normalizedURL else {
                    throw VaultError.revisionMismatch(
                        "CtrlXVault binding for \(pluginID)/\(providerID) changed (URL is now \(normalizedURL)). Reload and retry."
                    )
                }
            }
            if let expectedAuthHeader, existing.authHeader != expectedAuthHeader {
                throw VaultError.revisionMismatch(
                    "CtrlXVault binding for \(pluginID)/\(providerID) changed (auth header is now \(existing.authHeader.rawValue)). Reload and retry."
                )
            }
            let updated = VaultProviderSecretRecord(
                version: VaultProviderSecretRecord.currentVersion,
                pluginID: existing.pluginID,
                providerID: existing.providerID,
                allowedBaseUrl: normalizedURL,
                authHeader: existing.authHeader,
                secret: existing.secret,
                accessPolicy: newPolicy,
                revision: newRevision ?? existing.revision
            )
            switch newPolicy {
            case .touchID:
                touchIDRecords[key] = updated
                unattendedRecords.removeValue(forKey: key)
            case .unattended:
                unattendedRecords[key] = updated
                touchIDRecords.removeValue(forKey: key)
            }
            return VaultStoredBinding(
                allowedBaseUrl: normalizedURL,
                authHeader: existing.authHeader,
                accessPolicy: newPolicy
            )
        }
    }

    func load(pluginID: String, providerID: String) async throws -> VaultProviderSecretRecord {
        try requireAvailable()
        let key = slotKey(pluginID, providerID)
        let snapshot = lock.withLock { (touchID: touchIDRecords[key], unattended: unattendedRecords[key]) }
        if let strict = snapshot.touchID {
            try requirePresence()
            return strict
        }
        if let remote = snapshot.unattended {
            if remote.effectiveAccessPolicy != .unattended {
                try requirePresence()
            }
            return remote
        }
        throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
    }

    func delete(pluginID: String, providerID: String, expectedRevision: VaultRevisionExpectation) async throws {
        try requireAvailable()
        try requirePresence()
        let key = slotKey(pluginID, providerID)
        try lock.withLock {
            if expectedRevision != .any {
                // R04 / R06: Verify ONLY the authoritative slot (`strict ?? remote`)
                // matching `store`, `updatePolicy`, and `LiveVaultKeychain`.
                if let authoritative = touchIDRecords[key] ?? unattendedRecords[key] {
                    try LiveVaultKeychain.verifyStoredRecordRevision(
                        authoritative,
                        expectedRevision: expectedRevision,
                        allowMissingOnExact: true,
                        pluginID: pluginID,
                        providerID: providerID
                    )
                }
            }
            // R01: Always remove weaker Remote slot before strict Touch ID slot.
            _ = unattendedRecords.removeValue(forKey: key)
            _ = touchIDRecords.removeValue(forKey: key)
        }
    }

    func storedPolicySync(pluginID: String, providerID: String) -> VaultAccessPolicy? {
        let key = slotKey(pluginID, providerID)
        return lock.withLock {
            if touchIDRecords[key] != nil {
                return .touchID
            }
            if unattendedRecords[key] != nil {
                return .unattended
            }
            return nil
        }
    }

    func existsSync(pluginID: String, providerID: String) -> Bool {
        storedPolicySync(pluginID: pluginID, providerID: providerID) != nil
    }

    func existsThrowingSync(pluginID: String, providerID: String) throws -> Bool {
        try requireAvailable()
        return existsSync(pluginID: pluginID, providerID: providerID)
    }

    func storedPolicyThrowingSync(pluginID: String, providerID: String) throws -> VaultAccessPolicy? {
        try requireAvailable()
        return storedPolicySync(pluginID: pluginID, providerID: providerID)
    }

    func storedRevisionStateThrowingSync(pluginID: String, providerID: String) throws -> VaultStoredRevisionState {
        try requireAvailable()
        let key = slotKey(pluginID, providerID)
        return lock.withLock {
            guard let record = touchIDRecords[key] ?? unattendedRecords[key] else {
                return .itemNotFound
            }
            if let rev = record.revision, !rev.isEmpty {
                return .revision(rev)
            }
            return .legacyNoRevision
        }
    }

    func storedBindingStateThrowingSync(pluginID: String, providerID: String) throws -> VaultStoredBindingState {
        try requireAvailable()
        let key = slotKey(pluginID, providerID)
        return lock.withLock {
            guard let record = touchIDRecords[key] ?? unattendedRecords[key] else {
                return .itemNotFound
            }
            return .binding(VaultStoredBindingIdentity(
                allowedBaseUrl: record.allowedBaseUrl,
                authHeader: record.authHeader
            ))
        }
    }

    func preflightUnattendedBindingSync(pluginID: String, providerID: String) throws -> VaultStoredBinding {
        try requireAvailable()
        let key = slotKey(pluginID, providerID)
        let snapshot = lock.withLock { (touchID: touchIDRecords[key], unattended: unattendedRecords[key]) }
        if snapshot.touchID != nil {
            throw VaultError.touchIDRequired("This provider requires Touch ID confirmation.")
        }
        guard let remote = snapshot.unattended else {
            throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
        }
        guard remote.effectiveAccessPolicy == .unattended else {
            throw VaultError.touchIDRequired("This provider requires Touch ID confirmation.")
        }
        return VaultStoredBinding(
            allowedBaseUrl: remote.allowedBaseUrl,
            authHeader: remote.authHeader,
            accessPolicy: .unattended
        )
    }
}

extension VaultKeychainClient: DependencyKey {
    public static var previewValue: VaultKeychainClient {
        .inMemory()
    }

    public static var liveValue: VaultKeychainClient {
        VaultKeychainClient(
            capabilityStatus: { LiveVaultKeychain.capabilityStatus() },
            store: { record, reason in
                try await LiveVaultKeychain.store(record, expectedRevision: .any, promptReason: reason)
            },
            storeChecked: { record, expectedRevision, reason in
                try await LiveVaultKeychain.store(record, expectedRevision: expectedRevision, promptReason: reason)
            },
            load: { pluginID, providerID, reason in
                try await LiveVaultKeychain.load(pluginID: pluginID, providerID: providerID, promptReason: reason)
            },
            delete: { pluginID, providerID, reason in
                try await LiveVaultKeychain.delete(pluginID: pluginID, providerID: providerID, expectedRevision: .any, promptReason: reason)
            },
            deleteChecked: { pluginID, providerID, expectedRevision, reason in
                try await LiveVaultKeychain.delete(pluginID: pluginID, providerID: providerID, expectedRevision: expectedRevision, promptReason: reason)
            },
            exists: { pluginID, providerID in
                LiveVaultKeychain.exists(pluginID: pluginID, providerID: providerID)
            },
            existsThrowing: { pluginID, providerID in
                try LiveVaultKeychain.existsThrowing(pluginID: pluginID, providerID: providerID)
            },
            storedPolicyThrowing: { pluginID, providerID in
                try LiveVaultKeychain.storedPolicyThrowing(pluginID: pluginID, providerID: providerID)
            },
            storedRevisionStateThrowing: { pluginID, providerID in
                try LiveVaultKeychain.storedRevisionStateThrowing(pluginID: pluginID, providerID: providerID)
            },
            storedBindingStateThrowing: { pluginID, providerID in
                try LiveVaultKeychain.storedBindingStateThrowing(pluginID: pluginID, providerID: providerID)
            },
            updatePolicy: { pluginID, providerID, newPolicy, reason in
                try await LiveVaultKeychain.updatePolicy(
                    pluginID: pluginID,
                    providerID: providerID,
                    newPolicy: newPolicy,
                    expectedBaseURL: nil,
                    expectedAuthHeader: nil,
                    expectedRevision: nil,
                    newRevision: nil,
                    promptReason: reason
                )
            },
            updatePolicyChecked: { pluginID, providerID, newPolicy, expectedBaseURL, expectedAuthHeader, expectedRevision, newRevision, reason in
                try await LiveVaultKeychain.updatePolicy(
                    pluginID: pluginID,
                    providerID: providerID,
                    newPolicy: newPolicy,
                    expectedBaseURL: expectedBaseURL,
                    expectedAuthHeader: expectedAuthHeader,
                    expectedRevision: expectedRevision,
                    newRevision: newRevision,
                    promptReason: reason
                )
            },
            preflightUnattendedBinding: { pluginID, providerID in
                try LiveVaultKeychain.preflightUnattendedBinding(pluginID: pluginID, providerID: providerID)
            }
        )
    }
}

/// Evaluates `CtrlXVault preflight` strictly against Keychain as the sole
/// policy authority so corrupt or tampered `providers.json` can never downgrade
/// a `.touchID` credential or skip origin verification.
public enum VaultPreflightEvaluator {
    public static func evaluate(
        pluginID: String,
        providerID: String,
        expectURL: String,
        keychain: VaultKeychainClient,
        metadataStore: VaultMetadataStore,
        isScreenLockedOrHeadless: () -> Bool,
        canEvaluateOwnerAuthentication: () -> (ok: Bool, errorDescription: String?)
    ) throws {
        let capability = keychain.capabilityStatus()
        if case let .unavailable(reason) = capability {
            throw VaultError.unavailable(reason)
        }
        let normalizedExpected = try VaultLaunchSpec.normalizedBaseURLString(expectURL)
        guard let storedPolicy = try keychain.resolvedStoredPolicyThrowing(pluginID: pluginID, providerID: providerID) else {
            throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
        }

        switch storedPolicy {
        case .touchID:
            if case let .binding(kcBinding) = try keychain.storedBindingStateThrowing(pluginID, providerID) {
                let normalizedKCBound = try VaultLaunchSpec.normalizedBaseURLString(kcBinding.allowedBaseUrl)
                guard normalizedExpected == normalizedKCBound else {
                    throw VaultError.urlMismatch(expected: normalizedExpected, bound: normalizedKCBound)
                }
            } else if let meta = metadataStore.metadata(pluginID: pluginID, providerID: providerID) {
                let normalizedBound = try VaultLaunchSpec.normalizedBaseURLString(meta.allowedBaseUrl)
                guard normalizedExpected == normalizedBound else {
                    throw VaultError.urlMismatch(expected: normalizedExpected, bound: normalizedBound)
                }
            }
            if isScreenLockedOrHeadless() {
                throw VaultError.touchIDRequired(
                    "Mac is locked or non-interactive. Unlock the Mac and approve Touch ID for CtrlXVault."
                )
            }
            let auth = canEvaluateOwnerAuthentication()
            guard auth.ok else {
                throw VaultError.touchIDRequired(
                    "Touch ID or macOS password authentication is currently unavailable on this Mac (\(auth.errorDescription ?? "interaction disallowed")). Unlock the Mac and retry."
                )
            }
        case .unattended:
            let binding = try keychain.preflightUnattendedBinding(pluginID, providerID)
            let normalizedBound = try VaultLaunchSpec.normalizedBaseURLString(binding.allowedBaseUrl)
            guard normalizedExpected == normalizedBound else {
                throw VaultError.urlMismatch(expected: normalizedExpected, bound: normalizedBound)
            }
        }
    }
}

enum LiveVaultKeychain {
    struct KeychainOperations: Sendable {
        let copyMatching: @Sendable (_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
        let update: @Sendable (_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus
        let add: @Sendable (_ query: CFDictionary) -> OSStatus
        let delete: @Sendable (_ query: CFDictionary) -> OSStatus

        init(
            copyMatching: @escaping @Sendable (_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = { _, _ in errSecItemNotFound },
            update: @escaping @Sendable (_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus,
            add: @escaping @Sendable (_ query: CFDictionary) -> OSStatus,
            delete: @escaping @Sendable (_ query: CFDictionary) -> OSStatus = { _ in errSecItemNotFound }
        ) {
            self.copyMatching = copyMatching
            self.update = update
            self.add = add
            self.delete = delete
        }

        static let live = Self(
            copyMatching: { query, result in
                SecItemCopyMatching(query, result)
            },
            update: { query, attributes in
                SecItemUpdate(query, attributes)
            },
            add: { query in
                SecItemAdd(query, nil)
            },
            delete: { query in
                SecItemDelete(query)
            }
        )
    }

    private static func zeroData(_ data: inout Data) {
        guard !data.isEmpty else { return }
        let count = data.count
        data.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            _ = memset_s(base, count, 0, count)
        }
    }

    private static func makeTouchIDAccessControl() throws -> SecAccessControl {
        var acError: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            .userPresence,
            &acError
        ) else {
            throw VaultError.keychainFailure(errSecParam)
        }
        return accessControl
    }

    /// Inspects the running binary's own code-signature entitlements to verify
    /// Data Protection Keychain eligibility before touching Security.framework.
    static func capabilityStatus() -> VaultCapabilityStatus {
        guard let task = SecTaskCreateFromSelf(nil) else {
            return .unavailable(reason: .missingEntitlements)
        }
        let appIDValue = SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil)
        let groupsValue = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil)

        guard
            let appID = appIDValue as? String, !appID.isEmpty,
            let groups = groupsValue as? [String],
            let primaryGroup = groups.first(where: { $0.hasSuffix("." + VaultLaunchSpec.bundleIdentifier) }) ?? groups.first,
            let dotIndex = appID.firstIndex(of: ".") else {
            return .unavailable(reason: .missingProvisioningProfile)
        }
        let teamID = String(appID[..<dotIndex])
        guard !teamID.isEmpty else {
            return .unavailable(reason: .missingEntitlements)
        }
        return .available(accessGroup: primaryGroup, teamID: teamID)
    }

    private static func requireAccessGroup() throws -> String {
        switch capabilityStatus() {
        case let .available(accessGroup, _):
            return accessGroup
        case let .unavailable(reason):
            throw VaultError.unavailable(reason)
        }
    }

    private static func evaluateOwnerPresence(reason: String) async throws -> LAContext {
        let context = LAContext()
        var authError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
            throw VaultError.touchIDRequired(
                "Touch ID or macOS password authentication is currently unavailable on this Mac (\(authError?.localizedDescription ?? "interaction disallowed")). Unlock the Mac and retry."
            )
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            guard ok else {
                throw VaultError.userCancelled
            }
            return context
        } catch let error as LAError {
            switch error.code {
            case .userCancel,
                 .systemCancel,
                 .appCancel:
                throw VaultError.userCancelled
            case .notInteractive:
                throw VaultError.touchIDRequired("Mac is locked or non-interactive. Unlock the Mac and approve Touch ID for CtrlXVault.")
            default:
                throw VaultError.touchIDRequired("Authentication failed: \(error.localizedDescription)")
            }
        }
    }

    static func verifyStoredRecordRevision(
        _ existing: VaultProviderSecretRecord?,
        expectedRevision: VaultRevisionExpectation,
        allowMissingOnExact: Bool,
        pluginID: String,
        providerID: String
    ) throws {
        switch expectedRevision {
        case .any:
            return
        case .absent:
            guard existing == nil else {
                throw VaultError.entryAlreadyExists(
                    "Refusing conditional Vault create for \(pluginID)/\(providerID): a Keychain entry already exists."
                )
            }
        case .legacyWithoutRevision:
            guard let existing, existing.revision == nil else {
                throw VaultError.revisionMismatch(
                    "CtrlXVault credential for \(pluginID)/\(providerID) was modified concurrently. Reload and retry."
                )
            }
        case let .exact(expectedRev):
            guard let existing else {
                if allowMissingOnExact {
                    return
                }
                throw VaultError.revisionMismatch(
                    "CtrlXVault credential for \(pluginID)/\(providerID) was modified concurrently. Reload and retry."
                )
            }
            guard existing.revision == nil || existing.revision == expectedRev else {
                throw VaultError.revisionMismatch(
                    "CtrlXVault credential for \(pluginID)/\(providerID) was modified concurrently. Reload and retry."
                )
            }
        }
    }

    static func encodeBindingLabel(normalizedURL: String, authHeader: VaultAuthHeader) -> String {
        "\(authHeader.rawValue)|\(normalizedURL)"
    }

    private enum DecodedBindingLabel: Equatable {
        case absent
        case valid(VaultStoredBindingIdentity)
        case malformed
    }

    private static func decodeBindingLabel(_ raw: String?) -> DecodedBindingLabel {
        guard let raw, !raw.isEmpty else {
            return .absent
        }
        guard let sep = raw.firstIndex(of: "|") else {
            return .malformed
        }
        let authRaw = String(raw[..<sep])
        let urlRaw = String(raw[raw.index(after: sep)...])
        guard
            let authHeader = VaultAuthHeader(rawValue: authRaw),
            let normalizedURL = try? VaultLaunchSpec.normalizedBaseURLString(urlRaw) else {
            return .malformed
        }
        return .valid(VaultStoredBindingIdentity(allowedBaseUrl: normalizedURL, authHeader: authHeader))
    }

    private enum SlotLookup {
        case notFound
        case readable(revision: String?, binding: DecodedBindingLabel)
        case unreadable
    }

    private static func slotLookup(
        account: String,
        accessGroup: String,
        operations: KeychainOperations
    ) throws -> SlotLookup {
        let noUI = LAContext()
        noUI.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: VaultLaunchSpec.keychainService,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationContext as String: noUI,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = operations.copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return .notFound
        }
        if status == errSecInteractionNotAllowed {
            return .unreadable
        }
        guard status == errSecSuccess else {
            throw mapKeychainStatus(status)
        }
        // R02 / R06: Only treat an item as confirmed `legacyNoRevision` when
        // Keychain returned an attribute dictionary without `kSecAttrComment`.
        guard let dict = result as? [String: Any] else {
            return .unreadable
        }
        let revision: String?
        if let comment = dict[kSecAttrComment as String] as? String, !comment.isEmpty {
            revision = comment
        } else {
            revision = nil
        }
        let binding = decodeBindingLabel(dict[kSecAttrLabel as String] as? String)
        return .readable(revision: revision, binding: binding)
    }

    private static func slotExists(
        account: String,
        accessGroup: String,
        operations: KeychainOperations
    ) throws -> Bool {
        switch try slotLookup(account: account, accessGroup: accessGroup, operations: operations) {
        case .notFound: false
        case .readable,
             .unreadable: true
        }
    }

    private struct SlotMetaRecord: Codable, Equatable {
        static let currentVersion = 1
        let version: Int
        let revision: String?
        let allowedBaseUrl: String
        let authHeader: VaultAuthHeader
        /// `true` while a secret-slot mutation is in flight (`R03` / `R06`).
        /// `readMetaSlot` returns `.pending(...)` so `exists`, `inspectPolicies`,
        /// and `sync` fail closed while GUI Edit can pass CAS recovery (`R05`).
        let pending: Bool
        /// Last committed revision observed before Phase 1 marked this slot
        /// pending, enabling authorized recovery even if Phase 2 failed AND
        /// restoring prior metadata also failed.
        let priorRevision: String?

        init(
            revision: String?,
            allowedBaseUrl: String,
            authHeader: VaultAuthHeader,
            pending: Bool = false,
            priorRevision: String? = nil
        ) {
            self.version = Self.currentVersion
            self.revision = revision
            self.allowedBaseUrl = allowedBaseUrl
            self.authHeader = authHeader
            self.pending = pending
            self.priorRevision = priorRevision
        }

        private enum CodingKeys: String, CodingKey {
            case version
            case revision
            case allowedBaseUrl
            case authHeader
            case pending
            case priorRevision
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.version = try container.decode(Int.self, forKey: .version)
            self.revision = try container.decodeIfPresent(String.self, forKey: .revision)
            self.allowedBaseUrl = try container.decode(String.self, forKey: .allowedBaseUrl)
            self.authHeader = try container.decode(VaultAuthHeader.self, forKey: .authHeader)
            self.pending = try container.decodeIfPresent(Bool.self, forKey: .pending) ?? false
            self.priorRevision = try container.decodeIfPresent(String.self, forKey: .priorRevision)
        }
    }

    private enum MetaSlotLookup: Equatable {
        case notFound
        case readable(SlotMetaRecord)
        case pending(targetRevision: String?, priorRevision: String?)
        case unreadable
    }

    private enum PreviousMetaState {
        case absent
        case committed(SlotMetaRecord)
        case unverifiable(priorRevision: String?)
    }

    private static func readMetaSlot(
        account: String,
        accessGroup: String,
        operations: KeychainOperations
    ) throws -> MetaSlotLookup {
        let noUI = LAContext()
        noUI.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: VaultLaunchSpec.keychainMetaService,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationContext as String: noUI,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = operations.copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return .notFound
        }
        if status == errSecInteractionNotAllowed {
            return .unreadable
        }
        guard status == errSecSuccess else {
            throw mapKeychainStatus(status)
        }
        guard
            let data = result as? Data,
            let decoded = try? JSONDecoder().decode(SlotMetaRecord.self, from: data) else {
            return .unreadable
        }
        if decoded.pending {
            return .pending(
                targetRevision: decoded.revision.flatMap { $0.isEmpty ? nil : $0 },
                priorRevision: decoded.priorRevision.flatMap { $0.isEmpty ? nil : $0 }
            )
        }
        guard let normalizedURL = try? VaultLaunchSpec.normalizedBaseURLString(decoded.allowedBaseUrl) else {
            return .unreadable
        }
        return .readable(SlotMetaRecord(
            revision: decoded.revision.flatMap { $0.isEmpty ? nil : $0 },
            allowedBaseUrl: normalizedURL,
            authHeader: decoded.authHeader,
            pending: false,
            priorRevision: nil
        ))
    }

    private static func upsertMetaSlot(
        account: String,
        meta: SlotMetaRecord,
        accessGroup: String,
        operations: KeychainOperations
    ) throws {
        let payload = try JSONEncoder().encode(meta)
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: VaultLaunchSpec.keychainMetaService,
            kSecAttrAccount as String: account,
        ]
        let updateStatus = operations.update(
            matchQuery as CFDictionary,
            [kSecValueData as String: payload] as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw mapKeychainStatus(updateStatus)
        }
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: VaultLaunchSpec.keychainMetaService,
            kSecAttrAccount as String: account,
            kSecValueData as String: payload,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let addStatus = operations.add(addQuery as CFDictionary)
        guard addStatus == errSecSuccess else {
            throw mapKeychainStatus(addStatus)
        }
    }

    private static func deleteMetaSlot(
        account: String,
        accessGroup: String,
        operations: KeychainOperations
    ) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: VaultLaunchSpec.keychainMetaService,
            kSecAttrAccount as String: account,
        ]
        return operations.delete(query as CFDictionary)
    }

    /// Two-phase write-ahead commit for a secret slot and its companion
    /// non-secret metadata (`R03` / `R06` / `R04`):
    /// 1. Marks `(meta, targetAccount)` as `pending: true` BEFORE modifying
    ///    the secret slot so a failure before phase 2 leaves the secret untouched.
    /// 2. Writes the secret slot (`upsertSlot`); on failure, restores prior
    ///    committed metadata (or deletes a freshly added pending marker).
    /// 3. Finalizes `(meta, targetAccount)` with `pending: false`; on failure,
    ///    rolls back a newly created slot or leaves `pending: true` (`.unreadable`)
    ///    on in-place updates so `exists`, `inspectPolicies`, and `sync` all
    ///    fail closed instead of confirming a stale revision.
    private static func commitSlotAndMeta(
        pluginID: String,
        providerID: String,
        targetAccount: String,
        targetPolicy: VaultAccessPolicy,
        allowRollbackOnCreate: Bool,
        verifiedExistingTargetRevision: String? = nil,
        payload: Data,
        revision: String?,
        normalizedURL: String,
        authHeader: VaultAuthHeader,
        accessGroup: String,
        context: LAContext,
        operations: KeychainOperations
    ) throws -> Bool {
        let previousMetaState: PreviousMetaState
        let priorRevisionForPending: String?
        switch try readMetaSlot(account: targetAccount, accessGroup: accessGroup, operations: operations) {
        case .notFound:
            previousMetaState = .absent
            priorRevisionForPending = verifiedExistingTargetRevision
        case let .readable(meta):
            previousMetaState = .committed(meta)
            priorRevisionForPending = verifiedExistingTargetRevision ?? meta.revision
        case let .pending(_, priorRev):
            // R05 / R06: Prefer the actual decrypted secret revision under the
            // authenticated context so consecutive write failures (e.g. A->B
            // Phase 3 failure followed by B->C Phase 2 failure) record
            // `pending(C, B)` instead of stale `pending(C, A)` and stay
            // GUI-recoverable.
            let actualPrior: String?
            if let verifiedExistingTargetRevision {
                actualPrior = verifiedExistingTargetRevision
            } else if let liveExisting = try? readSlot(
                account: targetAccount,
                accessGroup: accessGroup,
                context: context,
                operations: operations
            ) {
                actualPrior = liveExisting.revision
            } else {
                actualPrior = priorRev
            }
            previousMetaState = .unverifiable(priorRevision: actualPrior)
            priorRevisionForPending = actualPrior
        case .unreadable:
            let actualPrior: String?
            if let verifiedExistingTargetRevision {
                actualPrior = verifiedExistingTargetRevision
            } else if let liveExisting = try? readSlot(
                account: targetAccount,
                accessGroup: accessGroup,
                context: context,
                operations: operations
            ) {
                actualPrior = liveExisting.revision
            } else {
                actualPrior = nil
            }
            previousMetaState = .unverifiable(priorRevision: actualPrior)
            priorRevisionForPending = actualPrior
        }

        // Phase 1 (write-ahead): mark companion metadata pending BEFORE touching secret.
        let pendingMeta = SlotMetaRecord(
            revision: revision,
            allowedBaseUrl: normalizedURL,
            authHeader: authHeader,
            pending: true,
            priorRevision: priorRevisionForPending
        )
        try upsertMetaSlot(
            account: targetAccount,
            meta: pendingMeta,
            accessGroup: accessGroup,
            operations: operations
        )

        // Phase 2: write secret slot.
        let createdTargetSlot: Bool
        do {
            createdTargetSlot = try upsertSlot(
                account: targetAccount,
                policy: targetPolicy,
                payload: payload,
                revision: revision,
                bindingLabel: encodeBindingLabel(normalizedURL: normalizedURL, authHeader: authHeader),
                accessGroup: accessGroup,
                context: context,
                operations: operations
            )
        } catch {
            // Secret slot was not modified; roll back the write-ahead pending marker.
            switch previousMetaState {
            case .absent:
                let cleanupStatus = deleteMetaSlot(account: targetAccount, accessGroup: accessGroup, operations: operations)
                if cleanupStatus != errSecSuccess && cleanupStatus != errSecItemNotFound {
                    throw VaultError.partialCommit(
                        "Writing Keychain slot for \(pluginID)/\(providerID) failed (\(error.localizedDescription)) and cleaning up its pending metadata also failed (OSStatus \(cleanupStatus))."
                    )
                }
            case let .committed(priorMeta):
                do {
                    try upsertMetaSlot(
                        account: targetAccount,
                        meta: priorMeta,
                        accessGroup: accessGroup,
                        operations: operations
                    )
                } catch let restoreError {
                    throw VaultError.partialCommit(
                        "Writing Keychain slot for \(pluginID)/\(providerID) failed (\(error.localizedDescription)) and restoring its previous metadata also failed (\(restoreError.localizedDescription)); metadata remains marked pending until repaired."
                    )
                }
            case .unverifiable:
                break
            }
            throw error
        }

        // Phase 3: finalize companion metadata with `pending: false`.
        let finalMeta = SlotMetaRecord(
            revision: revision,
            allowedBaseUrl: normalizedURL,
            authHeader: authHeader,
            pending: false
        )
        do {
            try upsertMetaSlot(
                account: targetAccount,
                meta: finalMeta,
                accessGroup: accessGroup,
                operations: operations
            )
        } catch {
            if createdTargetSlot && allowRollbackOnCreate {
                let rollbackStatus = deleteSlot(
                    account: targetAccount,
                    accessGroup: accessGroup,
                    context: context,
                    operations: operations
                )
                guard rollbackStatus == errSecSuccess || rollbackStatus == errSecItemNotFound else {
                    throw VaultError.partialCommit(
                        "Stored new Keychain slot for \(pluginID)/\(providerID) but finalizing its metadata failed (\(error.localizedDescription)) and rollback cleanup failed (OSStatus \(rollbackStatus)); metadata remains marked pending until repaired."
                    )
                }
                let metaCleanupStatus = deleteMetaSlot(
                    account: targetAccount,
                    accessGroup: accessGroup,
                    operations: operations
                )
                guard metaCleanupStatus == errSecSuccess || metaCleanupStatus == errSecItemNotFound else {
                    throw VaultError.partialCommit(
                        "Rolled back new Keychain slot for \(pluginID)/\(providerID) after metadata finalize failed (\(error.localizedDescription)), but removing its pending metadata failed (OSStatus \(metaCleanupStatus))."
                    )
                }
                throw error
            }
            throw VaultError.partialCommit(
                "Updated Keychain slot for \(pluginID)/\(providerID) in place, but finalizing its non-secret metadata failed (\(error.localizedDescription)); metadata remains marked pending until repaired."
            )
        }

        return createdTargetSlot
    }

    private static func authoritativeSlotAccount(
        pluginID: String,
        providerID: String,
        accessGroup: String,
        operations: KeychainOperations
    ) throws -> (account: String, policy: VaultAccessPolicy)? {
        // Always check the strict Touch ID slot first so a partial switch can
        // never silently downgrade to unattended.
        let strictAccount = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: .touchID)
        if try slotExists(account: strictAccount, accessGroup: accessGroup, operations: operations) {
            return (strictAccount, .touchID)
        }
        let remoteAccount = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: .unattended)
        if try slotExists(account: remoteAccount, accessGroup: accessGroup, operations: operations) {
            return (remoteAccount, .unattended)
        }
        return nil
    }

    static func storedPolicy(
        pluginID: String,
        providerID: String,
        accessGroup: String,
        operations: KeychainOperations
    ) throws -> VaultAccessPolicy? {
        try authoritativeSlotAccount(
            pluginID: pluginID,
            providerID: providerID,
            accessGroup: accessGroup,
            operations: operations
        )?.policy
    }

    static func storedRevisionState(
        pluginID: String,
        providerID: String,
        accessGroup: String,
        operations: KeychainOperations
    ) throws -> VaultStoredRevisionState {
        guard let slot = try authoritativeSlotAccount(
            pluginID: pluginID,
            providerID: providerID,
            accessGroup: accessGroup,
            operations: operations
        ) else {
            return .itemNotFound
        }
        switch try readMetaSlot(account: slot.account, accessGroup: accessGroup, operations: operations) {
        case let .readable(meta):
            return meta.revision.map { .revision($0) } ?? .legacyNoRevision
        case let .pending(targetRev, priorRev):
            return .pending(targetRevision: targetRev, priorRevision: priorRev)
        case .unreadable:
            return .unreadable
        case .notFound:
            break
        }
        switch try slotLookup(account: slot.account, accessGroup: accessGroup, operations: operations) {
        case .notFound:
            return .itemNotFound
        case let .readable(revision, _):
            return revision.map { .revision($0) } ?? .legacyNoRevision
        case .unreadable:
            // On macOS Data Protection Keychain, `kSecReturnAttributes` on a
            // `.userPresence` (`.touchID`) item ALWAYS returns `-25308`. When
            // the `AfterFirstUnlock` companion metadata item returned
            // `errSecItemNotFound` (NOT `-25308`), Keychain is unlocked and
            // this is a pre-upgrade `.touchID` item without companion metadata.
            // For `.unattended` items (no `.userPresence`), `-25308` means
            // Keychain itself is unreadable -> fail closed.
            return slot.policy == .touchID ? .legacyNoRevision : .unreadable
        }
    }

    static func storedBindingState(
        pluginID: String,
        providerID: String,
        accessGroup: String,
        operations: KeychainOperations
    ) throws -> VaultStoredBindingState {
        guard let slot = try authoritativeSlotAccount(
            pluginID: pluginID,
            providerID: providerID,
            accessGroup: accessGroup,
            operations: operations
        ) else {
            return .itemNotFound
        }
        switch try readMetaSlot(account: slot.account, accessGroup: accessGroup, operations: operations) {
        case let .readable(meta):
            return .binding(VaultStoredBindingIdentity(
                allowedBaseUrl: meta.allowedBaseUrl,
                authHeader: meta.authHeader
            ))
        case .pending,
             .unreadable:
            return .unreadable
        case .notFound:
            break
        }
        switch try slotLookup(account: slot.account, accessGroup: accessGroup, operations: operations) {
        case .notFound:
            return .itemNotFound
        case .unreadable:
            return slot.policy == .touchID ? .legacyNoBinding : .unreadable
        case let .readable(_, binding):
            switch binding {
            case let .valid(identity):
                return .binding(identity)
            case .malformed:
                return .unreadable
            case .absent:
                guard slot.policy == .unattended else {
                    return .legacyNoBinding
                }
                // Pre-upgrade `.unattended` item without companion metadata or
                // `kSecAttrLabel`: fall back to non-interactive unattended read (`R05`).
                do {
                    let liveBinding = try preflightUnattendedBindingWithOperations(
                        pluginID: pluginID,
                        providerID: providerID,
                        accessGroup: accessGroup,
                        operations: operations
                    )
                    let normalized = try VaultLaunchSpec.normalizedBaseURLString(liveBinding.allowedBaseUrl)
                    return .binding(VaultStoredBindingIdentity(
                        allowedBaseUrl: normalized,
                        authHeader: liveBinding.authHeader
                    ))
                } catch VaultError.notFound {
                    return .itemNotFound
                } catch VaultError.touchIDRequired {
                    return .unreadable
                } catch let VaultError.keychainFailure(status) where status == errSecInteractionNotAllowed {
                    return .unreadable
                }
            }
        }
    }

    static func storedBindingStateThrowing(pluginID: String, providerID: String) throws -> VaultStoredBindingState {
        let accessGroup = try requireAccessGroup()
        return try storedBindingState(
            pluginID: pluginID,
            providerID: providerID,
            accessGroup: accessGroup,
            operations: .live
        )
    }

    static func storedRevision(
        pluginID: String,
        providerID: String,
        accessGroup: String,
        operations: KeychainOperations
    ) throws -> String? {
        if case let .revision(rev) = try storedRevisionState(
            pluginID: pluginID,
            providerID: providerID,
            accessGroup: accessGroup,
            operations: operations
        ) {
            return rev
        }
        return nil
    }

    private static func upsertSlot(
        account: String,
        policy: VaultAccessPolicy,
        payload: Data,
        revision: String?,
        bindingLabel: String,
        accessGroup: String,
        context: LAContext,
        operations: KeychainOperations
    ) throws -> Bool {
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: VaultLaunchSpec.keychainService,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationContext as String: context,
        ]
        // Each slot has an immutable ACL fixed at creation time; updating only
        // `kSecValueData` plus non-secret `kSecAttrComment` (revision) and
        // `kSecAttrLabel` (binding identity) avoids `errSecParam` on Data
        // Protection Keychain.
        var attributesToUpdate: [String: Any] = [
            kSecValueData as String: payload,
            kSecAttrLabel as String: bindingLabel,
        ]
        if let revision, !revision.isEmpty {
            attributesToUpdate[kSecAttrComment as String] = revision
        }
        let updateStatus = operations.update(matchQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return false // Updated existing item in-place
        }
        guard updateStatus == errSecItemNotFound else {
            throw mapKeychainStatus(updateStatus)
        }

        var addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: VaultLaunchSpec.keychainService,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationContext as String: context,
            kSecValueData as String: payload,
            kSecAttrLabel as String: bindingLabel,
        ]
        if let revision, !revision.isEmpty {
            addQuery[kSecAttrComment as String] = revision
        }
        switch policy {
        case .touchID:
            addQuery[kSecAttrAccessControl as String] = try makeTouchIDAccessControl()
        case .unattended:
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        let addStatus = operations.add(addQuery as CFDictionary)
        guard addStatus == errSecSuccess else {
            throw mapKeychainStatus(addStatus)
        }
        return true // Freshly created item in target slot
    }

    private static func deleteSlot(
        account: String,
        accessGroup: String,
        context: LAContext,
        operations: KeychainOperations
    ) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: VaultLaunchSpec.keychainService,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationContext as String: context,
        ]
        return operations.delete(query as CFDictionary)
    }

    private static func readSlot(
        account: String,
        accessGroup: String,
        context: LAContext,
        operations: KeychainOperations
    ) throws -> VaultProviderSecretRecord? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: VaultLaunchSpec.keychainService,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationContext as String: context,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = operations.copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, var data = result as? Data else {
            throw mapKeychainStatus(status)
        }
        defer { zeroData(&data) }
        return try JSONDecoder().decode(VaultProviderSecretRecord.self, from: data)
    }

    private static func verifyStoredRecordRevisionWithPendingRecovery(
        _ existing: VaultProviderSecretRecord?,
        account: String?,
        expectedRevision: VaultRevisionExpectation,
        allowMissingOnExact: Bool,
        pluginID: String,
        providerID: String,
        accessGroup: String,
        operations: KeychainOperations
    ) throws {
        if case let .exact(expectedRev) = expectedRevision,
           let existing,
           let account,
           let metaLookup = try? readMetaSlot(account: account, accessGroup: accessGroup, operations: operations),
           case let .pending(targetRev, priorRev) = metaLookup,
           let targetRev,
           targetRev == expectedRev {
            // R05 / R06: Authorized GUI recovery of an interrupted dual-write
            // (`pending: true`). The encrypted secret holds either `targetRev`
            // (Phase 3 finalize failed) or `priorRev` (Phase 2 + meta restore
            // failed). Any concurrent CLI write (`rev-C`) clears `pending` and
            // changes `existing.revision`, so it is still strictly rejected.
            if existing.revision == targetRev || (priorRev != nil && existing.revision == priorRev) {
                return
            }
        }
        try verifyStoredRecordRevision(
            existing,
            expectedRevision: expectedRevision,
            allowMissingOnExact: allowMissingOnExact,
            pluginID: pluginID,
            providerID: providerID
        )
    }

    static func store(
        _ record: VaultProviderSecretRecord,
        expectedRevision: VaultRevisionExpectation = .any,
        promptReason: String
    ) async throws {
        let accessGroup = try requireAccessGroup()
        // Require explicit human confirmation before adding or overwriting.
        let context = try await evaluateOwnerPresence(reason: promptReason)
        try storeAuthenticated(
            record,
            expectedRevision: expectedRevision,
            accessGroup: accessGroup,
            context: context,
            operations: .live
        )
    }

    /// Writes the target policy slot FIRST (`SecItemUpdate` in-place, falling
    /// back to `SecItemAdd` strictly on `errSecItemNotFound`) and ONLY removes
    /// the alternate policy slot after the target slot succeeds. Never deletes
    /// before writing.
    static func storeAuthenticated(
        _ record: VaultProviderSecretRecord,
        expectedRevision: VaultRevisionExpectation = .any,
        accessGroup: String,
        context: LAContext,
        operations: KeychainOperations
    ) throws {
        let normalizedURL = try VaultLaunchSpec.normalizedBaseURLString(record.allowedBaseUrl)
        let targetPolicy = record.effectiveAccessPolicy

        // R02 / R04 / R06: Verify ONLY the authoritative slot (strict `.touchID`
        // takes precedence over a stale `.unattended` dual-slot residue),
        // matching `storedPolicy`, `storedRevisionState`, `updatePolicyAuthenticated`,
        // and `InMemoryVaultStore.store` so GUI key rotation heals dual-slot residue.
        var verifiedAuthoritativeAccount: String?
        var verifiedAuthoritativeRevision: String?
        if expectedRevision != .any {
            let strictAccount = VaultLaunchSpec.keychainAccount(
                pluginID: record.pluginID,
                providerID: record.providerID,
                policy: .touchID
            )
            let remoteAccount = VaultLaunchSpec.keychainAccount(
                pluginID: record.pluginID,
                providerID: record.providerID,
                policy: .unattended
            )
            let authoritative: VaultProviderSecretRecord?
            let authoritativeAccount: String?
            if let strictExisting = try readSlot(account: strictAccount, accessGroup: accessGroup, context: context, operations: operations) {
                authoritative = strictExisting
                authoritativeAccount = strictAccount
            } else if let remoteExisting = try readSlot(account: remoteAccount, accessGroup: accessGroup, context: context, operations: operations) {
                authoritative = remoteExisting
                authoritativeAccount = remoteAccount
            } else {
                authoritative = nil
                authoritativeAccount = nil
            }
            try verifyStoredRecordRevisionWithPendingRecovery(
                authoritative,
                account: authoritativeAccount,
                expectedRevision: expectedRevision,
                allowMissingOnExact: false,
                pluginID: record.pluginID,
                providerID: record.providerID,
                accessGroup: accessGroup,
                operations: operations
            )
            verifiedAuthoritativeAccount = authoritativeAccount
            verifiedAuthoritativeRevision = authoritative?.revision
        }
        let canonical = VaultProviderSecretRecord(
            version: VaultProviderSecretRecord.currentVersion,
            pluginID: record.pluginID,
            providerID: record.providerID,
            allowedBaseUrl: normalizedURL,
            authHeader: record.authHeader,
            secret: record.secret,
            accessPolicy: targetPolicy,
            revision: record.revision
        )
        var payload = try JSONEncoder().encode(canonical)
        defer { zeroData(&payload) }

        let targetAccount = VaultLaunchSpec.keychainAccount(
            pluginID: record.pluginID,
            providerID: record.providerID,
            policy: targetPolicy
        )
        let alternatePolicy: VaultAccessPolicy = targetPolicy == .touchID ? .unattended : .touchID
        let alternateAccount = VaultLaunchSpec.keychainAccount(
            pluginID: record.pluginID,
            providerID: record.providerID,
            policy: alternatePolicy
        )

        let alternateExisted = try slotExists(
            account: alternateAccount,
            accessGroup: accessGroup,
            operations: operations
        )
        // R04: Probe orphaned alternate companion metadata BEFORE committing
        // the target slot so an `errSecIO` fails cleanly before writing any
        // credential (never masking a live unindexed secret).
        let alternateMetaExisted = try alternateExisted
            || (readMetaSlot(account: alternateAccount, accessGroup: accessGroup, operations: operations) != .notFound)

        let createdTargetSlot = try commitSlotAndMeta(
            pluginID: record.pluginID,
            providerID: record.providerID,
            targetAccount: targetAccount,
            targetPolicy: targetPolicy,
            allowRollbackOnCreate: true,
            verifiedExistingTargetRevision: verifiedAuthoritativeAccount == targetAccount ? verifiedAuthoritativeRevision : nil,
            payload: payload,
            revision: canonical.revision,
            normalizedURL: normalizedURL,
            authHeader: canonical.authHeader,
            accessGroup: accessGroup,
            context: context,
            operations: operations
        )

        // R04: Avoid redundant secret `SecItemDelete` during same-slot rotation
        // when the alternate secret slot is confirmed absent, while still
        // self-healing any pre-existing orphaned alternate companion metadata.
        guard alternateExisted else {
            if alternateMetaExisted {
                let orphanDeleteStatus = deleteMetaSlot(
                    account: alternateAccount,
                    accessGroup: accessGroup,
                    operations: operations
                )
                guard orphanDeleteStatus == errSecSuccess || orphanDeleteStatus == errSecItemNotFound else {
                    throw VaultError.partialCommit(
                        "Updated Keychain slot for \(record.pluginID)/\(record.providerID), but cleaning up orphaned alternate companion metadata failed (OSStatus \(orphanDeleteStatus))."
                    )
                }
            }
            return
        }

        let deleteStatus = deleteSlot(
            account: alternateAccount,
            accessGroup: accessGroup,
            context: context,
            operations: operations
        )
        guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
            // If we freshly created the target slot while switching policy,
            // attempt compensating removal so the original slot remains sole
            // authority. Never swallow rollback failures (`R04`).
            if createdTargetSlot {
                let rollbackStatus = deleteSlot(
                    account: targetAccount,
                    accessGroup: accessGroup,
                    context: context,
                    operations: operations
                )
                if rollbackStatus == errSecSuccess || rollbackStatus == errSecItemNotFound {
                    let metaRollbackStatus = deleteMetaSlot(
                        account: targetAccount,
                        accessGroup: accessGroup,
                        operations: operations
                    )
                    if metaRollbackStatus != errSecSuccess && metaRollbackStatus != errSecItemNotFound {
                        throw VaultError.partialCommit(
                            "Removing previous Keychain slot for \(record.pluginID)/\(record.providerID) failed (OSStatus \(deleteStatus)); rolled back new secret slot, but cleaning up its companion metadata failed (OSStatus \(metaRollbackStatus))."
                        )
                    }
                    throw mapKeychainStatus(deleteStatus)
                }
                throw VaultError.partialCommit(
                    "Stored new Keychain slot for \(record.pluginID)/\(record.providerID) but removing the previous slot failed (OSStatus \(deleteStatus)) and rollback cleanup also failed (OSStatus \(rollbackStatus)); Keychain fails closed to Touch ID until repaired."
                )
            }
            // Target slot already existed and was overwritten in-place; surface
            // `partialCommit` honestly instead of implying the old secret stayed intact.
            throw VaultError.partialCommit(
                "Updated Keychain slot for \(record.pluginID)/\(record.providerID) in place, but cleaning up the stale alternate slot failed (OSStatus \(deleteStatus))."
            )
        }
        let altMetaDeleteStatus = deleteMetaSlot(
            account: alternateAccount,
            accessGroup: accessGroup,
            operations: operations
        )
        guard altMetaDeleteStatus == errSecSuccess || altMetaDeleteStatus == errSecItemNotFound else {
            throw VaultError.partialCommit(
                "Updated Keychain slot for \(record.pluginID)/\(record.providerID) and removed previous secret slot, but cleaning up previous companion metadata failed (OSStatus \(altMetaDeleteStatus))."
            )
        }
    }

    static func updatePolicy(
        pluginID: String,
        providerID: String,
        newPolicy: VaultAccessPolicy,
        expectedBaseURL: String? = nil,
        expectedAuthHeader: VaultAuthHeader? = nil,
        expectedRevision: VaultRevisionExpectation? = nil,
        newRevision: String? = nil,
        promptReason: String
    ) async throws -> VaultStoredBinding {
        let accessGroup = try requireAccessGroup()
        let context = try await evaluateOwnerPresence(reason: promptReason)
        return try updatePolicyAuthenticated(
            pluginID: pluginID,
            providerID: providerID,
            newPolicy: newPolicy,
            expectedBaseURL: expectedBaseURL,
            expectedAuthHeader: expectedAuthHeader,
            expectedRevision: expectedRevision,
            newRevision: newRevision,
            accessGroup: accessGroup,
            context: context,
            operations: .live
        )
    }

    /// Bidirectionally switches policy between `.touchID` and `.unattended`
    /// without ever deleting the source slot before the destination slot is
    /// committed. Plaintext never leaves this function.
    static func updatePolicyAuthenticated(
        pluginID: String,
        providerID: String,
        newPolicy: VaultAccessPolicy,
        expectedBaseURL: String? = nil,
        expectedAuthHeader: VaultAuthHeader? = nil,
        expectedRevision: VaultRevisionExpectation? = nil,
        newRevision: String? = nil,
        accessGroup: String,
        context: LAContext,
        operations: KeychainOperations
    ) throws -> VaultStoredBinding {
        guard let currentPolicy = try storedPolicy(
            pluginID: pluginID,
            providerID: providerID,
            accessGroup: accessGroup,
            operations: operations
        ) else {
            throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
        }
        let sourceAccount = VaultLaunchSpec.keychainAccount(
            pluginID: pluginID,
            providerID: providerID,
            policy: currentPolicy
        )
        guard let existing = try readSlot(
            account: sourceAccount,
            accessGroup: accessGroup,
            context: context,
            operations: operations
        ) else {
            throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
        }

        if let expectedRevision {
            try verifyStoredRecordRevisionWithPendingRecovery(
                existing,
                account: sourceAccount,
                expectedRevision: expectedRevision,
                allowMissingOnExact: false,
                pluginID: pluginID,
                providerID: providerID,
                accessGroup: accessGroup,
                operations: operations
            )
        }

        let normalizedURL = try VaultLaunchSpec.normalizedBaseURLString(existing.allowedBaseUrl)
        // R06: Verify Keychain-authoritative URL & auth header before writing
        // the destination slot so stale GUI forms can never re-policy a
        // concurrently replaced credential.
        if let expectedBaseURL {
            let normalizedExpected = try VaultLaunchSpec.normalizedBaseURLString(expectedBaseURL)
            guard normalizedExpected == normalizedURL else {
                throw VaultError.revisionMismatch(
                    "CtrlXVault binding for \(pluginID)/\(providerID) changed (URL is now \(normalizedURL)). Reload and retry."
                )
            }
        }
        if let expectedAuthHeader, existing.authHeader != expectedAuthHeader {
            throw VaultError.revisionMismatch(
                "CtrlXVault binding for \(pluginID)/\(providerID) changed (auth header is now \(existing.authHeader.rawValue)). Reload and retry."
            )
        }

        let updated = VaultProviderSecretRecord(
            version: VaultProviderSecretRecord.currentVersion,
            pluginID: existing.pluginID,
            providerID: existing.providerID,
            allowedBaseUrl: normalizedURL,
            authHeader: existing.authHeader,
            secret: existing.secret,
            accessPolicy: newPolicy,
            revision: newRevision ?? existing.revision
        )
        var payload = try JSONEncoder().encode(updated)
        defer { zeroData(&payload) }

        let targetAccount = VaultLaunchSpec.keychainAccount(
            pluginID: pluginID,
            providerID: providerID,
            policy: newPolicy
        )
        let otherPolicy: VaultAccessPolicy = newPolicy == .touchID ? .unattended : .touchID
        let otherAccount = VaultLaunchSpec.keychainAccount(
            pluginID: pluginID,
            providerID: providerID,
            policy: otherPolicy
        )
        let otherExisted = try (otherAccount == sourceAccount)
            || slotExists(account: otherAccount, accessGroup: accessGroup, operations: operations)
        // R04: Probe orphaned alternate companion metadata BEFORE committing
        // the destination slot so an `errSecIO` fails cleanly before mutating
        // any credential.
        let otherMetaExisted = try otherExisted
            || (readMetaSlot(account: otherAccount, accessGroup: accessGroup, operations: operations) != .notFound)

        // Commit destination slot FIRST; on any failure, the original slot is
        // completely untouched.
        let createdTargetSlot = try commitSlotAndMeta(
            pluginID: pluginID,
            providerID: providerID,
            targetAccount: targetAccount,
            targetPolicy: newPolicy,
            allowRollbackOnCreate: targetAccount != sourceAccount,
            verifiedExistingTargetRevision: targetAccount == sourceAccount ? existing.revision : nil,
            payload: payload,
            revision: updated.revision,
            normalizedURL: normalizedURL,
            authHeader: existing.authHeader,
            accessGroup: accessGroup,
            context: context,
            operations: operations
        )

        // Retire alternate slot ONLY AFTER destination slot succeeded and only
        // when present (`R04`).
        if otherExisted {
            let deleteStatus = deleteSlot(
                account: otherAccount,
                accessGroup: accessGroup,
                context: context,
                operations: operations
            )
            guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
                if createdTargetSlot && targetAccount != sourceAccount {
                    let rollbackStatus = deleteSlot(
                        account: targetAccount,
                        accessGroup: accessGroup,
                        context: context,
                        operations: operations
                    )
                    if rollbackStatus == errSecSuccess || rollbackStatus == errSecItemNotFound {
                        let metaRollbackStatus = deleteMetaSlot(
                            account: targetAccount,
                            accessGroup: accessGroup,
                            operations: operations
                        )
                        if metaRollbackStatus != errSecSuccess && metaRollbackStatus != errSecItemNotFound {
                            throw VaultError.partialCommit(
                                "Removing previous Keychain slot for \(pluginID)/\(providerID) failed (OSStatus \(deleteStatus)); rolled back destination secret slot, but cleaning up its companion metadata failed (OSStatus \(metaRollbackStatus))."
                            )
                        }
                        throw mapKeychainStatus(deleteStatus)
                    }
                    throw VaultError.partialCommit(
                        "Switched Keychain slot for \(pluginID)/\(providerID) to \(newPolicy.badgeTitle) but removing the previous slot failed (OSStatus \(deleteStatus)) and rollback cleanup also failed (OSStatus \(rollbackStatus)); Keychain fails closed to Touch ID until repaired."
                    )
                }
                throw VaultError.partialCommit(
                    "Updated Keychain slot for \(pluginID)/\(providerID) to \(newPolicy.badgeTitle), but cleaning up the stale alternate slot failed (OSStatus \(deleteStatus))."
                )
            }
            let otherMetaDeleteStatus = deleteMetaSlot(
                account: otherAccount,
                accessGroup: accessGroup,
                operations: operations
            )
            guard otherMetaDeleteStatus == errSecSuccess || otherMetaDeleteStatus == errSecItemNotFound else {
                throw VaultError.partialCommit(
                    "Switched Keychain slot for \(pluginID)/\(providerID) to \(newPolicy.badgeTitle) and removed previous secret slot, but cleaning up previous companion metadata failed (OSStatus \(otherMetaDeleteStatus))."
                )
            }
        } else if otherMetaExisted {
            let orphanDeleteStatus = deleteMetaSlot(
                account: otherAccount,
                accessGroup: accessGroup,
                operations: operations
            )
            guard orphanDeleteStatus == errSecSuccess || orphanDeleteStatus == errSecItemNotFound else {
                throw VaultError.partialCommit(
                    "Updated Keychain slot for \(pluginID)/\(providerID) to \(newPolicy.badgeTitle), but cleaning up orphaned alternate companion metadata failed (OSStatus \(orphanDeleteStatus))."
                )
            }
        }

        return VaultStoredBinding(
            allowedBaseUrl: normalizedURL,
            authHeader: existing.authHeader,
            accessPolicy: newPolicy
        )
    }

    static func load(pluginID: String, providerID: String, promptReason: String) async throws -> VaultProviderSecretRecord {
        let accessGroup = try requireAccessGroup()
        return try await loadWithOperations(
            pluginID: pluginID,
            providerID: providerID,
            accessGroup: accessGroup,
            evaluatePresence: {
                try await evaluateOwnerPresence(reason: promptReason)
            },
            operations: .live
        )
    }

    static func loadWithOperations(
        pluginID: String,
        providerID: String,
        accessGroup: String,
        evaluatePresence: () async throws -> LAContext,
        operations: KeychainOperations
    ) async throws -> VaultProviderSecretRecord {
        guard let policy = try storedPolicy(
            pluginID: pluginID,
            providerID: providerID,
            accessGroup: accessGroup,
            operations: operations
        ) else {
            throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
        }

        let strictAccount = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: .touchID)
        let remoteAccount = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: .unattended)

        switch policy {
        case .touchID:
            let context = try await evaluatePresence()
            guard let record = try readSlot(
                account: strictAccount,
                accessGroup: accessGroup,
                context: context,
                operations: operations
            ) else {
                throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
            }
            return record

        case .unattended:
            let noUI = LAContext()
            noUI.interactionNotAllowed = true
            if let record = try readSlot(
                account: remoteAccount,
                accessGroup: accessGroup,
                context: noUI,
                operations: operations
            ) {
                // Defense in depth: never return a strict-tagged record without
                // interactive owner authentication.
                if record.effectiveAccessPolicy != .unattended {
                    _ = try await evaluatePresence()
                }
                return record
            }
            // Handle concurrent switch from unattended -> touchID between probe
            // and read without downgrading or misreporting absence.
            if try slotExists(account: strictAccount, accessGroup: accessGroup, operations: operations) {
                let context = try await evaluatePresence()
                guard let record = try readSlot(
                    account: strictAccount,
                    accessGroup: accessGroup,
                    context: context,
                    operations: operations
                ) else {
                    throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
                }
                return record
            }
            throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
        }
    }

    static func preflightUnattendedBinding(pluginID: String, providerID: String) throws -> VaultStoredBinding {
        let accessGroup = try requireAccessGroup()
        return try preflightUnattendedBindingWithOperations(
            pluginID: pluginID,
            providerID: providerID,
            accessGroup: accessGroup,
            operations: .live
        )
    }

    static func preflightUnattendedBindingWithOperations(
        pluginID: String,
        providerID: String,
        accessGroup: String,
        operations: KeychainOperations
    ) throws -> VaultStoredBinding {
        let strictAccount = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: .touchID)
        if try slotExists(account: strictAccount, accessGroup: accessGroup, operations: operations) {
            throw VaultError.touchIDRequired("This provider requires Touch ID confirmation.")
        }
        let remoteAccount = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: .unattended)
        let noUI = LAContext()
        noUI.interactionNotAllowed = true
        guard let record = try readSlot(
            account: remoteAccount,
            accessGroup: accessGroup,
            context: noUI,
            operations: operations
        ) else {
            throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
        }
        guard record.effectiveAccessPolicy == .unattended else {
            throw VaultError.touchIDRequired("This provider requires Touch ID confirmation.")
        }
        return VaultStoredBinding(
            allowedBaseUrl: record.allowedBaseUrl,
            authHeader: record.authHeader,
            accessPolicy: .unattended
        )
    }

    static func delete(
        pluginID: String,
        providerID: String,
        expectedRevision: VaultRevisionExpectation = .any,
        promptReason: String
    ) async throws {
        let accessGroup = try requireAccessGroup()
        let context = try await evaluateOwnerPresence(reason: promptReason)
        try deleteAuthenticated(
            pluginID: pluginID,
            providerID: providerID,
            expectedRevision: expectedRevision,
            accessGroup: accessGroup,
            context: context,
            operations: .live
        )
    }

    static func deleteAuthenticated(
        pluginID: String,
        providerID: String,
        expectedRevision: VaultRevisionExpectation = .any,
        accessGroup: String,
        context: LAContext,
        operations: KeychainOperations
    ) throws {
        if expectedRevision != .any {
            // R04 / R06: Verify ONLY the authoritative slot (`strict ?? remote`)
            // so conditional deletes also heal dual-slot residue cleanly.
            let strictAccount = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: .touchID)
            let remoteAccount = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: .unattended)
            let authoritative: VaultProviderSecretRecord?
            if let strictExisting = try readSlot(account: strictAccount, accessGroup: accessGroup, context: context, operations: operations) {
                authoritative = strictExisting
            } else {
                authoritative = try readSlot(account: remoteAccount, accessGroup: accessGroup, context: context, operations: operations)
            }
            if let authoritative {
                try verifyStoredRecordRevision(
                    authoritative,
                    expectedRevision: expectedRevision,
                    allowMissingOnExact: true,
                    pluginID: pluginID,
                    providerID: providerID
                )
            }
        }
        // R01: Always delete the weaker `.unattended` slot BEFORE `.touchID`
        // so a partial delete failure on a dual-slot entry never leaves only
        // the unattended slot behind (fail-closed).
        // R04: Report companion metadata cleanup failures explicitly while
        // keeping retries idempotent once the secret slots are gone.
        var firstMetaDeleteFailure: OSStatus?
        for policy in [VaultAccessPolicy.unattended, .touchID] {
            let account = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: policy)
            let status = deleteSlot(account: account, accessGroup: accessGroup, context: context, operations: operations)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw mapKeychainStatus(status)
            }
            let metaStatus = deleteMetaSlot(account: account, accessGroup: accessGroup, operations: operations)
            if metaStatus != errSecSuccess && metaStatus != errSecItemNotFound, firstMetaDeleteFailure == nil {
                firstMetaDeleteFailure = metaStatus
            }
        }
        if let firstMetaDeleteFailure {
            throw VaultError.partialCommit(
                "Deleted Keychain secret for \(pluginID)/\(providerID), but cleaning up its companion metadata failed (OSStatus \(firstMetaDeleteFailure)). Retry delete to complete cleanup."
            )
        }
    }

    static func interpretExistsStatus(_ status: OSStatus) throws -> Bool {
        switch status {
        case errSecSuccess,
             errSecInteractionNotAllowed:
            return true
        case errSecItemNotFound:
            return false
        default:
            throw mapKeychainStatus(status)
        }
    }

    static func storedPolicyThrowing(pluginID: String, providerID: String) throws -> VaultAccessPolicy? {
        let accessGroup = try requireAccessGroup()
        return try storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: .live)
    }

    static func storedRevisionStateThrowing(pluginID: String, providerID: String) throws -> VaultStoredRevisionState {
        let accessGroup = try requireAccessGroup()
        return try storedRevisionState(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: .live)
    }

    static func existsThrowing(pluginID: String, providerID: String) throws -> Bool {
        try storedPolicyThrowing(pluginID: pluginID, providerID: providerID) != nil
    }

    static func exists(pluginID: String, providerID: String) -> Bool {
        (try? existsThrowing(pluginID: pluginID, providerID: providerID)) ?? false
    }

    private static func mapKeychainStatus(_ status: OSStatus) -> VaultError {
        switch status {
        case errSecInteractionNotAllowed:
            .touchIDRequired("Mac is locked or unattended: confirm Touch ID on the Mac Host to unlock this pay-as-you-go API session.")
        case errSecUserCanceled,
             errSecAuthFailed:
            .userCancelled
        case errSecMissingEntitlement:
            .unavailable(.missingEntitlements)
        default:
            .keychainFailure(status)
        }
    }
}
