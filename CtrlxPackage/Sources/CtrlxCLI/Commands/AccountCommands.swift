import ArgumentParser
import CtrlxVaultCore
import CtrlxVaultProtocol
import Darwin
import Foundation

struct AccountCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "account",
        abstract: "Manage isolated official subscription accounts for Codex, Claude Code, and Antigravity (local offline)",
        subcommands: [
            AccountAddCommand.self,
            AccountListCommand.self,
            AccountUseCommand.self,
            AccountRemoveCommand.self,
        ]
    )
}

struct AccountAddCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Create an isolated subscription directory, run native CLI login, check duplicates, and install CtrlX hooks"
    )
    @Argument(help: "Plugin ID: codex, claude-code, or antigravity") var pluginID: String
    @Argument(help: "Human-friendly alias (e.g. work, personal)") var alias: String
    @Option(name: .long, help: "Override CLI executable path") var command: String?
    @Flag(name: .customLong("skip-login"), help: "Allocate and register without launching interactive login (for scripted verification)") var skipLogin = false
    @Flag(name: .customLong("no-unified-login"), help: "Antigravity only: use standard consumer Google OAuth (AGY_UNIFIED_LOGIN=0) for free personal accounts without a paid plan") var noUnifiedLogin = false
    @OptionGroup var options: GlobalOptions

    static func shouldUseAntigravityLegacyConsumerLogin(
        plugin: ManagedAccountPlugin,
        noUnifiedLogin: Bool,
        environment: [String: String]
    ) -> Bool {
        guard plugin == .antigravity else { return false }
        if noUnifiedLogin { return true }
        let inherited = environment[ManagedAccountPlugin.antigravityUnifiedLoginKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return inherited.map { ["0", "false", "no", "off"].contains($0) } ?? false
    }

    static func buildLoginEnvironment(
        plugin: ManagedAccountPlugin,
        configDirectoryPath: String,
        baseEnvironment: [String: String],
        useAntigravityLegacyConsumerLogin: Bool
    ) -> [String: String] {
        var env = baseEnvironment
        plugin.applySubscriptionEnvironment(
            to: &env,
            configDirectoryPath: configDirectoryPath,
            usesDefaultDirectory: false
        )
        if plugin == .antigravity {
            if useAntigravityLegacyConsumerLogin {
                env[ManagedAccountPlugin.antigravityUnifiedLoginKey] = "0"
            } else {
                env.removeValue(forKey: ManagedAccountPlugin.antigravityUnifiedLoginKey)
            }
        }
        return env
    }

    static func loginFailureMessage(
        plugin: ManagedAccountPlugin,
        exitCode: Int32,
        usedAntigravityLegacyConsumerLogin: Bool
    ) -> String {
        if plugin == .antigravity && !usedAntigravityLegacyConsumerLogin {
            return "\(plugin.displayName) login exited with status \(exitCode). Directory was cleaned up. If this Google account has no paid Antigravity plan (free tier), retry with --no-unified-login."
        }
        return "\(plugin.displayName) login exited with status \(exitCode). Directory was cleaned up."
    }

    func run() async throws {
        try rejectRemoteHost(options, command: "account add")
        guard let plugin = ManagedAccountPlugin(rawValue: pluginID) else {
            throw ValidationError(VaultError.unsupportedPlugin(pluginID).localizedDescription)
        }
        if noUnifiedLogin && plugin != .antigravity {
            throw ValidationError("--no-unified-login is only supported for the antigravity plugin.")
        }
        let cliCommand = command ?? AgentRunCommand.configuredCLICommand(plugin: plugin)
        let inheritedEnv = ProcessInfo.processInfo.environment
        let useLegacyConsumerLogin = Self.shouldUseAntigravityLegacyConsumerLogin(
            plugin: plugin,
            noUnifiedLogin: noUnifiedLogin,
            environment: inheritedEnv
        )
        if !skipLogin && plugin == .antigravity {
            var verificationEnv = inheritedEnv
            verificationEnv.removeValue(forKey: ManagedAccountPlugin.antigravity.homeEnvironmentVariable)
            do {
                try AntigravityAccountProbe.verifyManagedIsolation(
                    executable: cliCommand,
                    environment: verificationEnv
                )
                if useLegacyConsumerLogin {
                    try AntigravityAccountProbe.verifyLegacyConsumerIsolation(
                        executable: cliCommand,
                        environment: verificationEnv
                    )
                }
            } catch let error as VaultError {
                try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
            }
        }
        let registry = AccountRegistry()
        var profile = try registry.allocateAccount(pluginID: plugin.pluginID, alias: alias)

        do {
            if !skipLogin {
                let env = Self.buildLoginEnvironment(
                    plugin: plugin,
                    configDirectoryPath: profile.path,
                    baseEnvironment: inheritedEnv,
                    useAntigravityLegacyConsumerLogin: useLegacyConsumerLogin
                )
                let loginArgs = plugin.managedDirectoryPrefixArguments(configDirectoryPath: profile.path)
                    + plugin.loginArguments
                let loginExit = try await ForegroundProcessLauncher.runAndWait(
                    command: cliCommand,
                    arguments: loginArgs,
                    environment: env,
                    redirectStdoutToStderr: options.json
                )
                guard loginExit == 0 else {
                    try? FileManager.default.removeItem(atPath: profile.path)
                    try emitCLIError(
                        code: "login_failed",
                        message: Self.loginFailureMessage(
                            plugin: plugin,
                            exitCode: loginExit,
                            usedAntigravityLegacyConsumerLogin: useLegacyConsumerLogin
                        ),
                        json: options.json
                    )
                }
                let probe = probeAccountIdentity(
                    plugin: plugin,
                    command: cliCommand,
                    configRoot: profile.path,
                    isDefault: false,
                    includeQuotas: false
                )
                guard probe.loggedIn else {
                    try? FileManager.default.removeItem(atPath: profile.path)
                    try emitCLIError(
                        code: "login_not_verified",
                        message: "Could not verify an active \(plugin.displayName) sign-in in \(profile.path). Directory was cleaned up.",
                        json: options.json
                    )
                }
                let defaultProbe = probeAccountIdentity(
                    plugin: plugin,
                    command: cliCommand,
                    configRoot: plugin.defaultHomeDirectory().path,
                    isDefault: true,
                    includeQuotas: false
                )
                profile.accountHint = probe.hint
                profile.accountIdentityKey = probe.identityKey
                profile.lastVerifiedAt = probe.identityKey != nil ? Date() : nil
                try registry.registerAccount(profile, defaultIdentityKey: defaultProbe.identityKey)
            } else {
                try registry.registerAccount(profile)
            }
        } catch let error as VaultError {
            // Remove newly created empty/duplicate directory if registration failed.
            try? FileManager.default.removeItem(atPath: profile.path)
            try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
        } catch {
            try? FileManager.default.removeItem(atPath: profile.path)
            throw error
        }

        let identityVerified = skipLogin ? false : (profile.accountIdentityKey != nil)
        let hooksStatus = "pending_host_sync"
        let payload: [String: JSONValue] = [
            "id": .string(profile.id),
            "plugin_id": .string(profile.pluginID),
            "provider_id": .string(profile.providerID),
            "alias": .string(profile.alias),
            "path": .string(profile.path),
            "account_hint": profile.accountHint.map(JSONValue.string) ?? .null,
            "identity_verified": .bool(identityVerified),
            "hooks_status": .string(hooksStatus),
        ]
        let response = JSONRPCResponse(id: UUID().uuidString, result: payload)
        if options.json {
            printResponse(response, json: true)
        } else {
            print("Added \(plugin.displayName) account '\(profile.alias)' (\(profile.providerID)) at \(profile.path)")
            if let hint = profile.accountHint {
                print("Signed in as: \(hint)")
            }
            if !skipLogin && !identityVerified {
                FileHandle.standardError.write(Data(
                    "Warning: account identity could not be verified (duplicate check skipped).\n".utf8
                ))
            }
            print("CtrlX hooks: pending (will auto-install when CtrlX Host syncs, or install via Settings → Agents).")
        }
    }
}

struct AccountListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ls",
        abstract: "List managed subscription accounts (offline cache by default; --refresh probes live status)"
    )
    @Option(name: .long, help: "Filter by plugin ID: codex, claude-code, or antigravity") var plugin: String?
    @Flag(name: .long, help: "Probe live login status for each account") var refresh = false
    @OptionGroup var options: GlobalOptions

    func run() async throws {
        try rejectRemoteHost(options, command: "account ls")
        let plugins: [ManagedAccountPlugin]
        if let plugin {
            guard let resolved = ManagedAccountPlugin(rawValue: plugin) else {
                throw ValidationError(VaultError.unsupportedPlugin(plugin).localizedDescription)
            }
            plugins = [resolved]
        } else {
            plugins = ManagedAccountPlugin.allCases
        }

        let registry = AccountRegistry()
        let initialStore = try registry.load()
        var rows: [JSONValue] = []
        var humanLines: [String] = []
        let cwd = FileManager.default.currentDirectoryPath

        for item in plugins {
            let defaultPath = item.defaultHomeDirectory().path
            var defaultProbe: ProbedAccountIdentity?
            var probesByKey: [String: ProbedAccountIdentity] = [:]

            if refresh {
                let probeCommand = AgentRunCommand.configuredCLICommand(plugin: item)
                defaultProbe = probeAccountIdentity(
                    plugin: item,
                    command: probeCommand,
                    configRoot: defaultPath,
                    isDefault: true,
                    includeQuotas: true
                )
                let initialAccounts = initialStore.accounts[item.pluginID] ?? []
                var updates: [AccountIdentityRefreshUpdate] = []
                for acct in initialAccounts {
                    let probed = probeAccountIdentity(
                        plugin: item,
                        command: probeCommand,
                        configRoot: acct.path,
                        isDefault: false,
                        includeQuotas: true
                    )
                    probesByKey["\(acct.id)|\(acct.path)"] = probed
                    if probed.loggedIn || probed.hint != nil || probed.identityKey != nil {
                        updates.append(AccountIdentityRefreshUpdate(
                            id: acct.id,
                            path: acct.path,
                            hint: probed.hint,
                            identityKey: probed.identityKey,
                            verifiedAt: Date()
                        ))
                    }
                }
                if !updates.isEmpty {
                    _ = try? registry.mergeVerifiedIdentities(pluginID: item.pluginID, updates: updates)
                }
            }

            // Re-read the latest store AFTER probes & locked merge so concurrent
            // add/rm/rename/use mutations are never clobbered or hidden.
            let latestStore = (try? registry.load()) ?? initialStore
            let pluginSettings = AgentRunCommand.loadPluginSettingsJSON(pluginID: item.pluginID)
            let built = Self.buildPluginRows(
                plugin: item,
                store: latestStore,
                pluginSettings: pluginSettings,
                registry: registry,
                workingDirectory: cwd,
                defaultPath: defaultPath,
                defaultProbe: defaultProbe,
                probesByKey: probesByKey
            )
            rows.append(contentsOf: built.rows)
            humanLines.append(contentsOf: built.humanLines)
        }

        let response = JSONRPCResponse(id: UUID().uuidString, result: ["accounts": .array(rows)])
        if options.json {
            printResponse(response, json: true)
        } else {
            for line in humanLines {
                print(line)
            }
        }
    }

    /// Builds subscription listing rows using the exact same effective launch
    /// precedence as `AgentRunCommand.resolveLaunchSelection` (`R56`): when a
    /// custom API `default_provider_id` is global default, no official
    /// subscription row claims `is_default: true`, and unless a `--here`
    /// project binding overrides it in `workingDirectory`, no subscription row
    /// claims `is_active_here: true` or `*`.
    static func buildPluginRows(
        plugin: ManagedAccountPlugin,
        store: ManagedAccountsStoreData,
        pluginSettings: [String: Any]?,
        registry: AccountRegistry,
        workingDirectory: String,
        defaultPath: String? = nil,
        defaultProbe: ProbedAccountIdentity? = nil,
        probesByKey: [String: ProbedAccountIdentity] = [:]
    ) -> (rows: [JSONValue], humanLines: [String]) {
        let resolvedDefaultPath = defaultPath ?? plugin.defaultHomeDirectory().path
        let customAPIGlobalDefault: String? = {
            if
                let candidate = (pluginSettings?["default_provider_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                !candidate.isEmpty,
                !ManagedSubscriptionProviderID.isOfficialSubscription(candidate, pluginID: plugin.pluginID) {
                if plugin == .antigravity && (candidate == "adc" || candidate == "gemini") {
                    return candidate
                }
                if let providers = pluginSettings?["providers"] as? [[String: Any]],
                   providers.contains(where: { ($0["id"] as? String) == candidate }) {
                    return candidate
                }
            }
            if plugin == .antigravity,
               store.defaultAccountID[plugin.pluginID] == nil,
               let legacy = (pluginSettings?["native_authentication"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               legacy == "gemini" || legacy == "adc" {
                return legacy
            }
            return nil
        }()

        let effectiveSelection = try? AgentRunCommand.resolveLaunchSelection(
            plugin: plugin,
            explicitAccount: nil,
            explicitProvider: nil,
            workingDirectory: workingDirectory,
            pluginSettings: pluginSettings,
            registry: registry
        )
        let activeSubscription: ResolvedSubscriptionLaunch? = if case let .subscription(sub) = effectiveSelection {
            sub
        } else {
            nil
        }

        let defaultIsGlobalDefault = customAPIGlobalDefault == nil
            && (store.defaultAccountID[plugin.pluginID] ?? AccountRegistry.defaultSlotID) == AccountRegistry.defaultSlotID
        let defaultActive = activeSubscription?.usesDefaultDirectory == true

        var rows: [JSONValue] = []
        var humanLines: [String] = []

        var defaultRow: [String: JSONValue] = [
            "plugin_id": .string(plugin.pluginID),
            "id": .string(AccountRegistry.defaultSlotID),
            "provider_id": .string(plugin.builtInProviderID),
            "alias": .string("Default"),
            "path": .string(resolvedDefaultPath),
            "is_default": .bool(defaultIsGlobalDefault),
            "is_active_here": .bool(defaultActive),
            "account_hint": defaultProbe?.hint.map(JSONValue.string) ?? .null,
        ]
        if let quota = defaultProbe?.quotaSummary {
            defaultRow["quota"] = .string(quota)
        }
        if let resetCount = defaultProbe?.resetCreditsAvailableCount {
            defaultRow["reset_credits_available"] = .int(resetCount)
        }
        rows.append(.object(defaultRow))
        let marker = defaultActive ? "*" : " "
        let defaultExtra = [defaultProbe?.hint, defaultProbe?.quotaSummary].compactMap { $0 }.joined(separator: "\t")
        humanLines.append("\(marker) \(plugin.pluginID)\tdefault\t\(plugin.builtInProviderID)\t\(resolvedDefaultPath)\(defaultExtra.isEmpty ? "" : "\t" + defaultExtra)")

        for acct in store.accounts[plugin.pluginID] ?? [] {
            let probed = probesByKey["\(acct.id)|\(acct.path)"]
            let isDefault = customAPIGlobalDefault == nil && store.defaultAccountID[plugin.pluginID] == acct.id
            let isActive = activeSubscription?.accountID == acct.id
            var row: [String: JSONValue] = [
                "plugin_id": .string(acct.pluginID),
                "id": .string(acct.id),
                "provider_id": .string(acct.providerID),
                "alias": .string(acct.alias),
                "path": .string(acct.path),
                "is_default": .bool(isDefault),
                "is_active_here": .bool(isActive),
                "account_hint": acct.accountHint.map(JSONValue.string) ?? .null,
            ]
            if let quota = probed?.quotaSummary {
                row["quota"] = .string(quota)
            }
            if let resetCount = probed?.resetCreditsAvailableCount {
                row["reset_credits_available"] = .int(resetCount)
            }
            rows.append(.object(row))
            let m = isActive ? "*" : " "
            let extra = [acct.accountHint, probed?.quotaSummary].compactMap { $0 }.joined(separator: "\t")
            humanLines.append("\(m) \(acct.pluginID)\t\(acct.alias)\t\(acct.providerID)\t\(acct.path)\(extra.isEmpty ? "" : "\t" + extra)")
        }

        return (rows, humanLines)
    }
}

struct AccountUseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "use",
        abstract: "Set the global default subscription account or bind it to the current directory (--here)"
    )
    @Argument(help: "Plugin ID: codex, claude-code, or antigravity") var pluginID: String
    @Argument(help: "Account alias, short ID (c1/k1/g1), provider ID (openai:c1, anthropic:k1, google:g1), or 'default'") var target: String
    @Flag(name: .long, help: "Bind this account to the current working directory instead of changing the global default") var here = false
    @OptionGroup var options: GlobalOptions

    func run() async throws {
        try rejectRemoteHost(options, command: "account use")
        guard ManagedAccountPlugin(rawValue: pluginID) != nil else {
            throw ValidationError(VaultError.unsupportedPlugin(pluginID).localizedDescription)
        }
        let registry = AccountRegistry()
        do {
            if here {
                let cwd = FileManager.default.currentDirectoryPath
                try registry.bindProject(pluginID: pluginID, directory: cwd, identifier: target)
                let resolved = try registry.resolveLaunchTarget(pluginID: pluginID, workingDirectory: cwd)
                let resp = JSONRPCResponse(id: UUID().uuidString, result: [
                    "plugin_id": .string(pluginID),
                    "scope": .string("project"),
                    "directory": .string(cwd),
                    "account_id": .string(resolved.accountID),
                    "provider_id": .string(resolved.providerID),
                    "alias": .string(resolved.alias),
                ])
                if options.json {
                    printResponse(resp, json: true)
                } else {
                    print("Bound \(pluginID) in \(cwd) -> \(resolved.alias) (\(resolved.providerID))")
                }
            } else {
                let resolved = try Self.setGlobalDefault(
                    pluginID: pluginID,
                    target: target,
                    registry: registry
                )
                let resp = JSONRPCResponse(id: UUID().uuidString, result: [
                    "plugin_id": .string(pluginID),
                    "scope": .string("global"),
                    "account_id": .string(resolved.accountID),
                    "provider_id": .string(resolved.providerID),
                    "alias": .string(resolved.alias),
                ])
                if options.json {
                    printResponse(resp, json: true)
                } else {
                    print("Set global default \(pluginID) account -> \(resolved.alias) (\(resolved.providerID))")
                }
            }
        } catch let error as VaultError {
            try emitCLIError(code: error.errorCode, message: error.localizedDescription, json: options.json)
        }
    }

    static func setGlobalDefault(
        pluginID: String,
        target: String,
        registry: AccountRegistry,
        settingsURL: URL? = nil
    ) throws -> ResolvedSubscriptionLaunch {
        let previousDefault = (try? registry.load())?.defaultAccountID[pluginID]
        try registry.setDefaultAccount(pluginID: pluginID, identifier: target)
        do {
            try clearCustomAPIDefaultInPluginSettings(pluginID: pluginID, settingsURL: settingsURL)
        } catch {
            try? registry.restoreDefaultAccount(pluginID: pluginID, previousAccountID: previousDefault)
            throw error
        }
        return try registry.resolveLaunchTarget(pluginID: pluginID)
    }
}

struct AccountRemoveCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rm",
        abstract: "Remove a managed account from accounts.json (preserves files unless --purge-dir is interactively confirmed)"
    )
    @Argument(help: "Plugin ID: codex, claude-code, or antigravity") var pluginID: String
    @Argument(help: "Account alias, short ID, or provider ID") var target: String
    @Flag(name: .customLong("purge-dir"), help: "Also delete the isolated directory (requires interactive TTY confirmation)") var purgeDir = false
    @OptionGroup var options: GlobalOptions

    func run() async throws {
        try rejectRemoteHost(options, command: "account rm")
        guard ManagedAccountPlugin(rawValue: pluginID) != nil else {
            throw ValidationError(VaultError.unsupportedPlugin(pluginID).localizedDescription)
        }
        let registry = AccountRegistry()
        guard let existing = registry.account(pluginID: pluginID, matching: target) else {
            try emitCLIError(
                code: "vault_not_found",
                message: "Managed \(pluginID) account '\(target)' was not found.",
                json: options.json
            )
        }
        if purgeDir {
            guard isatty(STDIN_FILENO) != 0 else {
                try emitCLIError(
                    code: "vault_tty_required",
                    message: "--purge-dir requires an interactive TTY confirmation to prevent unattended deletion of session history.",
                    json: options.json
                )
            }
            FileHandle.standardError.write(Data(
                "Type '\(existing.alias)' to permanently delete \(existing.path): ".utf8
            ))
            guard let typed = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines), typed == existing.alias else {
                try emitCLIError(
                    code: "vault_cancelled",
                    message: "Confirmation did not match '\(existing.alias)'. Nothing was removed.",
                    json: options.json
                )
            }
        }
        let removed = try registry.removeAccount(
            pluginID: pluginID,
            id: existing.id,
            expectedPath: existing.path,
            purgeDirectory: purgeDir
        )
        let resp = JSONRPCResponse(id: UUID().uuidString, result: [
            "removed": .bool(true),
            "plugin_id": .string(removed.pluginID),
            "id": .string(removed.id),
            "alias": .string(removed.alias),
            "path": .string(removed.path),
            "purged_directory": .bool(purgeDir),
        ])
        if options.json {
            printResponse(resp, json: true)
        } else {
            let suffix = purgeDir ? " and deleted \(removed.path)" : " (directory preserved at \(removed.path))"
            print("Removed \(removed.pluginID) account '\(removed.alias)'\(suffix)")
        }
    }
}

// MARK: - Local Account Login & Status Probe Helpers

struct ProbedAccountIdentity {
    let loggedIn: Bool
    let hint: String?
    let identityKey: String?
    let quotaSummary: String?
    let resetCreditsAvailableCount: Int?

    init(
        loggedIn: Bool,
        hint: String?,
        identityKey: String?,
        quotaSummary: String? = nil,
        resetCreditsAvailableCount: Int? = nil
    ) {
        self.loggedIn = loggedIn
        self.hint = hint
        self.identityKey = identityKey
        self.quotaSummary = quotaSummary
        self.resetCreditsAvailableCount = resetCreditsAvailableCount
    }
}

func probeAccountIdentity(
    plugin: ManagedAccountPlugin,
    command: String,
    configRoot: String,
    isDefault: Bool,
    includeQuotas: Bool = false
) -> ProbedAccountIdentity {
    var env = ProcessInfo.processInfo.environment
    plugin.applySubscriptionEnvironment(
        to: &env,
        configDirectoryPath: configRoot,
        usesDefaultDirectory: isDefault
    )

    switch plugin {
    case .codex:
        let fileIdentity = CodexAppServerProbe.readAuthJSONIdentity(configRoot: configRoot)
        // In keyring mode (no auth.json) or when `--refresh` requests live quotas,
        // query `codex app-server --stdio` sequentially (keeping stdin open until
        // replies arrive). In file mode, re-read auth.json after the probe and
        // verify live accountId/email match the file identity so a mid-probe
        // account switch never mixes Account B's hint/quota under Account A's key.
        if let fileIdentity, includeQuotas {
            for attempt in 0..<2 {
                let beforeFile = attempt == 0
                    ? fileIdentity
                    : CodexAppServerProbe.readAuthJSONIdentity(configRoot: configRoot)
                guard let beforeFile else { break }
                guard let live = CodexAppServerProbe.probe(
                    command: command,
                    environment: env,
                    includeQuotas: true,
                    hasFileIdentity: true,
                    clientName: "ctrlx_cli",
                    timeout: 30
                ) else {
                    break
                }
                let afterFile = CodexAppServerProbe.readAuthJSONIdentity(configRoot: configRoot)
                if codexFileProbeIsConsistent(beforeFile: beforeFile, afterFile: afterFile, live: live) {
                    let authoritative = afterFile ?? beforeFile
                    return ProbedAccountIdentity(
                        loggedIn: true,
                        hint: authoritative.hint ?? live.hint,
                        identityKey: authoritative.identityKey,
                        quotaSummary: live.quotaSummary,
                        resetCreditsAvailableCount: live.resetCreditsAvailableCount
                    )
                }
                if attempt == 0 {
                    continue
                }
            }
            // Inconsistent mid-probe switch or failed live probe: return the
            // trusted file identity WITHOUT mismatched live hint or quotas.
            let latestFile = CodexAppServerProbe.readAuthJSONIdentity(configRoot: configRoot) ?? fileIdentity
            return ProbedAccountIdentity(
                loggedIn: latestFile.loggedIn,
                hint: latestFile.hint,
                identityKey: latestFile.identityKey
            )
        }

        if fileIdentity == nil {
            if let live = CodexAppServerProbe.probe(
                command: command,
                environment: env,
                includeQuotas: includeQuotas,
                hasFileIdentity: false,
                clientName: "ctrlx_cli",
                timeout: 30
            ) {
                return ProbedAccountIdentity(
                    loggedIn: live.loggedIn,
                    hint: live.hint,
                    identityKey: live.identityKey,
                    quotaSummary: live.quotaSummary,
                    resetCreditsAvailableCount: live.resetCreditsAvailableCount
                )
            }
            if includeQuotas {
                // Keyring quota probe failed or failed post-limits consistency check:
                // return unverified/unknown without fabricating or mixing quotas.
                return ProbedAccountIdentity(loggedIn: false, hint: nil, identityKey: nil)
            }
        }
        if let fileIdentity {
            return ProbedAccountIdentity(
                loggedIn: fileIdentity.loggedIn,
                hint: fileIdentity.hint,
                identityKey: fileIdentity.identityKey
            )
        }

        // Fallback: `codex login status` prints `Logged in using ChatGPT` on stderr.
        let out = runCapturedProcess(command: command, arguments: ["login", "status"], environment: env, timeout: 10)
        let combined = (out.stderr + "\n" + out.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
        let loggedIn = out.exitCode == 0 && combined.localizedCaseInsensitiveContains("logged in")
        return ProbedAccountIdentity(loggedIn: loggedIn, hint: loggedIn ? combined.split(separator: "\n").first.map(String.init) : nil, identityKey: nil)

    case .claudeCode:
        let out = runCapturedProcess(command: command, arguments: ["auth", "status"], environment: env, timeout: 10)
        if let json = try? JSONSerialization.jsonObject(with: Data(out.stdout.utf8)) as? [String: Any] {
            let loggedIn = json["loggedIn"] as? Bool ?? false
            let email = json["email"] as? String
            let orgID = json["orgId"] as? String
            let key: String? = if loggedIn, let email, !email.isEmpty {
                "anthropic:\(orgID ?? ""):\(email.lowercased())"
            } else {
                nil
            }
            return ProbedAccountIdentity(loggedIn: loggedIn, hint: email, identityKey: key)
        }
        return ProbedAccountIdentity(loggedIn: false, hint: nil, identityKey: nil)

    case .antigravity:
        let probed = AntigravityAccountProbe.probe(
            command: command,
            configRoot: configRoot,
            isDefault: isDefault,
            includeQuotas: includeQuotas,
            baseEnvironment: env,
            timeout: includeQuotas ? 30 : 15
        )
        return ProbedAccountIdentity(
            loggedIn: probed.loggedIn,
            hint: probed.hint,
            identityKey: probed.identityKey,
            quotaSummary: probed.quotaSummary
        )
    }
}

func codexFileProbeIsConsistent(
    beforeFile: CodexAppServerProbeResult,
    afterFile: CodexAppServerProbeResult?,
    live: CodexAppServerProbeResult
) -> Bool {
    guard let afterFile, beforeFile == afterFile, live.loggedIn else {
        return false
    }
    if let liveAccountID = live.accountID, !liveAccountID.isEmpty,
       let fileAccountID = afterFile.accountID, !fileAccountID.isEmpty,
       liveAccountID != fileAccountID {
        return false
    }
    if let liveEmail = live.email, !liveEmail.isEmpty,
       let fileEmail = afterFile.email, !fileEmail.isEmpty,
       liveEmail.caseInsensitiveCompare(fileEmail) != .orderedSame {
        return false
    }
    if let liveKey = live.identityKey, !liveKey.isEmpty,
       let fileKey = afterFile.identityKey, !fileKey.isEmpty,
       !AccountRegistry.identityKeysMatch(liveKey, fileKey) {
        return false
    }
    return true
}

func clearCustomAPIDefaultInPluginSettings(pluginID: String, settingsURL: URL? = nil) throws {
    let url = settingsURL ?? FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".ctrlx/state/plugins/\(pluginID)/settings.json")
    guard FileManager.default.fileExists(atPath: url.path) else {
        return
    }
    let data: Data
    do {
        data = try Data(contentsOf: url)
    } catch {
        throw VaultError.processFailure("Failed to read \(pluginID) settings at \(url.path): \(error.localizedDescription)")
    }
    guard var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw VaultError.processFailure("Failed to parse \(pluginID) settings at \(url.path) while clearing custom API default.")
    }
    let hasDefault = root["default_provider_id"] != nil
    let hasLegacyNativeAuth = pluginID == ManagedAccountPlugin.antigravity.pluginID
        && !((root["native_authentication"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    guard hasDefault || hasLegacyNativeAuth else {
        return
    }
    root.removeValue(forKey: "default_provider_id")
    if hasLegacyNativeAuth {
        root.removeValue(forKey: "native_authentication")
    }
    let encoded: Data
    do {
        encoded = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try encoded.write(to: url, options: .atomic)
    } catch {
        throw VaultError.processFailure("Failed to clear custom API default in \(url.path): \(error.localizedDescription)")
    }
}

private func runCapturedProcess(
    command: String,
    arguments: [String],
    environment: [String: String],
    timeout: TimeInterval
) -> (exitCode: Int32, stdout: String, stderr: String) {
    let process = Process()
    if command.hasPrefix("/") {
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = arguments
    } else {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [command] + arguments
    }
    process.environment = environment
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    process.standardInput = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        return (127, "", error.localizedDescription)
    }
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.05)
    }
    if process.isRunning {
        process.terminate()
    }
    process.waitUntilExit()
    // swiftlint:disable:next optional_data_string_conversion - Preserve readable process output when some bytes are invalid UTF-8.
    let stdout = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    // swiftlint:disable:next optional_data_string_conversion - Preserve readable process output when some bytes are invalid UTF-8.
    let stderr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    return (process.terminationStatus, stdout, stderr)
}
