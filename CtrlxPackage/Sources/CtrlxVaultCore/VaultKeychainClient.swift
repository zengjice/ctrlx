import CtrlxVaultProtocol
import Dependencies
import DependenciesMacros
import Foundation
import LocalAuthentication
import Security

/// Encapsulates macOS Data Protection Keychain operations with `.userPresence`
/// (Touch ID / Apple Watch / device password) enforcement for `CtrlXVault.app`.
@DependencyClient
public struct VaultKeychainClient: Sendable {
    public var capabilityStatus: @Sendable () -> VaultCapabilityStatus = {
        .unavailable(reason: .missingProvisioningProfile)
    }

    public var store: @Sendable (_ record: VaultProviderSecretRecord, _ promptReason: String) async throws -> Void
    public var load: @Sendable (_ pluginID: String, _ providerID: String, _ promptReason: String) async throws -> VaultProviderSecretRecord
    public var delete: @Sendable (_ pluginID: String, _ providerID: String, _ promptReason: String) async throws -> Void
    public var exists: @Sendable (_ pluginID: String, _ providerID: String) -> Bool = { _, _ in false }
    /// Throwing non-prompting existence check that distinguishes confirmed
    /// absence (`errSecItemNotFound` -> `false`) from transient Keychain
    /// unavailability (`errSecNotAvailable` -> throws `VaultError`, `R23`).
    public var existsThrowing: @Sendable (_ pluginID: String, _ providerID: String) throws -> Bool = { _, _ in false }
}

public extension VaultKeychainClient {
    static func inMemory(
        capability: VaultCapabilityStatus = .available(accessGroup: "TESTTEAM.com.gravtice.ctrlx.vault", teamID: "TESTTEAM"),
        requirePresenceResult: Result<Void, VaultError> = .success(())
    ) -> VaultKeychainClient {
        let backing = InMemoryVaultStore(capability: capability, presenceResult: requirePresenceResult)
        return VaultKeychainClient(
            capabilityStatus: { backing.capability },
            store: { record, _ in
                try await backing.store(record)
            },
            load: { pluginID, providerID, _ in
                try await backing.load(pluginID: pluginID, providerID: providerID)
            },
            delete: { pluginID, providerID, _ in
                try await backing.delete(pluginID: pluginID, providerID: providerID)
            },
            exists: { pluginID, providerID in
                backing.existsSync(pluginID: pluginID, providerID: providerID)
            },
            existsThrowing: { pluginID, providerID in
                try backing.existsThrowingSync(pluginID: pluginID, providerID: providerID)
            }
        )
    }
}

private final class InMemoryVaultStore: @unchecked Sendable {
    let capability: VaultCapabilityStatus
    private let presenceResult: Result<Void, VaultError>
    private let lock = NSLock()
    private var records: [String: VaultProviderSecretRecord] = [:]

    init(capability: VaultCapabilityStatus, presenceResult: Result<Void, VaultError>) {
        self.capability = capability
        self.presenceResult = presenceResult
    }

    private func key(_ pluginID: String, _ providerID: String) -> String {
        VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID)
    }

    func store(_ record: VaultProviderSecretRecord) async throws {
        guard case .available = capability else {
            if case let .unavailable(reason) = capability {
                throw VaultError.unavailable(reason)
            }
            throw VaultError.unavailable(.missingProvisioningProfile)
        }
        try presenceResult.get()
        let normalizedURL = try VaultLaunchSpec.normalizedBaseURLString(record.allowedBaseUrl)
        let normalized = VaultProviderSecretRecord(
            version: record.version,
            pluginID: record.pluginID,
            providerID: record.providerID,
            allowedBaseUrl: normalizedURL,
            authHeader: record.authHeader,
            secret: record.secret
        )
        lock.withLock {
            records[key(record.pluginID, record.providerID)] = normalized
        }
    }

    func load(pluginID: String, providerID: String) async throws -> VaultProviderSecretRecord {
        guard case .available = capability else {
            if case let .unavailable(reason) = capability {
                throw VaultError.unavailable(reason)
            }
            throw VaultError.unavailable(.missingProvisioningProfile)
        }
        try presenceResult.get()
        let found = lock.withLock { records[key(pluginID, providerID)] }
        guard let found else {
            throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
        }
        return found
    }

    func delete(pluginID: String, providerID: String) async throws {
        guard case .available = capability else {
            if case let .unavailable(reason) = capability {
                throw VaultError.unavailable(reason)
            }
            throw VaultError.unavailable(.missingProvisioningProfile)
        }
        try presenceResult.get()
        lock.withLock {
            _ = records.removeValue(forKey: key(pluginID, providerID))
        }
    }

    func existsSync(pluginID: String, providerID: String) -> Bool {
        lock.withLock {
            records[key(pluginID, providerID)] != nil
        }
    }

    func existsThrowingSync(pluginID: String, providerID: String) throws -> Bool {
        guard case .available = capability else {
            if case let .unavailable(reason) = capability {
                throw VaultError.unavailable(reason)
            }
            throw VaultError.unavailable(.missingProvisioningProfile)
        }
        return existsSync(pluginID: pluginID, providerID: providerID)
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
                try await LiveVaultKeychain.store(record, promptReason: reason)
            },
            load: { pluginID, providerID, reason in
                try await LiveVaultKeychain.load(pluginID: pluginID, providerID: providerID, promptReason: reason)
            },
            delete: { pluginID, providerID, reason in
                try await LiveVaultKeychain.delete(pluginID: pluginID, providerID: providerID, promptReason: reason)
            },
            exists: { pluginID, providerID in
                LiveVaultKeychain.exists(pluginID: pluginID, providerID: providerID)
            },
            existsThrowing: { pluginID, providerID in
                try LiveVaultKeychain.existsThrowing(pluginID: pluginID, providerID: providerID)
            }
        )
    }
}

enum LiveVaultKeychain {
    struct KeychainOperations: Sendable {
        let update: @Sendable (_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus
        let add: @Sendable (_ query: CFDictionary) -> OSStatus

        static let live = Self(
            update: { query, attributes in
                SecItemUpdate(query, attributes)
            },
            add: { query in
                SecItemAdd(query, nil)
            }
        )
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

    static func store(_ record: VaultProviderSecretRecord, promptReason: String) async throws {
        let accessGroup = try requireAccessGroup()
        // Require explicit human confirmation before adding or overwriting.
        let context = try await evaluateOwnerPresence(reason: promptReason)
        try storeAuthenticated(
            record,
            accessGroup: accessGroup,
            context: context,
            operations: .live
        )
    }

    /// Performs atomic in-place `SecItemUpdate` first so an existing secret is
    /// never deleted prior to replacement. Falls back to `SecItemAdd` strictly
    /// when `errSecItemNotFound` is returned.
    static func storeAuthenticated(
        _ record: VaultProviderSecretRecord,
        accessGroup: String,
        context: LAContext,
        operations: KeychainOperations
    ) throws {
        let normalizedURL = try VaultLaunchSpec.normalizedBaseURLString(record.allowedBaseUrl)
        let canonical = VaultProviderSecretRecord(
            version: VaultProviderSecretRecord.currentVersion,
            pluginID: record.pluginID,
            providerID: record.providerID,
            allowedBaseUrl: normalizedURL,
            authHeader: record.authHeader,
            secret: record.secret
        )
        let payload = try JSONEncoder().encode(canonical)

        var acError: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            .userPresence,
            &acError
        ) else {
            throw VaultError.keychainFailure(errSecParam)
        }

        let account = VaultLaunchSpec.keychainAccount(pluginID: record.pluginID, providerID: record.providerID)
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: VaultLaunchSpec.keychainService,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationContext as String: context,
        ]
        let attributesToUpdate: [String: Any] = [
            kSecAttrAccessControl as String: accessControl,
            kSecValueData as String: payload,
        ]
        let updateStatus = operations.update(matchQuery as CFDictionary, attributesToUpdate as CFDictionary)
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
            kSecAttrService as String: VaultLaunchSpec.keychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessControl as String: accessControl,
            kSecUseAuthenticationContext as String: context,
            kSecValueData as String: payload,
        ]
        let addStatus = operations.add(addQuery as CFDictionary)
        guard addStatus == errSecSuccess else {
            throw mapKeychainStatus(addStatus)
        }
    }

    static func load(pluginID: String, providerID: String, promptReason: String) async throws -> VaultProviderSecretRecord {
        let accessGroup = try requireAccessGroup()
        let account = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID)
        let context = try await evaluateOwnerPresence(reason: promptReason)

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
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            throw VaultError.notFound("No CtrlXVault credential stored for \(pluginID)/\(providerID).")
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw mapKeychainStatus(status)
        }
        return try JSONDecoder().decode(VaultProviderSecretRecord.self, from: data)
    }

    static func delete(pluginID: String, providerID: String, promptReason: String) async throws {
        let accessGroup = try requireAccessGroup()
        let account = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID)
        let context = try await evaluateOwnerPresence(reason: promptReason)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: VaultLaunchSpec.keychainService,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationContext as String: context,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw mapKeychainStatus(status)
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

    static func existsThrowing(pluginID: String, providerID: String) throws -> Bool {
        guard case let .available(accessGroup, _) = capabilityStatus() else {
            if case let .unavailable(reason) = capabilityStatus() {
                throw VaultError.unavailable(reason)
            }
            throw VaultError.unavailable(.missingProvisioningProfile)
        }
        let account = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID)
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
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return try interpretExistsStatus(status)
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
