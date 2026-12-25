import CtrlxVaultProtocol
import Darwin
import Foundation

public struct ResolvedSubscriptionLaunch: Sendable, Equatable {
    public let plugin: ManagedAccountPlugin
    public let accountID: String
    public let alias: String
    public let configDirectory: URL
    public let usesDefaultDirectory: Bool
    public let providerID: String
    public let matchedProjectBinding: Bool
    /// `true` when this subscription launch came from an explicit selector
    /// (`-a` / `--provider`), a `--here` project binding, or an explicit
    /// registry `default_account_id`; `false` when falling back implicitly to
    /// untouched native CLI configuration (`R58`).
    public let isExplicitOrConfigured: Bool

    public init(
        plugin: ManagedAccountPlugin,
        accountID: String,
        alias: String,
        configDirectory: URL,
        usesDefaultDirectory: Bool,
        providerID: String,
        matchedProjectBinding: Bool = false,
        isExplicitOrConfigured: Bool = false
    ) {
        self.plugin = plugin
        self.accountID = accountID
        self.alias = alias
        self.configDirectory = configDirectory
        self.usesDefaultDirectory = usesDefaultDirectory
        self.providerID = providerID
        self.matchedProjectBinding = matchedProjectBinding
        self.isExplicitOrConfigured = isExplicitOrConfigured
    }
}

public struct AccountIdentityRefreshUpdate: Sendable, Equatable {
    public let id: String
    public let path: String
    public let hint: String?
    public let identityKey: String?
    public let verifiedAt: Date

    public init(
        id: String,
        path: String,
        hint: String?,
        identityKey: String?,
        verifiedAt: Date
    ) {
        self.id = id
        self.path = path
        self.hint = hint
        self.identityKey = identityKey
        self.verifiedAt = verifiedAt
    }
}

/// Single source of truth for managed official subscription accounts stored at
/// `~/.ctrlx/vault/accounts.json` (`0600`) with short isolated directories under
/// `~/.ctrlx/a/` (`0700`). Never stores credentials.
public struct AccountRegistry: Sendable {
    public static let defaultSlotID = "default"

    public let ctrlxRootDirectory: URL
    public let homeDirectory: URL

    public var vaultDirectory: URL {
        ctrlxRootDirectory.appendingPathComponent("vault", isDirectory: true)
    }

    public var accountsFileURL: URL {
        vaultDirectory.appendingPathComponent("accounts.json")
    }

    public var accountsLockFileURL: URL {
        vaultDirectory.appendingPathComponent("accounts.lock")
    }

    public var accountsRootDirectory: URL {
        ctrlxRootDirectory.appendingPathComponent("a", isDirectory: true)
    }

    public var codexCleanAPIDirectory: URL {
        accountsRootDirectory.appendingPathComponent("c-api", isDirectory: true)
    }

    public init(
        ctrlxRootDirectory: URL? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.homeDirectory = homeDirectory.standardizedFileURL
        self.ctrlxRootDirectory = (ctrlxRootDirectory ?? homeDirectory.appendingPathComponent(".ctrlx", isDirectory: true))
            .standardizedFileURL
    }

    public func load() throws -> ManagedAccountsStoreData {
        let fm = FileManager.default
        guard fm.fileExists(atPath: accountsFileURL.path) else {
            return ManagedAccountsStoreData()
        }
        let data = try Data(contentsOf: accountsFileURL)
        guard !data.isEmpty else { return ManagedAccountsStoreData() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ManagedAccountsStoreData.self, from: data)
    }

    public func save(_ store: ManagedAccountsStoreData) throws {
        try withFileLock {
            try saveUnlocked(store)
        }
    }

    private func saveUnlocked(_ store: ManagedAccountsStoreData) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: vaultDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(store)
        try data.write(to: accountsFileURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: accountsFileURL.path)
    }

    /// Acquires a cross-process advisory exclusive lock on `accounts.lock`
    /// around read-modify-write mutations so concurrent CLI/GUI updates never
    /// clobber one another.
    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        let fm = FileManager.default
        try fm.createDirectory(at: vaultDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(accountsLockFileURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw VaultError.processFailure("Failed to open account registry lock: \(String(cString: strerror(errno)))")
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw VaultError.processFailure("Failed to lock account registry: \(String(cString: strerror(errno)))")
        }
        return try body()
    }

    /// Resolves an identifier against `list`:
    /// - Valid scoped subscription Provider IDs (`openai:c1`, `anthropic:k1`,
    ///   `google:g1`) match ONLY immutable `$0.id == shortID` (zero alias
    ///   fallback, `R03`).
    /// - Plain identifiers match immutable ID first, then case-insensitive alias.
    private static func matchedIndex(
        in list: [ManagedAccountProfile],
        pluginID: String,
        identifier: String
    ) -> Int? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if case let .managed(shortID) = ManagedSubscriptionProviderID.parse(trimmed, pluginID: pluginID) {
            return list.firstIndex(where: { $0.id == shortID })
        }
        if let byID = list.firstIndex(where: { $0.id == trimmed || $0.providerID == trimmed }) {
            return byID
        }
        return list.firstIndex(where: { $0.alias.caseInsensitiveCompare(trimmed) == .orderedSame })
    }

    public func accounts(for pluginID: String) -> [ManagedAccountProfile] {
        (try? load().accounts[pluginID]) ?? []
    }

    public func allManagedRoots(for pluginID: String) -> [URL] {
        accounts(for: pluginID).map { URL(fileURLWithPath: $0.path, isDirectory: true).standardizedFileURL }
    }

    /// Maps standardized config directory path -> human-friendly alias for
    /// `DashboardAccount.configurationLabel` and status bar badges.
    public func aliasByPath(for pluginID: String) -> [String: String] {
        var map: [String: String] = [:]
        for account in accounts(for: pluginID) {
            let std = URL(fileURLWithPath: account.path).standardizedFileURL.path
            map[std] = account.alias
        }
        return map
    }

    public func account(pluginID: String, matching identifier: String) -> ManagedAccountProfile? {
        let list = accounts(for: pluginID)
        guard let index = Self.matchedIndex(in: list, pluginID: pluginID, identifier: identifier) else {
            return nil
        }
        return list[index]
    }

    /// Strict immutable-ID lookup (`R03`): matches ONLY `$0.id == id` with zero
    /// alias fallback, used whenever resolving scoped provider IDs (`openai:c1`,
    /// `anthropic:k1`, `google:g1`) so deleting an account can never redirect to
    /// another account whose alias matches the removed ID.
    public func accountByID(pluginID: String, id: String) -> ManagedAccountProfile? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return accounts(for: pluginID).first(where: { $0.id == trimmed })
    }

    public func validateAlias(_ alias: String) throws -> String {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            !trimmed.isEmpty,
            trimmed.count <= 64,
            trimmed.lowercased() != Self.defaultSlotID,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw VaultError.invalidAlias("Account alias must be 1–64 non-control characters and cannot be 'default'.")
        }
        return trimmed
    }

    /// Allocates a monotonically increasing, never-reused short ID
    /// (`c1`, `c2`, ... / `k1`, `k2`, ...), persists the incremented counter
    /// under the registry file lock, and creates its `0700` isolated directory
    /// after validating macOS `SUN_LEN`.
    public func allocateAccount(pluginID: String, alias rawAlias: String) throws -> ManagedAccountProfile {
        guard let plugin = ManagedAccountPlugin(rawValue: pluginID) else {
            throw VaultError.unsupportedPlugin(pluginID)
        }
        let alias = try validateAlias(rawAlias)
        return try withFileLock {
            var store = try load()
            let existing = store.accounts[pluginID] ?? []
            if existing.contains(where: { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }) {
                throw VaultError.duplicateAlias(alias)
            }

            let fm = FileManager.default
            try fm.createDirectory(at: accountsRootDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

            let usedIDs = Set(existing.map(\.id))
            let maxExistingNumber = existing.compactMap { Self.sequenceNumber(of: $0.id, prefix: plugin.shortIDPrefix) }.max() ?? 0
            var number = max(store.nextSequenceNumber[pluginID] ?? 1, maxExistingNumber + 1)
            var shortID = "\(plugin.shortIDPrefix)\(number)"
            var candidate = accountsRootDirectory.appendingPathComponent(shortID, isDirectory: true).standardizedFileURL
            while usedIDs.contains(shortID) || fm.fileExists(atPath: candidate.path) {
                number += 1
                shortID = "\(plugin.shortIDPrefix)\(number)"
                candidate = accountsRootDirectory.appendingPathComponent(shortID, isDirectory: true).standardizedFileURL
            }

            if plugin == .codex {
                try VaultLaunchSpec.validateCodexSocketPathLimit(candidate.path)
            }

            try fm.createDirectory(at: candidate, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            store.nextSequenceNumber[pluginID] = number + 1
            try saveUnlocked(store)
            return ManagedAccountProfile(
                id: shortID,
                pluginID: pluginID,
                alias: alias,
                path: candidate.path,
                createdAt: Date()
            )
        }
    }

    private static func sequenceNumber(of shortID: String, prefix: String) -> Int? {
        guard shortID.hasPrefix(prefix) else { return nil }
        return Int(shortID.dropFirst(prefix.count))
    }

    /// Compares two non-secret account identity keys (`<provider>:<workspace>:<emailOrUser>`).
    /// Matches exact keys, and also matches when one side lacks a workspace ID
    /// (`openai::<email>`) while both carry the same non-empty email — never
    /// conflating two different non-empty workspaces.
    public static func identityKeysMatch(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let lp = lhs.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        let rp = rhs.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard lp.count == 3, rp.count == 3, lp[0] == rp[0] else { return false }
        let lUser = String(lp[2]).lowercased()
        let rUser = String(rp[2]).lowercased()
        guard !lUser.isEmpty, lUser == rUser else { return false }
        let lWorkspace = String(lp[1])
        let rWorkspace = String(rp[1])
        if lWorkspace.isEmpty || rWorkspace.isEmpty {
            return true
        }
        return lWorkspace == rWorkspace
    }

    /// Checks whether `identityKey` collides with the default directory or any
    /// already-managed account for `pluginID`.
    public func checkDuplicateIdentity(
        pluginID: String,
        identityKey: String?,
        defaultIdentityKey: String? = nil,
        excludingShortID: String? = nil
    ) throws {
        guard let identityKey, !identityKey.isEmpty else { return }
        guard let plugin = ManagedAccountPlugin(rawValue: pluginID) else {
            throw VaultError.unsupportedPlugin(pluginID)
        }
        if let defaultIdentityKey, !defaultIdentityKey.isEmpty, Self.identityKeysMatch(defaultIdentityKey, identityKey) {
            throw VaultError.duplicateAccount(
                existingAlias: "Default",
                existingPath: plugin.defaultHomeDirectory(home: homeDirectory).path
            )
        }
        let existing = accounts(for: pluginID)
        if let match = existing.first(where: {
            guard $0.id != excludingShortID, let existingKey = $0.accountIdentityKey, !existingKey.isEmpty else { return false }
            return Self.identityKeysMatch(existingKey, identityKey)
        }) {
            throw VaultError.duplicateAccount(existingAlias: match.alias, existingPath: match.path)
        }
    }

    /// Persists a newly authenticated or updated managed account profile.
    public func registerAccount(
        _ profile: ManagedAccountProfile,
        defaultIdentityKey: String? = nil
    ) throws {
        guard let plugin = ManagedAccountPlugin(rawValue: profile.pluginID) else {
            throw VaultError.unsupportedPlugin(profile.pluginID)
        }
        _ = try validateAlias(profile.alias)
        if plugin == .codex {
            try VaultLaunchSpec.validateCodexSocketPathLimit(profile.path)
        }

        try withFileLock {
            var store = try load()
            var list = store.accounts[profile.pluginID] ?? []
            if let identityKey = profile.accountIdentityKey, !identityKey.isEmpty {
                if let defaultIdentityKey, !defaultIdentityKey.isEmpty, Self.identityKeysMatch(defaultIdentityKey, identityKey) {
                    throw VaultError.duplicateAccount(
                        existingAlias: "Default",
                        existingPath: plugin.defaultHomeDirectory(home: homeDirectory).path
                    )
                }
                if let match = list.first(where: {
                    guard $0.id != profile.id, let existingKey = $0.accountIdentityKey, !existingKey.isEmpty else { return false }
                    return Self.identityKeysMatch(existingKey, identityKey)
                }) {
                    throw VaultError.duplicateAccount(existingAlias: match.alias, existingPath: match.path)
                }
            }
            if list.contains(where: { $0.id != profile.id && $0.alias.caseInsensitiveCompare(profile.alias) == .orderedSame }) {
                throw VaultError.duplicateAlias(profile.alias)
            }
            if let seq = Self.sequenceNumber(of: profile.id, prefix: plugin.shortIDPrefix) {
                store.nextSequenceNumber[profile.pluginID] = max(store.nextSequenceNumber[profile.pluginID] ?? 1, seq + 1)
            }
            if let idx = list.firstIndex(where: { $0.id == profile.id }) {
                list[idx] = profile
            } else {
                list.append(profile)
            }
            store.accounts[profile.pluginID] = list
            try saveUnlocked(store)
        }
    }

    /// Merges out-of-lock login/identity probe results into the latest on-disk
    /// store without clobbering concurrent account additions, removals, renames,
    /// or default/binding changes.
    @discardableResult
    public func mergeVerifiedIdentities(
        pluginID: String,
        updates: [AccountIdentityRefreshUpdate]
    ) throws -> ManagedAccountsStoreData {
        try withFileLock {
            var store = try load()
            guard !updates.isEmpty else { return store }
            var list = store.accounts[pluginID] ?? []
            var changed = false
            for update in updates {
                let targetPath = URL(fileURLWithPath: update.path).standardizedFileURL.path
                guard let idx = list.firstIndex(where: {
                    $0.id == update.id && URL(fileURLWithPath: $0.path).standardizedFileURL.path == targetPath
                }) else {
                    continue
                }
                list[idx].lastVerifiedAt = update.verifiedAt
                if let hint = update.hint {
                    list[idx].accountHint = hint
                }
                if let identityKey = update.identityKey {
                    list[idx].accountIdentityKey = identityKey
                }
                changed = true
            }
            if changed {
                store.accounts[pluginID] = list
                try saveUnlocked(store)
            }
            return store
        }
    }

    /// Renames `alias` only by exact immutable account `id`. Never matches by alias.
    @discardableResult
    public func renameAccount(pluginID: String, id exactID: String, newAlias rawAlias: String) throws -> ManagedAccountProfile {
        let newAlias = try validateAlias(rawAlias)
        return try withFileLock {
            var store = try load()
            var list = store.accounts[pluginID] ?? []
            guard let index = list.firstIndex(where: { $0.id == exactID }) else {
                throw VaultError.notFound("Managed \(pluginID) account '\(exactID)' was not found.")
            }
            if list.contains(where: { $0.id != list[index].id && $0.alias.caseInsensitiveCompare(newAlias) == .orderedSame }) {
                throw VaultError.duplicateAlias(newAlias)
            }
            list[index].alias = newAlias
            store.accounts[pluginID] = list
            try saveUnlocked(store)
            return list[index]
        }
    }

    /// Renames `alias` only; NEVER renames or moves the underlying directory.
    /// Resolves `identifier` using ID/providerID-first precedence before alias.
    @discardableResult
    public func renameAccount(pluginID: String, identifier: String, newAlias rawAlias: String) throws -> ManagedAccountProfile {
        let newAlias = try validateAlias(rawAlias)
        return try withFileLock {
            var store = try load()
            var list = store.accounts[pluginID] ?? []
            guard let index = Self.matchedIndex(in: list, pluginID: pluginID, identifier: identifier) else {
                throw VaultError.notFound("Managed \(pluginID) account '\(identifier)' was not found.")
            }
            if list.contains(where: { $0.id != list[index].id && $0.alias.caseInsensitiveCompare(newAlias) == .orderedSame }) {
                throw VaultError.duplicateAlias(newAlias)
            }
            list[index].alias = newAlias
            store.accounts[pluginID] = list
            try saveUnlocked(store)
            return list[index]
        }
    }

    /// Removes a confirmed account strictly by immutable `id` (and optional
    /// verified `expectedPath`). Never deletes the directory unless
    /// `purgeDirectory == true`.
    @discardableResult
    public func removeAccount(
        pluginID: String,
        id exactID: String,
        expectedPath: String? = nil,
        purgeDirectory: Bool = false
    ) throws -> ManagedAccountProfile {
        let removed: ManagedAccountProfile = try withFileLock {
            var store = try load()
            var list = store.accounts[pluginID] ?? []
            guard let index = list.firstIndex(where: { $0.id == exactID }) else {
                throw VaultError.notFound("Managed \(pluginID) account '\(exactID)' was not found.")
            }
            if let expectedPath {
                let actualStd = URL(fileURLWithPath: list[index].path).standardizedFileURL.path
                let expectedStd = URL(fileURLWithPath: expectedPath).standardizedFileURL.path
                guard actualStd == expectedStd else {
                    throw VaultError.processFailure(
                        "Refusing to remove account '\(exactID)': directory changed from '\(expectedStd)' to '\(actualStd)'."
                    )
                }
            }
            let entry = list.remove(at: index)
            store.accounts[pluginID] = list
            if store.defaultAccountID[pluginID] == entry.id {
                store.defaultAccountID.removeValue(forKey: pluginID)
            }
            if var bindings = store.projectBindings[pluginID] {
                bindings = bindings.filter { $0.value != entry.id }
                store.projectBindings[pluginID] = bindings
            }
            try saveUnlocked(store)
            return entry
        }

        if purgeDirectory {
            let resolvedPath = URL(fileURLWithPath: removed.path).standardizedFileURL.path
            let expectedPrefix = accountsRootDirectory.standardizedFileURL.path + "/"
            guard resolvedPath.hasPrefix(expectedPrefix) else {
                throw VaultError.processFailure("Refusing to delete directory outside ~/.ctrlx/a/: \(resolvedPath)")
            }
            if let expectedPath {
                let expectedStd = URL(fileURLWithPath: expectedPath).standardizedFileURL.path
                guard resolvedPath == expectedStd else {
                    throw VaultError.processFailure("Refusing to delete unexpected directory '\(resolvedPath)'.")
                }
            }
            if FileManager.default.fileExists(atPath: resolvedPath) {
                try FileManager.default.removeItem(atPath: resolvedPath)
            }
        }
        return removed
    }

    /// Removes the account from `accounts.json` and clears default/project
    /// references. Resolves `identifier` with ID/providerID-first precedence.
    /// Never deletes the directory unless `purgeDirectory == true`.
    @discardableResult
    public func removeAccount(
        pluginID: String,
        identifier: String,
        purgeDirectory: Bool = false
    ) throws -> ManagedAccountProfile {
        let removed: ManagedAccountProfile = try withFileLock {
            var store = try load()
            var list = store.accounts[pluginID] ?? []
            guard let index = Self.matchedIndex(in: list, pluginID: pluginID, identifier: identifier) else {
                throw VaultError.notFound("Managed \(pluginID) account '\(identifier)' was not found.")
            }
            let entry = list.remove(at: index)
            store.accounts[pluginID] = list
            if store.defaultAccountID[pluginID] == entry.id {
                store.defaultAccountID.removeValue(forKey: pluginID)
            }
            if var bindings = store.projectBindings[pluginID] {
                bindings = bindings.filter { $0.value != entry.id }
                store.projectBindings[pluginID] = bindings
            }
            try saveUnlocked(store)
            return entry
        }

        if purgeDirectory {
            let resolvedPath = URL(fileURLWithPath: removed.path).standardizedFileURL.path
            let expectedPrefix = accountsRootDirectory.standardizedFileURL.path + "/"
            // Guard against purging arbitrary paths if accounts.json was hand-edited.
            guard resolvedPath.hasPrefix(expectedPrefix) else {
                throw VaultError.processFailure("Refusing to delete directory outside ~/.ctrlx/a/: \(resolvedPath)")
            }
            if FileManager.default.fileExists(atPath: resolvedPath) {
                try FileManager.default.removeItem(atPath: resolvedPath)
            }
        }
        return removed
    }

    public func clearDefaultAccount(pluginID: String) throws {
        guard ManagedAccountPlugin(rawValue: pluginID) != nil else {
            throw VaultError.unsupportedPlugin(pluginID)
        }
        try withFileLock {
            var store = try load()
            if store.defaultAccountID.removeValue(forKey: pluginID) != nil {
                try saveUnlocked(store)
            }
        }
    }

    /// Restores a previously captured `defaultAccountID[pluginID]` (or removes
    /// the entry when `previousAccountID == nil`). Used to roll back the first
    /// write if the paired plugin `settings.json` write fails.
    public func restoreDefaultAccount(pluginID: String, previousAccountID: String?) throws {
        guard ManagedAccountPlugin(rawValue: pluginID) != nil else {
            throw VaultError.unsupportedPlugin(pluginID)
        }
        try withFileLock {
            var store = try load()
            if let previousAccountID, !previousAccountID.isEmpty {
                store.defaultAccountID[pluginID] = previousAccountID
            } else {
                store.defaultAccountID.removeValue(forKey: pluginID)
            }
            try saveUnlocked(store)
        }
    }

    public func setDefaultAccount(pluginID: String, identifier: String) throws {
        guard ManagedAccountPlugin(rawValue: pluginID) != nil else {
            throw VaultError.unsupportedPlugin(pluginID)
        }
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        try withFileLock {
            var store = try load()
            if trimmed.lowercased() == Self.defaultSlotID {
                store.defaultAccountID[pluginID] = Self.defaultSlotID
                try saveUnlocked(store)
                return
            }
            let list = store.accounts[pluginID] ?? []
            guard let idx = Self.matchedIndex(in: list, pluginID: pluginID, identifier: trimmed) else {
                throw VaultError.notFound("Managed \(pluginID) account '\(trimmed)' was not found.")
            }
            store.defaultAccountID[pluginID] = list[idx].id
            try saveUnlocked(store)
        }
    }

    public func bindProject(pluginID: String, directory: String, identifier: String) throws {
        guard ManagedAccountPlugin(rawValue: pluginID) != nil else {
            throw VaultError.unsupportedPlugin(pluginID)
        }
        let normalizedDir = URL(fileURLWithPath: directory).standardizedFileURL.path
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        try withFileLock {
            var store = try load()
            let resolvedID: String
            if trimmed.lowercased() == Self.defaultSlotID {
                resolvedID = Self.defaultSlotID
            } else {
                let list = store.accounts[pluginID] ?? []
                guard let idx = Self.matchedIndex(in: list, pluginID: pluginID, identifier: trimmed) else {
                    throw VaultError.notFound("Managed \(pluginID) account '\(trimmed)' was not found.")
                }
                resolvedID = list[idx].id
            }
            var bindings = store.projectBindings[pluginID] ?? [:]
            bindings[normalizedDir] = resolvedID
            store.projectBindings[pluginID] = bindings
            try saveUnlocked(store)
        }
    }

    /// Distinguishes Provider ID resolution (`--provider`, Host/GUI launch
    /// selectors where `"openai"`/`"anthropic"` and `"openai:c1"` are Provider IDs)
    /// from managed account identifier resolution (`-a/--account`, `account use`,
    /// where `"default"` selects the built-in directory and all other strings
    /// follow `matchedIndex` — short ID / full provider ID / case-insensitive alias).
    public enum ExplicitSelectorKind: Sendable, Equatable {
        case providerID
        case accountIdentifier
    }

    /// Resolves launch subscription target in strict precedence order:
    /// explicit selector > longest-prefix project binding > plugin default >
    /// original CLI default (`~/.codex` / `~/.claude`).
    public func resolveLaunchTarget(
        pluginID: String,
        explicitSelector: String? = nil,
        explicitSelectorKind: ExplicitSelectorKind = .providerID,
        workingDirectory: String? = nil
    ) throws -> ResolvedSubscriptionLaunch {
        guard let plugin = ManagedAccountPlugin(rawValue: pluginID) else {
            throw VaultError.unsupportedPlugin(pluginID)
        }
        let store = try load()

        func makeResult(
            for accountID: String,
            matchedProjectBinding: Bool = false,
            isExplicitOrConfigured: Bool = false
        ) throws -> ResolvedSubscriptionLaunch {
            if accountID == Self.defaultSlotID {
                return ResolvedSubscriptionLaunch(
                    plugin: plugin,
                    accountID: Self.defaultSlotID,
                    alias: "Default",
                    configDirectory: plugin.defaultHomeDirectory(home: homeDirectory),
                    usesDefaultDirectory: true,
                    providerID: plugin.builtInProviderID,
                    matchedProjectBinding: matchedProjectBinding,
                    isExplicitOrConfigured: isExplicitOrConfigured
                )
            }
            guard let matched = (store.accounts[pluginID] ?? []).first(where: { $0.id == accountID }) else {
                throw VaultError.notFound("Managed \(plugin.displayName) account '\(accountID)' no longer exists.")
            }
            return ResolvedSubscriptionLaunch(
                plugin: plugin,
                accountID: matched.id,
                alias: matched.alias,
                configDirectory: URL(fileURLWithPath: matched.path, isDirectory: true).standardizedFileURL,
                usesDefaultDirectory: false,
                providerID: ManagedSubscriptionProviderID.make(plugin: plugin, shortID: matched.id),
                matchedProjectBinding: matchedProjectBinding,
                isExplicitOrConfigured: isExplicitOrConfigured
            )
        }

        if let explicitSelector, !explicitSelector.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = explicitSelector.trimmingCharacters(in: .whitespacesAndNewlines)
            let list = store.accounts[pluginID] ?? []
            switch explicitSelectorKind {
            case .accountIdentifier:
                if trimmed.lowercased() == Self.defaultSlotID {
                    return try makeResult(for: Self.defaultSlotID, isExplicitOrConfigured: true)
                }
                if let idx = Self.matchedIndex(in: list, pluginID: pluginID, identifier: trimmed) {
                    return try makeResult(for: list[idx].id, isExplicitOrConfigured: true)
                }
                throw VaultError.notFound("Managed \(plugin.displayName) account '\(trimmed)' was not found.")
            case .providerID:
                if trimmed.lowercased() == Self.defaultSlotID
                    || trimmed == plugin.builtInProviderID
                    || (plugin == .antigravity && trimmed == "cli") {
                    return try makeResult(for: Self.defaultSlotID, isExplicitOrConfigured: true)
                }
                if case let .managed(shortID) = ManagedSubscriptionProviderID.parse(trimmed, pluginID: pluginID) {
                    return try makeResult(for: shortID, isExplicitOrConfigured: true)
                }
                if let idx = Self.matchedIndex(in: list, pluginID: pluginID, identifier: trimmed) {
                    return try makeResult(for: list[idx].id, isExplicitOrConfigured: true)
                }
                throw VaultError.notFound("Managed \(plugin.displayName) account '\(trimmed)' was not found.")
            }
        }

        if let workingDirectory, !workingDirectory.isEmpty, let bindings = store.projectBindings[pluginID], !bindings.isEmpty {
            let normalizedWorkdir = URL(fileURLWithPath: workingDirectory).standardizedFileURL.path
            let bestMatch = bindings
                .filter { dir, _ in
                    normalizedWorkdir == dir || normalizedWorkdir.hasPrefix(dir.hasSuffix("/") ? dir : dir + "/")
                }
                .max { $0.key.count < $1.key.count }
            if let bestMatch {
                if let resolved = try? makeResult(for: bestMatch.value, matchedProjectBinding: true, isExplicitOrConfigured: true) {
                    return resolved
                }
            }
        }

        if let defaultID = store.defaultAccountID[pluginID], !defaultID.isEmpty {
            if let resolved = try? makeResult(for: defaultID, isExplicitOrConfigured: true) {
                return resolved
            }
        }

        return try makeResult(for: Self.defaultSlotID, isExplicitOrConfigured: false)
    }

    /// Ensures the clean `~/.ctrlx/a/c-api` directory exists for new Codex
    /// custom-API sessions (without any official `auth.json`).
    public func ensureCleanCodexAPIDirectory() throws -> URL {
        let dir = codexCleanAPIDirectory
        try VaultLaunchSpec.validateCodexSocketPathLimit(dir.path)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }
}
