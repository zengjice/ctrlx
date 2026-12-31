#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import AntigravityPluginCore
    import ClaudeCodePluginCore
    import CodexPluginCore
    import CtrlxCore
    import CtrlxEncryption
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import CtrlxVaultCore
    import CtrlxVaultProtocol
    import Darwin
    import Dependencies
    import Dispatch
    import Foundation

    /// Watches `~/.ctrlx/vault/` AND `~/.ctrlx/a/` for external CLI mutations
    /// (`accounts.json`, `providers.json`, and newly created `c-api` / account
    /// directories) via lightweight `DispatchSourceFileSystemObject`s so
    /// Watchers, hooks, provider lists, and connected Viewers stay in sync
    /// without restarting CtrlX.
    final package class VaultDirectoryWatcher: @unchecked Sendable {
        private let directoryURLs: [URL]
        private let queue = DispatchQueue(label: "com.gravtice.ctrlx.vault.dir-watcher")
        private let onChange: @Sendable () -> Void
        private var watched: [(fd: CInt, source: DispatchSourceFileSystemObject)] = []
        private var pendingWorkItem: DispatchWorkItem?
        private let debounceInterval: TimeInterval

        package init(
            directoryURL: URL,
            debounceInterval: TimeInterval = 0.15,
            onChange: @escaping @Sendable () -> Void
        ) {
            self.directoryURLs = [directoryURL]
            self.debounceInterval = debounceInterval
            self.onChange = onChange
        }

        package init(
            directoryURLs: [URL] = [AccountRegistry().vaultDirectory, AccountRegistry().accountsRootDirectory],
            debounceInterval: TimeInterval = 0.15,
            onChange: @escaping @Sendable () -> Void
        ) {
            self.directoryURLs = directoryURLs
            self.debounceInterval = debounceInterval
            self.onChange = onChange
        }

        package func start() {
            queue.async { [weak self] in
                guard let self, self.watched.isEmpty else { return }
                for dirURL in self.directoryURLs {
                    try? FileManager.default.createDirectory(
                        at: dirURL,
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                    let fd = open(dirURL.path, O_EVTONLY)
                    guard fd >= 0 else { continue }
                    let source = DispatchSource.makeFileSystemObjectSource(
                        fileDescriptor: fd,
                        eventMask: [.write, .rename, .delete, .attrib, .extend],
                        queue: self.queue
                    )
                    source.setEventHandler { [weak self] in
                        self?.scheduleNotify()
                    }
                    source.setCancelHandler {
                        close(fd)
                    }
                    self.watched.append((fd: fd, source: source))
                    source.resume()
                }
            }
        }

        private func scheduleNotify() {
            pendingWorkItem?.cancel()
            let callback = onChange
            let item = DispatchWorkItem {
                callback()
            }
            pendingWorkItem = item
            queue.asyncAfter(deadline: .now() + debounceInterval, execute: item)
        }

        package func stop() {
            queue.sync {
                pendingWorkItem?.cancel()
                pendingWorkItem = nil
                for entry in watched {
                    entry.source.cancel()
                }
                watched.removeAll()
            }
        }
    }

    /// Serializes and coalesces overlapping forced dashboard refreshes so a
    /// second trigger (e.g. directory watcher firing while a GUI refresh is in
    /// flight) never cancels the running query or gets dropped by `isRefreshing`.
    @MainActor
    final package class DashboardRefreshCoalescer {
        private var inFlightTask: Task<Void, Never>?
        private var hasPending = false
        private var pendingForce = false
        private var pendingAllPlugins = false
        private var pendingPluginIDs: Set<String> = []

        package func run(
            force: Bool,
            pluginIDs: Set<String>?,
            operation: @escaping @MainActor (_ force: Bool, _ pluginIDs: Set<String>?) async -> Void
        ) async {
            if inFlightTask != nil {
                hasPending = true
                pendingForce = pendingForce || force
                if let pluginIDs {
                    if !pendingAllPlugins {
                        pendingPluginIDs.formUnion(pluginIDs)
                    }
                } else {
                    pendingAllPlugins = true
                    pendingPluginIDs.removeAll()
                }
                while let active = inFlightTask {
                    await active.value
                }
                return
            }

            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                var nextForce = force
                var nextPluginIDs = pluginIDs
                while true {
                    await operation(nextForce, nextPluginIDs)
                    guard self.hasPending else { break }
                    nextForce = self.pendingForce
                    nextPluginIDs = self.pendingAllPlugins ? nil : self.pendingPluginIDs
                    self.hasPending = false
                    self.pendingForce = false
                    self.pendingAllPlugins = false
                    self.pendingPluginIDs.removeAll()
                }
                self.inFlightTask = nil
            }
            inFlightTask = task
            await task.value
        }
    }

    /// Non-secret account/provider status badge displayed in `AgentModelStatusBar`
    /// and surfaced via `agent.inspect` / `APIPaneInfo`. Never contains secrets.
    package struct ActivePaneAccountBadge: Equatable, Sendable {
        package let label: String
        package let detail: String
        package let isVault: Bool
        package let isLegacyAPI: Bool
        package let providerID: String?
    }

    /// Lightweight per-runtime cache so SwiftUI re-renders of `AgentModelStatusBar`
    /// never invoke `KERN_PROCARGS2` sysctl on every tick.
    @MainActor
    final package class PaneAccountIdentityCache {
        private var entries: [String: (providerID: String?, configRoot: String?)] = [:]

        package func lookup(runtimeID: String, processID: String, pluginID: String) -> (providerID: String?, configRoot: String?) {
            if let cached = entries[runtimeID] {
                return cached
            }
            let parsed = readProcessProviderAndRoot(processID: processID, pluginID: pluginID)
            if parsed.providerID != nil || parsed.configRoot != nil {
                entries[runtimeID] = parsed
                if entries.count > 256 {
                    entries.removeAll(keepingCapacity: true)
                    entries[runtimeID] = parsed
                }
            }
            return parsed
        }

        private func readProcessProviderAndRoot(processID: String, pluginID: String) -> (providerID: String?, configRoot: String?) {
            guard let pid = Int32(processID) else { return (nil, nil) }
            var mib = [CTL_KERN, KERN_PROCARGS2, pid]
            var length = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 4, length <= 2 * 1_024 * 1_024 else {
                return (nil, nil)
            }
            var bytes = [UInt8](repeating: 0, count: length)
            guard sysctl(&mib, UInt32(mib.count), &bytes, &length, nil, 0) == 0 else {
                return (nil, nil)
            }
            guard let parsed = try? WorkspaceAgentProcessArguments.parse(Data(bytes.prefix(length))) else {
                return (nil, nil)
            }
            let rootKey: String = switch pluginID {
            case ClaudeCodePluginCore.pluginID: "CLAUDE_CONFIG_DIR"
            case AntigravityPluginCore.pluginID: "ANTIGRAVITY_GEMINI_DIR"
            default: "CODEX_HOME"
            }
            return (parsed.providerID, parsed.configurationRoots[rootKey])
        }
    }

    extension AppCoordinator {
        private static let paneAccountCache = PaneAccountIdentityCache()

        // MARK: - Managed Subscription Account Queries & Mutations

        package func managedAccounts(for pluginID: String) -> [ManagedAccountProfile] {
            _ = pluginSettingsRevision
            return accountRegistryClient.accounts(pluginID)
        }

        package func managedAccountDefaultID(for pluginID: String) -> String {
            _ = pluginSettingsRevision
            return accountRegistryClient.defaultAccountID(pluginID) ?? AccountRegistry.defaultSlotID
        }

        package func vaultCapabilityStatus() async -> VaultCapabilityStatus {
            @Dependency(VaultHelperClient.self) var helper
            return await helper.status()
        }

        package func vaultProviderMetadata(pluginID: String, providerID: String) -> VaultProviderMetadata? {
            _ = pluginSettingsRevision
            return vaultMetadataClient.metadata(pluginID, providerID)
        }

        package func isVaultPolicyOutOfSync(pluginID: String, providerID: String) -> Bool {
            _ = pluginSettingsRevision
            return vaultPolicyMismatches["\(pluginID).\(providerID)"] != nil
        }

        package func vaultPolicySyncEntry(pluginID: String, providerID: String) -> VaultPolicySyncEntry? {
            _ = pluginSettingsRevision
            return vaultPolicySyncEntries["\(pluginID).\(providerID)"]
        }

        /// CAS expectations captured from the latest Settings load/refresh
        /// snapshot for standalone Vault policy switches (e.g. standalone
        /// Antigravity `gemini`), enabling `pending` dual-write recovery while
        /// still rejecting concurrent CLI replacements (`R05` / `R06` / `R09`).
        package struct StandaloneVaultSwitchExpectations: Equatable {
            package let targetPolicy: VaultAccessPolicy
            package let expectedRevision: VaultRevisionExpectation
            package let expectedKeychainRevision: VaultRevisionExpectation
            package let expectedCurrentPolicy: VaultCurrentPolicyExpectation
        }

        package func standaloneVaultSwitchExpectations(
            for metadata: VaultProviderMetadata
        ) -> StandaloneVaultSwitchExpectations {
            let syncEntry = vaultPolicySyncEntry(pluginID: metadata.pluginID, providerID: metadata.providerID)
            let currentPolicy = syncEntry?.keychainPolicy ?? metadata.effectiveAccessPolicy
            let targetPolicy: VaultAccessPolicy = currentPolicy == .touchID ? .unattended : .touchID
            let expectedIndexRevision: VaultRevisionExpectation = metadata.revision.map { .exact($0) } ?? .legacyWithoutRevision
            let expectedKeychainRevision: VaultRevisionExpectation = if let syncEntry {
                syncEntry.editorKeychainRevisionExpectation(indexMetadata: metadata)
            } else {
                expectedIndexRevision
            }
            let expectedCurrentPolicy: VaultCurrentPolicyExpectation = if let syncEntry {
                syncEntry.keychainPolicy.map { .exact($0) } ?? .absent
            } else {
                .exact(metadata.effectiveAccessPolicy)
            }
            return StandaloneVaultSwitchExpectations(
                targetPolicy: targetPolicy,
                expectedRevision: expectedIndexRevision,
                expectedKeychainRevision: expectedKeychainRevision,
                expectedCurrentPolicy: expectedCurrentPolicy
            )
        }

        package func markVaultPolicyDesynced(
            pluginID: String,
            providerID: String,
            actualKeychainPolicy: VaultAccessPolicy? = nil
        ) async {
            vaultPolicyMismatches["\(pluginID).\(providerID)"] = actualKeychainPolicy
            await bumpPluginSettingsAndRepublish()
        }

        package func clearVaultPolicyDesync(pluginID: String, providerID: String) {
            vaultPolicyMismatches.removeValue(forKey: "\(pluginID).\(providerID)")
        }

        private func configuredVaultProviders(pluginID: String? = nil) -> [(pluginID: String, providerID: String)] {
            var result: [(pluginID: String, providerID: String)] = []
            let plugins: [ManagedAccountPlugin] = if let pluginID, let resolved = ManagedAccountPlugin(rawValue: pluginID) {
                [resolved]
            } else {
                ManagedAccountPlugin.allCases
            }
            for plugin in plugins {
                let id = plugin.pluginID
                let data = pluginSettingsData(id: id)
                switch plugin {
                case .codex:
                    for profile in CodexSettings.decode(from: data).providers
                        where profile.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue {
                        result.append((pluginID: id, providerID: profile.id))
                    }
                case .claudeCode:
                    for profile in ClaudeCodeSettings.decode(from: data).providers
                        where profile.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue {
                        result.append((pluginID: id, providerID: profile.id))
                    }
                case .antigravity:
                    for profile in AntigravitySettings.decode(from: data).providers
                        where profile.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue {
                        result.append((pluginID: id, providerID: profile.id))
                    }
                }
            }
            return result
        }

        /// Non-prompting comparison of `providers.json` (plus settings-configured
        /// `vault_data_protection` providers) against Keychain slots (`R05`) so
        /// stale, missing-index, missing-keychain, or unverifiable entries are
        /// surfaced as `Vault · Out of Sync` rather than falsely promising Touch ID.
        package func refreshVaultPolicySyncStatus(republish: Bool = true) async {
            @Dependency(VaultHelperClient.self) var vaultHelper
            let vaultMeta = vaultMetadataClient
            let configured = configuredVaultProviders()
            let inspected: [VaultPolicySyncEntry]
            do {
                inspected = try await vaultHelper.inspectPolicies(nil, configured)
            } catch {
                var fallback = vaultPolicyMismatches
                for item in configured {
                    let key = "\(item.pluginID).\(item.providerID)"
                    if fallback[key] == nil {
                        fallback[key] = .some(nil)
                    }
                }
                // R05: Also mark all indexed Vault bindings (including CLI-bound
                // providers without `storage_mode` in settings.json and
                // standalone Antigravity `gemini`) so verification failure never
                // falls back to displaying unverified `Vault · Touch ID`.
                for indexed in vaultMeta.list() where fallback[indexed.id] == nil {
                    fallback[indexed.id] = .some(nil)
                }
                let changed = Set(vaultPolicyMismatches.keys) != Set(fallback.keys)
                    || !vaultPolicySyncEntries.isEmpty
                vaultPolicyMismatches = fallback
                vaultPolicySyncEntries = [:]
                if changed, republish {
                    await bumpPluginSettingsAndRepublish()
                }
                return
            }
            var next: [String: VaultAccessPolicy?] = [:]
            var nextEntries: [String: VaultPolicySyncEntry] = [:]
            for entry in inspected {
                nextEntries[entry.id] = entry
                if entry.isOutOfSync {
                    next[entry.id] = entry.keychainPolicy
                }
            }
            let changed = Set(vaultPolicyMismatches.keys) != Set(next.keys)
                || next.contains(where: { key, value in vaultPolicyMismatches[key] != value })
                || vaultPolicySyncEntries != nextEntries
            vaultPolicyMismatches = next
            vaultPolicySyncEntries = nextEntries
            if changed, republish {
                await bumpPluginSettingsAndRepublish()
            }
        }

        /// Reconciles `providers.json` policies from Keychain's authoritative
        /// slots without prompting Touch ID (`R05`). Throws an explicit error
        /// when any targeted entry is missing in Keychain or missing in
        /// `providers.json` and therefore cannot be reconciled automatically.
        package func syncVaultPolicyIndex(pluginID: String? = nil, providerID: String? = nil) async throws {
            @Dependency(VaultHelperClient.self) var vaultHelper
            let configured = configuredVaultProviders(pluginID: pluginID)
            let result = try await vaultHelper.syncPolicies(pluginID, providerID, configured)
            if let pluginID, let providerID {
                vaultPolicyMismatches.removeValue(forKey: "\(pluginID).\(providerID)")
            } else if let pluginID {
                vaultPolicyMismatches = vaultPolicyMismatches.filter { !$0.key.hasPrefix("\(pluginID).") }
            } else {
                vaultPolicyMismatches.removeAll()
            }
            await refreshVaultPolicySyncStatus(republish: false)
            for unresolved in result.unresolved {
                vaultPolicyMismatches[unresolved.id] = unresolved.keychainPolicy
            }
            await bumpPluginSettingsAndRepublish()
            if !result.allResolved {
                let details = result.unresolved.map { entry -> String in
                    if entry.bindingMismatch {
                        return "\(entry.pluginID)/\(entry.providerID) (Keychain credential is bound to a different Base URL or auth header; re-enter the API key in Edit to re-bind)"
                    }
                    if entry.keychainRevisionUnreadable {
                        return "\(entry.pluginID)/\(entry.providerID) (Keychain revision could not be verified non-interactively; unlock Mac or re-save in Edit)"
                    }
                    if entry.bindingUnverifiable {
                        return "\(entry.pluginID)/\(entry.providerID) (Keychain URL/auth binding could not be verified non-interactively; re-enter the API key in Edit)"
                    }
                    if let kc = entry.keychainPolicy {
                        return "\(entry.pluginID)/\(entry.providerID) (missing in providers.json while Keychain holds \(kc.badgeTitle); switch policy or re-enter the API key in Edit)"
                    }
                    if entry.indexPolicy != nil {
                        return "\(entry.pluginID)/\(entry.providerID) (missing in Keychain; re-enter the API key in Edit or remove the stale Vault entry)"
                    }
                    return "\(entry.pluginID)/\(entry.providerID) (missing in both Keychain and providers.json; re-enter the API key in Edit)"
                }.joined(separator: "; ")
                throw AgentProviderError("Could not reconcile all CtrlXVault entries from Keychain: \(details)")
            }
        }

        /// CAS-protected policy switch (`R06`, `R09`) used by GUI actions
        /// (including standalone Antigravity `gemini` Vault bindings).
        @discardableResult
        package func switchVaultProviderPolicy(
            pluginID: String,
            providerID: String,
            targetPolicy: VaultAccessPolicy,
            expectedRevision: VaultRevisionExpectation,
            expectedKeychainRevision: VaultRevisionExpectation? = nil,
            expectedCurrentPolicy: VaultCurrentPolicyExpectation = .any,
            expectedBaseURL: String,
            expectedAuthHeader: VaultAuthHeader
        ) async throws -> VaultProviderMetadata {
            @Dependency(VaultHelperClient.self) var vaultHelper
            do {
                let updated = try await vaultHelper.setPolicyChecked(
                    pluginID,
                    providerID,
                    targetPolicy,
                    expectedRevision,
                    expectedKeychainRevision,
                    expectedCurrentPolicy,
                    expectedBaseURL,
                    expectedAuthHeader
                )
                clearVaultPolicyDesync(pluginID: pluginID, providerID: providerID)
                await refreshVaultPolicySyncStatus(republish: false)
                await bumpPluginSettingsAndRepublish()
                return updated
            } catch let error as VaultError {
                if case .partialCommit = error {
                    await refreshVaultPolicySyncStatus(republish: false)
                    await markVaultPolicyDesynced(
                        pluginID: pluginID,
                        providerID: providerID,
                        actualKeychainPolicy: targetPolicy
                    )
                }
                throw error
            }
        }

        /// Enriches `AgentProviderOption` entries for `codex` and `claude-code`
        /// with managed subscription accounts, cached remaining quota subtitles,
        /// and Vault/Local/Legacy storage indicators.
        package func enrichedProviderPresentation(id: String) -> (options: [AgentProviderOption], defaultProviderID: String?) {
            let registry = accountRegistryClient
            let vaultMeta = vaultMetadataClient
            let now = Date()
            let cachedAccounts = localDashboardAccounts(for: id)

            switch id {
            case CodexPluginCore.pluginID:
                let settings = CodexSettings.decode(from: pluginSettingsData(id: id))
                let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
                let defaultQuota = quotaAnnotation(forRootPath: defaultRoot, in: cachedAccounts, at: now)
                let builtIn = AgentProviderOption(
                    id: CodexSettings.builtInProviderID,
                    name: CodexSettings.builtInProvider.name,
                    kind: .officialSubscription,
                    subtitle: defaultQuota.subtitle,
                    isLimitReached: defaultQuota.limitReached
                )
                let managed = registry.accounts(id).map { account -> AgentProviderOption in
                    let quota = quotaAnnotation(forRootPath: account.path, in: cachedAccounts, at: now)
                    return AgentProviderOption(
                        id: account.providerID,
                        name: "OpenAI · \(account.alias)",
                        kind: .officialSubscription,
                        subtitle: quota.subtitle,
                        isLimitReached: quota.limitReached
                    )
                }
                let custom = settings.providers.map { profile -> AgentProviderOption in
                    let badge = customProviderStorageBadge(
                        pluginID: id,
                        providerID: profile.id,
                        baseURL: profile.baseURL,
                        storageMode: profile.storageMode,
                        vaultMeta: vaultMeta
                    )
                    return AgentProviderOption(
                        id: profile.id,
                        name: profile.name,
                        kind: .customAPI,
                        storageBadge: badge
                    )
                }
                var seen = Set<String>()
                let options = ([builtIn] + managed + custom).filter { seen.insert($0.id).inserted }
                let resolvedDefault = resolvedDefaultProvider(
                    settingsDefault: settings.defaultProviderID,
                    registryDefault: registry.defaultAccountID(id),
                    plugin: .codex,
                    options: options
                )
                return (options, resolvedDefault)

            case ClaudeCodePluginCore.pluginID:
                let settings = ClaudeCodeSettings.decode(from: pluginSettingsData(id: id))
                let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path
                let defaultQuota = quotaAnnotation(forRootPath: defaultRoot, in: cachedAccounts, at: now)
                let builtIn = AgentProviderOption(
                    id: ClaudeCodeSettings.builtInProviderID,
                    name: ClaudeCodeSettings.builtInProvider.name,
                    kind: .officialSubscription,
                    subtitle: defaultQuota.subtitle,
                    isLimitReached: defaultQuota.limitReached
                )
                let managed = registry.accounts(id).map { account -> AgentProviderOption in
                    let quota = quotaAnnotation(forRootPath: account.path, in: cachedAccounts, at: now)
                    return AgentProviderOption(
                        id: account.providerID,
                        name: "Anthropic · \(account.alias)",
                        kind: .officialSubscription,
                        subtitle: quota.subtitle,
                        isLimitReached: quota.limitReached
                    )
                }
                let custom = settings.providers.map { profile -> AgentProviderOption in
                    let badge = customProviderStorageBadge(
                        pluginID: id,
                        providerID: profile.id,
                        baseURL: profile.baseURL,
                        storageMode: profile.storageMode,
                        vaultMeta: vaultMeta
                    )
                    return AgentProviderOption(
                        id: profile.id,
                        name: profile.name,
                        kind: .customAPI,
                        storageBadge: badge
                    )
                }
                var seen = Set<String>()
                let options = ([builtIn] + managed + custom).filter { seen.insert($0.id).inserted }
                let resolvedDefault = resolvedDefaultProvider(
                    settingsDefault: settings.defaultProviderID,
                    registryDefault: registry.defaultAccountID(id),
                    plugin: .claudeCode,
                    options: options
                )
                return (options, resolvedDefault)

            case AntigravityPluginCore.pluginID:
                let settings = AntigravitySettings.decode(from: pluginSettingsData(id: id))
                let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
                let defaultQuota = quotaAnnotation(forRootPath: defaultRoot, in: cachedAccounts, at: now)
                let builtIn = AgentProviderOption(
                    id: AntigravitySettings.builtInProviderID,
                    name: AntigravitySettings.builtInProvider.name,
                    kind: .officialSubscription,
                    subtitle: defaultQuota.subtitle,
                    isLimitReached: defaultQuota.limitReached
                )
                let managed = registry.accounts(id).map { account -> AgentProviderOption in
                    let quota = quotaAnnotation(forRootPath: account.path, in: cachedAccounts, at: now)
                    return AgentProviderOption(
                        id: account.providerID,
                        name: "Google · \(account.alias)",
                        kind: .officialSubscription,
                        subtitle: quota.subtitle,
                        isLimitReached: quota.limitReached
                    )
                }
                let custom = settings.providers.map { profile -> AgentProviderOption in
                    let badge = customProviderStorageBadge(
                        pluginID: id,
                        providerID: profile.id,
                        baseURL: profile.baseURL,
                        storageMode: profile.storageMode,
                        vaultMeta: vaultMeta
                    )
                    return AgentProviderOption(
                        id: profile.id,
                        name: profile.name,
                        kind: .customAPI,
                        storageBadge: badge
                    )
                }
                var allOptions: [AgentProviderOption] = [builtIn] + managed
                if settings.exposesADCProvider {
                    allOptions.append(AntigravitySettings.adcProvider)
                }
                allOptions += custom
                if !settings.providers.contains(where: { $0.id == AntigravitySettings.legacyGeminiProviderID }) {
                    let vaultGeminiMeta = vaultMeta.metadata(id, AntigravitySettings.legacyGeminiProviderID)
                    let hasVaultGemini = vaultGeminiMeta != nil
                    let isConfiguredLegacyDefault = settings.effectiveSettingsDefaultProviderID() == AntigravitySettings.legacyGeminiProviderID
                    if hasLegacyAntigravityGeminiKey || hasVaultGemini || isConfiguredLegacyDefault {
                        let geminiBadge: String
                        if hasVaultGemini {
                            if vaultPolicyMismatches["\(id).\(AntigravitySettings.legacyGeminiProviderID)"] != nil {
                                geminiBadge = "Vault · Out of Sync"
                            } else {
                                geminiBadge = (vaultGeminiMeta?.effectiveAccessPolicy ?? .touchID).badgeTitle
                            }
                        } else {
                            geminiBadge = "Legacy"
                        }
                        allOptions.append(AgentProviderOption(
                            id: AntigravitySettings.legacyGeminiProviderID,
                            name: AntigravitySettings.legacyGeminiProvider.name,
                            kind: .customAPI,
                            storageBadge: geminiBadge
                        ))
                    }
                }
                var seen = Set<String>()
                let options = allOptions.filter { seen.insert($0.id).inserted }
                let resolvedDefault = resolvedDefaultProvider(
                    settingsDefault: settings.effectiveSettingsDefaultProviderID(),
                    registryDefault: registry.defaultAccountID(id),
                    plugin: .antigravity,
                    options: options
                )
                return (options, resolvedDefault)

            default:
                return ([], nil)
            }
        }

        private func resolvedDefaultProvider(
            settingsDefault: String?,
            registryDefault: String?,
            plugin: ManagedAccountPlugin,
            options: [AgentProviderOption]
        ) -> String? {
            if
                let settingsDefault,
                !ManagedSubscriptionProviderID.isOfficialSubscription(settingsDefault, pluginID: plugin.pluginID),
                options.contains(where: { $0.id == settingsDefault }) {
                return settingsDefault
            }
            if
                let registryDefault,
                registryDefault != AccountRegistry.defaultSlotID {
                let scoped = ManagedSubscriptionProviderID.make(plugin: plugin, shortID: registryDefault)
                if options.contains(where: { $0.id == scoped }) {
                    return scoped
                }
            }
            if registryDefault == AccountRegistry.defaultSlotID {
                return plugin.builtInProviderID
            }
            if
                let settingsDefault,
                settingsDefault == plugin.builtInProviderID,
                options.contains(where: { $0.id == settingsDefault }) {
                return settingsDefault
            }
            return nil
        }

        private func customProviderStorageBadge(
            pluginID: String,
            providerID: String,
            baseURL: String,
            storageMode: String?,
            vaultMeta: VaultMetadataClient
        ) -> String {
            let meta = vaultMeta.metadata(pluginID, providerID)
            if storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue || meta != nil {
                guard let meta, vaultPolicyMismatches["\(pluginID).\(providerID)"] == nil else {
                    return "Vault · Out of Sync"
                }
                return meta.effectiveAccessPolicy.badgeTitle
            }
            if VaultLaunchSpec.isLoopbackBaseURL(baseURL) {
                return "Local"
            }
            return "Legacy"
        }

        package func localDashboardAccounts(for pluginID: String) -> [DashboardAccount] {
            guard let localHost = dashboardStore.hosts.first(where: { $0.isLocal }) else {
                return []
            }
            return localHost.snapshot?.accounts.filter { $0.pluginID == pluginID } ?? []
        }

        private func quotaAnnotation(
            forRootPath rootPath: String,
            in accounts: [DashboardAccount],
            at now: Date
        ) -> (subtitle: String?, limitReached: Bool?) {
            let standardized = URL(fileURLWithPath: rootPath).standardizedFileURL.path
            let matching = accounts.filter {
                $0.id == standardized || $0.id.hasPrefix(standardized + ":")
            }
            guard let account = matching.first else { return (nil, nil) }
            guard account.availability == .available else { return (nil, nil) }

            let remainingPairs = account.windows.compactMap { window -> (window: DashboardQuotaWindow, remaining: Double)? in
                guard let remaining = window.remainingPercent(at: now) else { return nil }
                return (window, remaining)
            }
            guard let tightest = remainingPairs.min(by: { $0.remaining < $1.remaining }) else {
                return (nil, account.limitReached)
            }
            let pct = Int(tightest.remaining.rounded())
            let shortWindow = compactWindowLabel(tightest.window.durationMinutes)
            if account.limitReached == true || pct <= 0 {
                if let reset = tightest.window.resetsAt, reset > now {
                    return ("Limit reached · resets \(reset.formatted(.relative(presentation: .named)))", true)
                }
                return ("Limit reached", true)
            }
            if pct <= 20, let reset = tightest.window.resetsAt, reset > now {
                return ("\(pct)% left (\(shortWindow)) · resets \(reset.formatted(.relative(presentation: .named)))", false)
            }
            return ("\(pct)% left (\(shortWindow))", false)
        }

        private func compactWindowLabel(_ minutes: Int?) -> String {
            guard let minutes, minutes > 0 else { return "quota" }
            if minutes % 1_440 == 0 {
                return "\(minutes / 1_440)d"
            }
            if minutes % 60 == 0 {
                return "\(minutes / 60)h"
            }
            return "\(minutes)m"
        }

        // MARK: - Account Lifecycle Actions

        package func registerManagedAccount(_ profile: ManagedAccountProfile, defaultIdentityKey: String? = nil) async throws {
            let registry = AccountRegistry()
            try registry.registerAccount(profile, defaultIdentityKey: defaultIdentityKey)
            await notifyManagedAccountsMutated(pluginID: profile.pluginID)
        }

        package func renameManagedAccount(pluginID: String, id: String, newAlias: String) async throws {
            let registry = AccountRegistry()
            try registry.renameAccount(pluginID: pluginID, id: id, newAlias: newAlias)
            await notifyManagedAccountsMutated(pluginID: pluginID)
        }

        package func removeManagedAccount(
            pluginID: String,
            id: String,
            expectedPath: String? = nil,
            purgeDirectory: Bool = false
        ) async throws {
            let registry = AccountRegistry()
            let removed = try registry.removeAccount(
                pluginID: pluginID,
                id: id,
                expectedPath: expectedPath,
                purgeDirectory: purgeDirectory
            )
            // If settings default pointed to this removed account, clear it.
            await clearDefaultProviderIfMatching(pluginID: pluginID, removedProviderID: removed.providerID)
            await notifyManagedAccountsMutated(pluginID: pluginID)
        }

        package func setDefaultManagedAccount(pluginID: String, identifier: String) async throws {
            guard let plugin = ManagedAccountPlugin(rawValue: pluginID) else {
                throw VaultError.unsupportedPlugin(pluginID)
            }
            let providerID: String
            if identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == AccountRegistry.defaultSlotID {
                providerID = plugin.builtInProviderID
            } else if ManagedSubscriptionProviderID.parse(identifier, pluginID: pluginID) != nil {
                providerID = identifier
            } else {
                let registry = accountRegistryClient
                guard let matched = registry.account(pluginID, identifier) else {
                    throw VaultError.notFound("Managed \(pluginID) account '\(identifier)' was not found.")
                }
                providerID = matched.providerID
            }
            try await setDefaultProviderSelection(pluginID: pluginID, providerID: providerID)
        }

        /// Single source of truth for changing the global Launch Default Provider
        /// from either Account cards ("Set Default") or Settings → Launch Default
        /// Provider dropdown. Synchronizes `AccountRegistry` and plugin settings
        /// so GUI, published Viewer options, and offline CLI always agree.
        package func setDefaultProviderSelection(pluginID: String, providerID: String?) async throws {
            guard ManagedAccountPlugin(rawValue: pluginID) != nil else {
                if let error = await updateDefaultProviderInSettings(pluginID: pluginID, providerID: providerID) {
                    throw AgentProviderError(error)
                }
                await bumpPluginSettingsAndRepublish()
                return
            }
            let registry = accountRegistryClient
            let previousAccountID = registry.defaultAccountID(pluginID)
            let restoreRegistry: () -> Void = {
                if let previousAccountID, !previousAccountID.isEmpty {
                    try? registry.setDefaultAccount(pluginID, previousAccountID)
                } else {
                    try? registry.clearDefaultAccount(pluginID)
                }
            }

            let trimmed = providerID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let targetSettingsProviderID: String?
            if let trimmed, !trimmed.isEmpty {
                if let parsed = ManagedSubscriptionProviderID.parse(trimmed, pluginID: pluginID) {
                    switch parsed {
                    case .defaultAccount:
                        try registry.setDefaultAccount(pluginID, AccountRegistry.defaultSlotID)
                    case let .managed(shortID):
                        guard registry.accountByID(pluginID, shortID) != nil else {
                            throw VaultError.notFound("Managed \(pluginID) account '\(trimmed)' was not found.")
                        }
                        try registry.setDefaultAccount(pluginID, trimmed)
                    }
                    // Keep official subscription defaults strictly in AccountRegistry
                    // so settings.defaultProviderID never diverges from CLI.
                    targetSettingsProviderID = nil
                } else {
                    // Custom API Provider default lives in plugin settings; clear
                    // any subscription default in AccountRegistry so CLI & Host agree.
                    try registry.clearDefaultAccount(pluginID)
                    targetSettingsProviderID = trimmed
                }
            } else {
                try registry.clearDefaultAccount(pluginID)
                targetSettingsProviderID = nil
            }

            if let settingsError = await updateDefaultProviderInSettings(pluginID: pluginID, providerID: targetSettingsProviderID) {
                restoreRegistry()
                throw AgentProviderError(settingsError)
            }
            await notifyManagedAccountsMutated(pluginID: pluginID)
        }

        package func migrateLegacyProviderToVault(
            pluginID: String,
            providerID: String,
            baseURL: String,
            authHeader: VaultAuthHeader,
            deleteLegacy: Bool,
            policy: VaultAccessPolicy? = nil
        ) async throws {
            @Dependency(SecretsService.self) var secrets
            @Dependency(VaultHelperClient.self) var vaultHelper
            let legacyAccount = AgentProviderKeychainAccount.account(pluginID: pluginID, providerID: providerID)
            guard let secret = try await secrets.loadSecret(legacyAccount), !secret.isEmpty else {
                throw AgentProviderError("No legacy Keychain secret found for '\(providerID)'.")
            }
            let normalized = try VaultLaunchSpec.normalizedBaseURLString(baseURL)
            let written: VaultProviderMetadata
            do {
                if let policy {
                    written = try await vaultHelper.setSecretWithPolicy(
                        pluginID,
                        providerID,
                        normalized,
                        authHeader,
                        secret,
                        policy,
                        true
                    )
                } else {
                    written = try await vaultHelper.setSecretIfAbsent(pluginID, providerID, normalized, authHeader, secret)
                }
            } catch VaultError.entryAlreadyExists {
                throw AgentProviderError(
                    "'\(providerID)' already has a CtrlXVault credential. Reload Settings to review it; neither CtrlXVault nor the legacy Keychain entry was modified."
                )
            }
            // Persist storage_mode FIRST and verify it succeeded before touching
            // the legacy Keychain entry; on settings write failure, conditionally
            // roll back our exact written revision so concurrent updates are safe (D04).
            // Never swallow rollback failures (`R08`): a leftover `.unattended`
            // credential must be surfaced explicitly and reflected in the UI.
            do {
                try await markProviderStorageMode(pluginID: pluginID, providerID: providerID, mode: .vaultDataProtection)
            } catch {
                let policyLabel = written.effectiveAccessPolicy.badgeTitle
                if let revision = written.revision, !revision.isEmpty {
                    let removed: Bool
                    do {
                        removed = try await vaultHelper.removeSecretIfRevision(pluginID, providerID, revision)
                    } catch let vaultError as VaultError where vaultError.isCompanionMetadataCleanupPartialCommit {
                        // R04 / R08: Keychain secret was deleted, but cleaning up its
                        // companion metadata failed before `providers.json` was updated.
                        // Always include `--if-revision` so manual cleanup can never
                        // delete a concurrently written replacement credential.
                        await refreshLegacyAntigravityGeminiKeyState(republish: false)
                        await refreshVaultPolicySyncStatus(republish: false)
                        await bumpPluginSettingsAndRepublish()
                        throw AgentProviderError(
                            "\(error.localizedDescription) Additionally, rollback removed the CtrlXVault Keychain secret for '\(providerID)', but cleaning up its companion metadata failed (\(vaultError.localizedDescription)). Run `ctrlx vault rm --plugin \(pluginID) --provider \(providerID) --if-revision \(revision)` to complete revision-guarded metadata and index cleanup."
                        )
                    } catch let VaultError.partialCommit(detail) {
                        // R08: `removeSecretAtomically` already deleted the Keychain
                        // credential; only committing `providers.json` failed. Never
                        // assert the credential remains stored or suggest `ctrlx vault rm`.
                        await refreshLegacyAntigravityGeminiKeyState(republish: false)
                        await refreshVaultPolicySyncStatus(republish: false)
                        await bumpPluginSettingsAndRepublish()
                        throw AgentProviderError(
                            "\(error.localizedDescription) Additionally, rollback removed the CtrlXVault Keychain credential for '\(providerID)', but updating providers.json failed (\(detail)). The Keychain secret is no longer stored; repair ~/.ctrlx/vault/providers.json or inspect with `ctrlx vault ls` to clean up any stale index entry."
                        )
                    } catch let rollbackError {
                        await refreshLegacyAntigravityGeminiKeyState(republish: false)
                        await refreshVaultPolicySyncStatus(republish: false)
                        await bumpPluginSettingsAndRepublish()
                        throw AgentProviderError(
                            "\(error.localizedDescription) Additionally, rolling back the newly stored CtrlXVault credential for '\(providerID)' (\(policyLabel)) did not complete (\(rollbackError.localizedDescription)). The credential remains stored in CtrlXVault under \(policyLabel); retry Migrate, switch its policy in Settings, or remove it via `ctrlx vault rm --plugin \(pluginID) --provider \(providerID) --if-revision \(revision)`."
                        )
                    }
                    if !removed {
                        // R08: Another operation replaced the Vault entry before
                        // conditional rollback ran. Never assert our stale policy
                        // or instruct unconditional `ctrlx vault rm` that could
                        // delete the newer credential.
                        await refreshLegacyAntigravityGeminiKeyState(republish: false)
                        await refreshVaultPolicySyncStatus(republish: false)
                        await bumpPluginSettingsAndRepublish()
                        throw AgentProviderError(
                            "\(error.localizedDescription) Additionally, CtrlXVault did not roll back the credential for '\(providerID)' because it was concurrently modified by another operation. CtrlX left the newer CtrlXVault credential untouched; reload Settings or inspect with `ctrlx vault ls` to review its current binding and policy."
                        )
                    }
                } else {
                    await refreshLegacyAntigravityGeminiKeyState(republish: false)
                    await refreshVaultPolicySyncStatus(republish: false)
                    await bumpPluginSettingsAndRepublish()
                    throw AgentProviderError(
                        "\(error.localizedDescription) Additionally, rolling back the newly stored CtrlXVault credential for '\(providerID)' (\(policyLabel)) did not complete (no rollback revision was returned by CtrlXVault). Inspect with `ctrlx vault ls` or reload Settings to review the credential before removing it."
                    )
                }
                throw error
            }
            clearVaultPolicyDesync(pluginID: pluginID, providerID: providerID)
            if deleteLegacy {
                try await secrets.deleteSecret(legacyAccount)
            }
            await refreshLegacyAntigravityGeminiKeyState(republish: false)
            await bumpPluginSettingsAndRepublish()
        }

        package func refreshLegacyAntigravityGeminiKeyState(republish: Bool = true) async {
            @Dependency(SecretsService.self) var secrets
            let exists = await secrets.hasSecret(AntigravityAuthentication.geminiKeychainAccount)
            let changed = hasLegacyAntigravityGeminiKey != exists
            hasLegacyAntigravityGeminiKey = exists
            if changed, republish {
                await bumpPluginSettingsAndRepublish()
            }
        }

        package func removeLegacyAntigravityGeminiKey() async throws {
            @Dependency(SecretsService.self) var secrets
            let vaultMeta = vaultMetadataClient
            let pluginID = AntigravityPluginCore.pluginID
            let legacyID = AntigravitySettings.legacyGeminiProviderID

            try await withPluginOperation(pluginID) {
                let rawData: Data?
                do {
                    rawData = try self.readPluginSettingsDataStrict(id: pluginID)
                } catch {
                    throw AgentProviderError(
                        "Could not read Antigravity settings before removing the legacy key: \(error.localizedDescription)"
                    )
                }
                let settings: AntigravitySettings
                if let rawData {
                    do {
                        settings = try JSONDecoder().decode(AntigravitySettings.self, from: rawData)
                    } catch {
                        throw AgentProviderError(
                            "Antigravity settings could not be decoded before removing the legacy key: \(error.localizedDescription)"
                        )
                    }
                } else {
                    settings = AntigravitySettings()
                }
                let hasGeminiProfile = settings.providers.contains(where: { $0.id == legacyID })
                let confirmedNoVaultGemini: Bool = {
                    do {
                        return try vaultMeta.metadataThrowing(pluginID, legacyID) == nil
                    } catch {
                        return false
                    }
                }()
                let shouldClearDefault = !hasGeminiProfile
                    && confirmedNoVaultGemini
                    && settings.effectiveSettingsDefaultProviderID() == legacyID

                if shouldClearDefault {
                    if let error = await self.saveUpdatedDefaultProviderLocked(pluginID: pluginID, providerID: nil) {
                        throw AgentProviderError("Could not clear the legacy Gemini default before removing the key: \(error)")
                    }
                }

                do {
                    try await secrets.deleteSecret(AntigravityAuthentication.geminiKeychainAccount)
                } catch {
                    var rollbackNote = ""
                    if shouldClearDefault,
                       let previousData = rawData,
                       let rollbackError = await self.savePluginSettings(id: pluginID, previousData) {
                        rollbackNote = " Previous settings could not be restored (\(rollbackError))."
                    }
                    await self.refreshLegacyAntigravityGeminiKeyState(republish: false)
                    await self.bumpPluginSettingsAndRepublish()
                    throw AgentProviderError(
                        "The legacy Gemini API key could not be removed from Keychain (\(error.localizedDescription)).\(rollbackNote)"
                    )
                }

                self.hasLegacyAntigravityGeminiKey = false
                await self.bumpPluginSettingsAndRepublish()
            }
        }

        package func startVaultDirectoryWatcher() {
            guard !isE2ETest, vaultDirectoryWatcher == nil else { return }
            let watcher = VaultDirectoryWatcher { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.handleExternalVaultDirectoryMutation()
                }
            }
            vaultDirectoryWatcher = watcher
            watcher.start()
            Task { @MainActor [weak self] in
                await self?.refreshVaultPolicySyncStatus(republish: true)
            }
        }

        package func stopVaultDirectoryWatcher() {
            vaultDirectoryWatcher?.stop()
            vaultDirectoryWatcher = nil
        }

        package func handleExternalVaultDirectoryMutation() async {
            for plugin in ManagedAccountPlugin.allCases {
                let pluginID = plugin.pluginID
                // Re-apply latest settings.json from disk into the live plugin
                // actor (serialized with any in-flight GUI save) so offline CLI
                // mutations such as `ctrlx account use` clearing a custom API
                // `default_provider_id` take effect immediately without restart.
                if let registry = pluginRegistry, let core = registry.core(pluginID) {
                    await registry.withPluginOperation(pluginID) {
                        let freshData = self.ctrlxPaths.map { self.pluginSettingsPayloadForRuntime(id: pluginID, paths: $0) }
                            ?? self.pluginSettingsData(id: pluginID)
                        if let codex = core as? CodexPluginCore {
                            _ = await codex.reloadSettingsFromDisk(freshData)
                        } else if let claude = core as? ClaudeCodePluginCore {
                            _ = await claude.reloadSettingsFromDisk(freshData)
                        } else if let agy = core as? AntigravityPluginCore {
                            _ = await agy.reloadSettingsFromDisk(freshData)
                        } else {
                            _ = await core.applySettings(freshData)
                        }
                    }
                }
                if let codex = pluginRegistry?.core(pluginID) as? CodexPluginCore {
                    await codex.managedAccountRootsChanged()
                } else if let claude = pluginRegistry?.core(pluginID) as? ClaudeCodePluginCore {
                    await claude.managedAccountRootsChanged()
                } else if let agy = pluginRegistry?.core(pluginID) as? AntigravityPluginCore {
                    await agy.managedAccountRootsChanged()
                }
                await reconcileManagedAccountHooks(for: pluginID)
            }
            await refreshLegacyAntigravityGeminiKeyState(republish: false)
            await refreshVaultPolicySyncStatus(republish: false)
            await bumpPluginSettingsAndRepublish()
            Task { [weak self] in
                await self?.refreshDashboardNow(force: true)
            }
        }

        package func notifyManagedAccountsMutated(pluginID: String) async {
            if let codex = pluginRegistry?.core(pluginID) as? CodexPluginCore {
                await codex.managedAccountRootsChanged()
            } else if let claude = pluginRegistry?.core(pluginID) as? ClaudeCodePluginCore {
                await claude.managedAccountRootsChanged()
            } else if let agy = pluginRegistry?.core(pluginID) as? AntigravityPluginCore {
                await agy.managedAccountRootsChanged()
            }
            await reconcileManagedAccountHooks(for: pluginID)
            await bumpPluginSettingsAndRepublish()
            Task { [weak self] in
                await self?.refreshDashboardNow(force: true, pluginIDs: [pluginID])
            }
        }

        /// Ensures CtrlX hooks are installed on any newly added managed
        /// subscription root (and Codex's clean `c-api` directory when present).
        package func reconcileManagedAccountHooks(for pluginID: String) async {
            guard !isE2ETest, let core = pluginRegistry?.core(pluginID) as? any AgentPluginMaintenance else { return }
            let registry = AccountRegistry()
            var roots = registry.allManagedRoots(for: pluginID).map(\.path)
            if pluginID == CodexPluginCore.pluginID {
                let cleanAPI = registry.codexCleanAPIDirectory.path
                if FileManager.default.fileExists(atPath: cleanAPI) {
                    roots.append(cleanAPI)
                }
            }
            for root in Array(Set(roots)).sorted() {
                let status = await core.installStatus(configRoot: root)
                if case .notInstalled = status {
                    _ = await installPlugin(id: pluginID, configRoot: root)
                }
            }
        }

        package func refreshDashboardNow(force: Bool = true, pluginIDs: Set<String>? = nil) async {
            await dashboardRefreshCoalescer.run(force: force, pluginIDs: pluginIDs) { [weak self] effectiveForce, effectivePluginIDs in
                guard let self else { return }
                await self.dashboardStore.refreshForced(
                    requiresFresh: effectiveForce,
                    prepare: { [weak self] in
                        guard let self, effectiveForce else { return }
                        await self.hostDashboard.invalidate(sourceIDs: effectivePluginIDs)
                    },
                    endpoints: { [weak self] in
                        guard let self else { return [] }
                        return self.dashboardEndpoints(forceRefresh: effectiveForce)
                    },
                    completion: { [weak self] in
                        guard let self else { return }
                        await self.bumpPluginSettingsAndRepublish()
                    }
                )
            }
        }

        // MARK: - Dashboard Quota Popover Quick Actions

        package func providerID(forDashboardAccount account: DashboardAccount) -> String? {
            guard let plugin = ManagedAccountPlugin(rawValue: account.pluginID) else { return nil }
            let defaultPath = plugin.defaultHomeDirectory().path
            if account.id == defaultPath || account.id.hasPrefix(defaultPath + ":") {
                return plugin.builtInProviderID
            }
            for managed in managedAccounts(for: account.pluginID) {
                if account.id == managed.path || account.id.hasPrefix(managed.path + ":") {
                    return managed.providerID
                }
            }
            return nil
        }

        package func setDefaultFromDashboardAccount(_ account: DashboardAccount) async {
            guard let providerID = providerID(forDashboardAccount: account) else { return }
            let identifier: String = if let parsed = ManagedSubscriptionProviderID.parse(providerID, pluginID: account.pluginID) {
                switch parsed {
                case .defaultAccount: AccountRegistry.defaultSlotID
                case let .managed(shortID): shortID
                }
            } else {
                AccountRegistry.defaultSlotID
            }
            try? await setDefaultManagedAccount(pluginID: account.pluginID, identifier: identifier)
        }

        // MARK: - Active Pane Non-Secret Account/Provider Badge & Inspect Metadata

        package func resolvePaneAccountIdentity(paneID: String) -> (providerID: String?, accountAlias: String?, badge: ActivePaneAccountBadge?) {
            guard
                let state = windowManager.paneStates[paneID],
                let session = state.agentSession else {
                return (nil, nil, nil)
            }
            let pluginID = session.pluginID
            guard
                pluginID == CodexPluginCore.pluginID
                    || pluginID == ClaudeCodePluginCore.pluginID
                    || pluginID == AntigravityPluginCore.pluginID else {
                return (nil, nil, nil)
            }
            let cached: (providerID: String?, configRoot: String?)
            if
                let binding = windowManager.currentAgentBinding(forPane: paneID),
                !binding.runtimeID.isEmpty,
                !binding.processID.isEmpty {
                cached = Self.paneAccountCache.lookup(
                    runtimeID: binding.runtimeID,
                    processID: binding.processID,
                    pluginID: pluginID
                )
            } else {
                cached = (nil, nil)
            }

            let registry = accountRegistryClient
            let vaultMeta = vaultMetadataClient

            // 1. Resolve from explicit providerID marker first.
            if let providerID = cached.providerID {
                if let parsed = ManagedSubscriptionProviderID.parse(providerID, pluginID: pluginID) {
                    switch parsed {
                    case .defaultAccount:
                        let dir: String = switch pluginID {
                        case CodexPluginCore.pluginID: "~/.codex"
                        case ClaudeCodePluginCore.pluginID: "~/.claude"
                        default: "~/.gemini"
                        }
                        return (
                            providerID,
                            "Default",
                            ActivePaneAccountBadge(
                                label: "Default",
                                detail: "Official subscription · \(dir)",
                                isVault: false,
                                isLegacyAPI: false,
                                providerID: providerID
                            )
                        )
                    case let .managed(shortID):
                        let acct = registry.accountByID(pluginID, shortID)
                        let alias = acct?.alias ?? shortID
                        let path = acct?.path ?? "~/.ctrlx/a/\(shortID)"
                        return (
                            providerID,
                            alias,
                            ActivePaneAccountBadge(
                                label: alias,
                                detail: "Subscription account '\(alias)' · \(path)",
                                isVault: false,
                                isLegacyAPI: false,
                                providerID: providerID
                            )
                        )
                    }
                }
                // Custom API Provider
                if pluginID == CodexPluginCore.pluginID {
                    let profile = CodexSettings.decode(from: pluginSettingsData(id: pluginID))
                        .providers.first(where: { $0.id == providerID })
                    let meta = vaultMeta.metadata(pluginID, providerID)
                    let name = profile?.name ?? providerID
                    let url = meta?.allowedBaseUrl ?? profile?.baseURL ?? ""
                    let isVault = profile?.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue || meta != nil
                    let vaultLabel: String = if let meta, vaultPolicyMismatches["\(pluginID).\(providerID)"] == nil {
                        meta.effectiveAccessPolicy.shortLabel
                    } else {
                        "Out of Sync"
                    }
                    let isLoopback = VaultLaunchSpec.isLoopbackBaseURL(url)
                    return (
                        providerID,
                        name,
                        ActivePaneAccountBadge(
                            label: name,
                            detail: isVault ? "CtrlXVault (\(vaultLabel)) · \(url)" : (isLoopback ? "Local API · \(url)" : "Legacy API · \(url)"),
                            isVault: isVault,
                            isLegacyAPI: !isVault && !isLoopback,
                            providerID: providerID
                        )
                    )
                } else if pluginID == AntigravityPluginCore.pluginID {
                    if providerID == AntigravitySettings.adcProviderID {
                        return (
                            providerID,
                            "ADC",
                            ActivePaneAccountBadge(
                                label: "ADC",
                                detail: "Google Application Default Credentials",
                                isVault: false,
                                isLegacyAPI: false,
                                providerID: providerID
                            )
                        )
                    }
                    let profile = AntigravitySettings.decode(from: pluginSettingsData(id: pluginID))
                        .providers.first(where: { $0.id == providerID })
                    let meta = vaultMeta.metadata(pluginID, providerID)
                    let name = profile?.name ?? (providerID == AntigravitySettings.legacyGeminiProviderID ? AntigravitySettings.legacyGeminiProvider.name : providerID)
                    let url = meta?.allowedBaseUrl
                        ?? profile?.baseURL
                        ?? (providerID == AntigravitySettings.legacyGeminiProviderID ? AntigravitySettings.officialGeminiBaseURL : "")
                    let isVault = profile?.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue || meta != nil
                    let vaultLabel: String = if let meta, vaultPolicyMismatches["\(pluginID).\(providerID)"] == nil {
                        meta.effectiveAccessPolicy.shortLabel
                    } else {
                        "Out of Sync"
                    }
                    let isLoopback = VaultLaunchSpec.isLoopbackBaseURL(url)
                    return (
                        providerID,
                        name,
                        ActivePaneAccountBadge(
                            label: name,
                            detail: isVault ? "CtrlXVault (\(vaultLabel)) · \(url)" : (isLoopback ? "Local API · \(url)" : "Legacy API · \(url)"),
                            isVault: isVault,
                            isLegacyAPI: !isVault && !isLoopback,
                            providerID: providerID
                        )
                    )
                } else {
                    let profile = ClaudeCodeSettings.decode(from: pluginSettingsData(id: pluginID))
                        .providers.first(where: { $0.id == providerID })
                    let meta = vaultMeta.metadata(pluginID, providerID)
                    let name = profile?.name ?? providerID
                    let url = meta?.allowedBaseUrl ?? profile?.baseURL ?? ""
                    let isVault = profile?.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue || meta != nil
                    let vaultLabel: String = if let meta, vaultPolicyMismatches["\(pluginID).\(providerID)"] == nil {
                        meta.effectiveAccessPolicy.shortLabel
                    } else {
                        "Out of Sync"
                    }
                    let isLoopback = VaultLaunchSpec.isLoopbackBaseURL(url)
                    return (
                        providerID,
                        name,
                        ActivePaneAccountBadge(
                            label: name,
                            detail: isVault ? "CtrlXVault (\(vaultLabel)) · \(url)" : (isLoopback ? "Local API · \(url)" : "Legacy API · \(url)"),
                            isVault: isVault,
                            isLegacyAPI: !isVault && !isLoopback,
                            providerID: providerID
                        )
                    )
                }
            }

            // 2. Fallback: match CODEX_HOME / CLAUDE_CONFIG_DIR against managed accounts.
            if let root = cached.configRoot {
                let standardized = URL(fileURLWithPath: root).standardizedFileURL.path
                if let acct = registry.accounts(pluginID).first(where: { $0.path == standardized }) {
                    return (
                        acct.providerID,
                        acct.alias,
                        ActivePaneAccountBadge(
                            label: acct.alias,
                            detail: "Subscription account '\(acct.alias)' · \(acct.path)",
                            isVault: false,
                            isLegacyAPI: false,
                            providerID: acct.providerID
                        )
                    )
                }
            }

            return (nil, nil, nil)
        }

        // MARK: - Settings Mutation Helpers

        private func updateDefaultProviderInSettings(pluginID: String, providerID: String?) async -> String? {
            await withPluginOperation(pluginID) {
                await self.saveUpdatedDefaultProviderLocked(pluginID: pluginID, providerID: providerID)
            }
        }

        private func saveUpdatedDefaultProviderLocked(pluginID: String, providerID: String?) async -> String? {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            switch pluginID {
            case CodexPluginCore.pluginID:
                var s = CodexSettings.decode(from: pluginSettingsData(id: pluginID))
                s.defaultProviderID = providerID
                do {
                    let encoded = try encoder.encode(s)
                    return await savePluginSettings(id: pluginID, encoded)
                } catch {
                    return error.localizedDescription
                }
            case ClaudeCodePluginCore.pluginID:
                var s = ClaudeCodeSettings.decode(from: pluginSettingsData(id: pluginID))
                s.defaultProviderID = providerID
                do {
                    let encoded = try encoder.encode(s)
                    return await savePluginSettings(id: pluginID, encoded)
                } catch {
                    return error.localizedDescription
                }
            case AntigravityPluginCore.pluginID:
                var s = AntigravitySettings.decode(from: pluginSettingsData(id: pluginID))
                s.defaultProviderID = providerID
                s.nativeAuthentication = ""
                do {
                    let encoded = try encoder.encode(s)
                    return await savePluginSettings(id: pluginID, encoded)
                } catch {
                    return error.localizedDescription
                }
            default:
                return nil
            }
        }

        private func clearDefaultProviderIfMatching(pluginID: String, removedProviderID: String) async {
            await withPluginOperation(pluginID) {
                switch pluginID {
                case CodexPluginCore.pluginID:
                    let s = CodexSettings.decode(from: self.pluginSettingsData(id: pluginID))
                    if s.defaultProviderID == removedProviderID {
                        _ = await self.saveUpdatedDefaultProviderLocked(pluginID: pluginID, providerID: nil)
                    }
                case ClaudeCodePluginCore.pluginID:
                    let s = ClaudeCodeSettings.decode(from: self.pluginSettingsData(id: pluginID))
                    if s.defaultProviderID == removedProviderID {
                        _ = await self.saveUpdatedDefaultProviderLocked(pluginID: pluginID, providerID: nil)
                    }
                case AntigravityPluginCore.pluginID:
                    let s = AntigravitySettings.decode(from: self.pluginSettingsData(id: pluginID))
                    if s.effectiveSettingsDefaultProviderID() == removedProviderID {
                        _ = await self.saveUpdatedDefaultProviderLocked(pluginID: pluginID, providerID: nil)
                    }
                default:
                    break
                }
            }
        }

        private func markProviderStorageMode(pluginID: String, providerID: String, mode: VaultProviderStorageMode) async throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            try await withPluginOperation(pluginID) {
                switch pluginID {
                case CodexPluginCore.pluginID:
                    var s = CodexSettings.decode(from: self.pluginSettingsData(id: pluginID))
                    guard let idx = s.providers.firstIndex(where: { $0.id == providerID }) else {
                        throw AgentProviderError("Provider '\(providerID)' was not found in Codex settings.")
                    }
                    s.providers[idx].storageMode = mode.rawValue
                    let encoded = try encoder.encode(s)
                    if let error = await self.savePluginSettings(id: pluginID, encoded) {
                        throw AgentProviderError("Failed to save Codex settings after Vault write: \(error)")
                    }
                case ClaudeCodePluginCore.pluginID:
                    var s = ClaudeCodeSettings.decode(from: self.pluginSettingsData(id: pluginID))
                    guard let idx = s.providers.firstIndex(where: { $0.id == providerID }) else {
                        throw AgentProviderError("Provider '\(providerID)' was not found in Claude Code settings.")
                    }
                    s.providers[idx].storageMode = mode.rawValue
                    let encoded = try encoder.encode(s)
                    if let error = await self.savePluginSettings(id: pluginID, encoded) {
                        throw AgentProviderError("Failed to save Claude Code settings after Vault write: \(error)")
                    }
                case AntigravityPluginCore.pluginID:
                    var s = AntigravitySettings.decode(from: self.pluginSettingsData(id: pluginID))
                    if let idx = s.providers.firstIndex(where: { $0.id == providerID }) {
                        s.providers[idx].storageMode = mode.rawValue
                    } else if providerID == AntigravitySettings.legacyGeminiProviderID {
                        s.providers.append(AntigravitySettings.synthesizedOfficialGeminiProfile(storageMode: mode.rawValue))
                        if s.defaultProviderID == nil, s.nativeAuthentication == AntigravitySettings.legacyGeminiProviderID {
                            s.defaultProviderID = AntigravitySettings.legacyGeminiProviderID
                            s.nativeAuthentication = ""
                        }
                    } else {
                        throw AgentProviderError("Provider '\(providerID)' was not found in Antigravity settings.")
                    }
                    let encoded = try encoder.encode(s)
                    if let error = await self.savePluginSettings(id: pluginID, encoded) {
                        throw AgentProviderError("Failed to save Antigravity settings after Vault write: \(error)")
                    }
                default:
                    throw VaultError.unsupportedPlugin(pluginID)
                }
            }
        }
    }
#endif
