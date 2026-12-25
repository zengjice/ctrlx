import CtrlxVaultProtocol
import Dependencies
import DependenciesMacros
import Foundation

/// Injectable client for reading managed official subscription accounts from
/// `~/.ctrlx/vault/accounts.json`. Defaults to an empty in-memory test value
/// so unit tests never observe the developer's local home directory.
@DependencyClient
public struct AccountRegistryClient: Sendable {
    public var accounts: @Sendable (_ pluginID: String) -> [ManagedAccountProfile] = { _ in [] }
    public var allManagedRoots: @Sendable (_ pluginID: String) -> [URL] = { _ in [] }
    public var aliasByPath: @Sendable (_ pluginID: String) -> [String: String] = { _ in [:] }
    public var account: @Sendable (_ pluginID: String, _ matching: String) -> ManagedAccountProfile? = { _, _ in nil }
    public var accountByID: @Sendable (_ pluginID: String, _ id: String) -> ManagedAccountProfile? = { _, _ in nil }
    public var defaultAccountID: @Sendable (_ pluginID: String) -> String? = { _ in nil }
    public var setDefaultAccount: @Sendable (_ pluginID: String, _ identifier: String) throws -> Void = { _, _ in }
    public var clearDefaultAccount: @Sendable (_ pluginID: String) throws -> Void = { _ in }
    public var resolveLaunchTarget: @Sendable (
        _ pluginID: String,
        _ explicitSelector: String?,
        _ workingDirectory: String?
    ) throws -> ResolvedSubscriptionLaunch? = { _, _, _ in nil }
    public var ensureCleanCodexAPIDirectory: @Sendable () throws -> URL = {
        FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-test-c-api", isDirectory: true)
    }
    public var existingCleanCodexAPIDirectory: @Sendable () -> URL? = { nil }
    public var accountsRootDirectory: @Sendable () -> URL = {
        AccountRegistry().accountsRootDirectory
    }
}

extension AccountRegistryClient: DependencyKey {
    public static let liveValue = Self(
        accounts: { pluginID in
            AccountRegistry().accounts(for: pluginID)
        },
        allManagedRoots: { pluginID in
            AccountRegistry().allManagedRoots(for: pluginID)
        },
        aliasByPath: { pluginID in
            AccountRegistry().aliasByPath(for: pluginID)
        },
        account: { pluginID, matching in
            AccountRegistry().account(pluginID: pluginID, matching: matching)
        },
        accountByID: { pluginID, id in
            AccountRegistry().accountByID(pluginID: pluginID, id: id)
        },
        defaultAccountID: { pluginID in
            (try? AccountRegistry().load().defaultAccountID[pluginID])
        },
        setDefaultAccount: { pluginID, identifier in
            try AccountRegistry().setDefaultAccount(pluginID: pluginID, identifier: identifier)
        },
        clearDefaultAccount: { pluginID in
            try AccountRegistry().clearDefaultAccount(pluginID: pluginID)
        },
        resolveLaunchTarget: { pluginID, explicitSelector, workingDirectory in
            let registry = AccountRegistry()
            let store = try registry.load()
            let hasAccounts = !(store.accounts[pluginID] ?? []).isEmpty
            let hasBindings = !(store.projectBindings[pluginID] ?? [:]).isEmpty
            let hasExplicitDefault = store.defaultAccountID[pluginID] != nil
            let hasExplicit = explicitSelector != nil
            guard hasExplicit || hasAccounts || hasBindings || hasExplicitDefault else { return nil }
            let target = try registry.resolveLaunchTarget(
                pluginID: pluginID,
                explicitSelector: explicitSelector,
                workingDirectory: workingDirectory
            )
            // Preserve explicit selections, explicit project bindings, AND an
            // explicitly saved global default (including built-in "default").
            // Only return nil when resolution silently fell back with no saved default.
            if !hasExplicit && !target.matchedProjectBinding && !hasExplicitDefault && target.usesDefaultDirectory {
                return nil
            }
            return target
        },
        ensureCleanCodexAPIDirectory: {
            try AccountRegistry().ensureCleanCodexAPIDirectory()
        },
        existingCleanCodexAPIDirectory: {
            let dir = AccountRegistry().codexCleanAPIDirectory
            return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
        },
        accountsRootDirectory: {
            AccountRegistry().accountsRootDirectory
        }
    )

    public static let testValue = Self(
        accounts: { _ in [] },
        allManagedRoots: { _ in [] },
        aliasByPath: { _ in [:] },
        account: { _, _ in nil },
        accountByID: { _, _ in nil },
        defaultAccountID: { _ in nil },
        setDefaultAccount: { _, _ in },
        clearDefaultAccount: { _ in },
        resolveLaunchTarget: { _, _, _ in nil },
        ensureCleanCodexAPIDirectory: {
            FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-test-c-api", isDirectory: true)
        },
        existingCleanCodexAPIDirectory: { nil },
        accountsRootDirectory: {
            FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-test-a", isDirectory: true)
        }
    )

    public static func backed(by registry: AccountRegistry) -> Self {
        Self(
            accounts: { registry.accounts(for: $0) },
            allManagedRoots: { registry.allManagedRoots(for: $0) },
            aliasByPath: { registry.aliasByPath(for: $0) },
            account: { registry.account(pluginID: $0, matching: $1) },
            accountByID: { registry.accountByID(pluginID: $0, id: $1) },
            defaultAccountID: { try? registry.load().defaultAccountID[$0] },
            setDefaultAccount: { try registry.setDefaultAccount(pluginID: $0, identifier: $1) },
            clearDefaultAccount: { try registry.clearDefaultAccount(pluginID: $0) },
            resolveLaunchTarget: { pluginID, explicitSelector, workingDirectory in
                let store = try registry.load()
                let hasAccounts = !(store.accounts[pluginID] ?? []).isEmpty
                let hasBindings = !(store.projectBindings[pluginID] ?? [:]).isEmpty
                let hasExplicitDefault = store.defaultAccountID[pluginID] != nil
                guard explicitSelector != nil || hasAccounts || hasBindings || hasExplicitDefault else { return nil }
                let target = try registry.resolveLaunchTarget(
                    pluginID: pluginID,
                    explicitSelector: explicitSelector,
                    workingDirectory: workingDirectory
                )
                if explicitSelector == nil && !target.matchedProjectBinding && !hasExplicitDefault && target.usesDefaultDirectory {
                    return nil
                }
                return target
            },
            ensureCleanCodexAPIDirectory: {
                try registry.ensureCleanCodexAPIDirectory()
            },
            existingCleanCodexAPIDirectory: {
                let dir = registry.codexCleanAPIDirectory
                return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
            },
            accountsRootDirectory: {
                registry.accountsRootDirectory
            }
        )
    }
}

/// Injectable client for non-secret CtrlXVault provider binding metadata.
@DependencyClient
public struct VaultMetadataClient: Sendable {
    public var list: @Sendable () -> [VaultProviderMetadata] = { [] }
    public var metadata: @Sendable (_ pluginID: String, _ providerID: String) -> VaultProviderMetadata? = { _, _ in nil }
    /// Throwing variant (`R05`): distinguishes confirmed absence (`nil`) from a
    /// corrupt or unreadable `providers.json` index so auth/launch paths fail
    /// closed rather than silently falling back to legacy Keychain secrets.
    public var metadataThrowing: @Sendable (_ pluginID: String, _ providerID: String) throws -> VaultProviderMetadata? = { _, _ in nil }
}

extension VaultMetadataClient: DependencyKey {
    public static let liveValue = Self(
        list: { (try? VaultMetadataStore().list()) ?? [] },
        metadata: { pluginID, providerID in
            VaultMetadataStore().metadata(pluginID: pluginID, providerID: providerID)
        },
        metadataThrowing: { pluginID, providerID in
            try VaultMetadataStore().metadataThrowing(pluginID: pluginID, providerID: providerID)
        }
    )

    public static let testValue = Self(
        list: { [] },
        metadata: { _, _ in nil },
        metadataThrowing: { _, _ in nil }
    )

    public static func backed(by store: VaultMetadataStore) -> Self {
        Self(
            list: { (try? store.list()) ?? [] },
            metadata: { store.metadata(pluginID: $0, providerID: $1) },
            metadataThrowing: { try store.metadataThrowing(pluginID: $0, providerID: $1) }
        )
    }
}
