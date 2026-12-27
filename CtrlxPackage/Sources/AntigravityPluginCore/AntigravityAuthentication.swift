import CoreFoundation
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
#if os(macOS)
    import CtrlxVaultCore
    import CtrlxVaultProtocol
#endif

public enum AntigravityAuthentication: String, CaseIterable, Sendable {
    case cli
    case google
    case gemini
    case adc

    public static let geminiKeychainAccount = AgentProviderKeychainAccount.account(pluginID: "antigravity", providerID: "gemini")
    public static var options: [AgentProviderOption] {
        AntigravitySettings().providerOptions
    }
}

extension AntigravityPluginCore: AgentProviderSelecting {
    enum ResolvedAuthTarget: Equatable {
        case defaultGoogle(explicitMarker: String?, scrubAPIEnv: Bool)
        case managedGoogle(accountID: String, alias: String, configRoot: String, providerID: String)
        case adc
        case legacyGemini
        case customProfile(AntigravityProviderProfile)

        /// Concrete marker written to `CTRLX_AGENT_PROVIDER_ID`; `nil` for
        /// unconfigured implicit native launches so Resume / Inherit Fork
        /// preserve untouched CLI configuration (`R04`).
        var environmentMarker: String? {
            switch self {
            case let .defaultGoogle(marker, _): marker
            case let .managedGoogle(_, _, _, id): id
            case .adc: AntigravitySettings.adcProviderID
            case .legacyGemini: AntigravitySettings.legacyGeminiProviderID
            case let .customProfile(profile): profile.id
            }
        }

        var providerID: String {
            environmentMarker ?? AntigravitySettings.builtInProviderID
        }

        var isManagedGoogle: Bool {
            if case .managedGoogle = self { return true }
            return false
        }

        var managedConfigRoot: String? {
            if case let .managedGoogle(_, _, root, _) = self { return root }
            return nil
        }

        var isCustomAPI: Bool {
            switch self {
            case .legacyGemini,
                 .customProfile:
                true
            case .defaultGoogle,
                 .managedGoogle,
                 .adc:
                false
            }
        }
    }

    public func providerOptions() async -> [AgentProviderOption] {
        #if os(macOS)
            let managed = accountRegistry.accounts(Self.pluginID).map { acct in
                AgentProviderOption(
                    id: acct.providerID,
                    name: "Google · \(acct.alias)",
                    kind: .officialSubscription
                )
            }
            let pluginVaultEntries = vaultMetadata.list().filter { $0.pluginID == Self.pluginID }
            var vaultBadges: [String: String] = [:]
            for entry in pluginVaultEntries {
                vaultBadges[entry.providerID] = entry.effectiveAccessPolicy.badgeTitle
            }
            let vaultGeminiMeta = vaultMetadata.metadata(Self.pluginID, AntigravitySettings.legacyGeminiProviderID)
            let hasVaultGemini = vaultGeminiMeta != nil
            if let vaultGeminiMeta {
                vaultBadges[AntigravitySettings.legacyGeminiProviderID] = vaultGeminiMeta.effectiveAccessPolicy.badgeTitle
            }
            @Dependency(SecretsService.self) var secrets
            let hasLegacyKey = await secrets.hasSecret(AntigravityAuthentication.geminiKeychainAccount)
            let isConfiguredDefault = settings.effectiveSettingsDefaultProviderID() == AntigravitySettings.legacyGeminiProviderID
            let includeLegacyGemini = hasLegacyKey || hasVaultGemini || isConfiguredDefault
        #else
            let managed: [AgentProviderOption] = []
            let hasVaultGemini = false
            let vaultBadges: [String: String] = [:]
            let includeLegacyGemini = settings.effectiveSettingsDefaultProviderID() == AntigravitySettings.legacyGeminiProviderID
        #endif
        return settings.providerOptions(
            managedAccounts: managed,
            includeLegacyGemini: includeLegacyGemini,
            legacyGeminiVaultBacked: hasVaultGemini,
            vaultBadges: vaultBadges
        )
    }

    public func commandForLaunch(projectPath: String, providerID: String?) async throws -> LaunchCommand? {
        try await commandForLaunch(projectPath: projectPath, providerID: providerID, overridingArguments: nil)
    }

    /// D03: Custom `overridingArguments` implementation that preserves managed
    /// `--gemini_dir`, `--no-server`, inline auth `--settings`, and outer
    /// `CtrlXVault` proxy wrapping while validating and applying user override
    /// flags to the inner `agy` command.
    public func commandForLaunch(
        projectPath: String,
        providerID: String?,
        overridingArguments: [String]?
    ) async throws -> LaunchCommand? {
        guard let baseLaunch = await sidecar.commandForLaunch(projectPath: projectPath) else { return nil }
        let target = try resolveLaunchTarget(explicitProviderID: providerID, projectPath: projectPath)

        let effectiveArgs: [String]
        if let overrides = overridingArguments, !overrides.isEmpty {
            try Self.validateOverridingArguments(overrides, for: target)
            effectiveArgs = overrides
        } else {
            effectiveArgs = baseLaunch.args
        }
        let preparedBase = LaunchCommand(
            command: baseLaunch.command,
            args: effectiveArgs,
            env: baseLaunch.env,
            unsetEnvironment: baseLaunch.unsetEnvironment
        )

        @Dependency(AgentResumeExecutableClient.self) var executables
        let executable = try await executables.resolve(nil, preparedBase.command)
        let probeEnv = Self.sanitizedProbeEnvironment(for: target, base: preparedBase.env)
        let version = try await verifiedCLIVersion(
            executable,
            environment: probeEnv,
            requireManagedIsolation: target.isManagedGoogle
        )
        let standaloneArgs = try Self.standaloneArguments(preparedBase.args, version: version)
        return try await buildAuthenticatedLaunch(
            executable: executable,
            arguments: standaloneArgs,
            baseEnvironment: preparedBase.env,
            baseUnsetEnvironment: preparedBase.unsetEnvironment,
            target: target,
            historyRootOverride: nil,
            isNewLaunch: true,
            allowCustomModelDefault: overridingArguments?.isEmpty != false,
            usesStandalone16Mode: Self.usesStandalone16Mode(version)
        )
    }

    /// Resolves launch provider in unified Host/CLI precedence order (D02):
    /// 1. Explicit `providerID` (`cli` mapped to default Google, `google:gN`, `adc`, custom profile, `gemini`)
    /// 2. Longest-prefix `--here` project binding in `AccountRegistry`
    /// 3. Global custom API / ADC default in `AntigravitySettings` (including legacy `native_authentication`)
    /// 4. Global subscription default in `AccountRegistry` (`default_account_id`)
    /// 5. Legacy `native_authentication == "cli"`
    /// 6. Untouched native CLI fallback
    func resolveLaunchTarget(
        explicitProviderID: String?,
        projectPath: String?
    ) throws -> ResolvedAuthTarget {
        if let explicit = explicitProviderID?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return try resolveExplicitProviderTarget(explicit)
        }

        #if os(macOS)
            if let resolved = try accountRegistry.resolveLaunchTarget(Self.pluginID, nil, projectPath),
               resolved.matchedProjectBinding {
                return resolvedTarget(from: resolved)
            }
        #endif

        if let settingsDefault = settings.effectiveSettingsDefaultProviderID() {
            if settingsDefault == AntigravitySettings.adcProviderID {
                return .adc
            }
            if settingsDefault != AntigravitySettings.builtInProviderID,
               settingsDefault != AntigravitySettings.legacyCLIProviderID {
                return try resolveExplicitProviderTarget(settingsDefault)
            }
        }

        #if os(macOS)
            if let resolved = try accountRegistry.resolveLaunchTarget(Self.pluginID, nil, projectPath) {
                return resolvedTarget(from: resolved)
            }
        #endif

        if settings.nativeAuthentication == AntigravitySettings.legacyCLIProviderID {
            return .defaultGoogle(explicitMarker: AntigravitySettings.builtInProviderID, scrubAPIEnv: true)
        }
        return .defaultGoogle(explicitMarker: nil, scrubAPIEnv: false)
    }

    func resolveExplicitProviderTarget(_ rawID: String) throws -> ResolvedAuthTarget {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.isEmpty {
            return .defaultGoogle(explicitMarker: nil, scrubAPIEnv: false)
        }
        if id == AntigravitySettings.builtInProviderID || id == AntigravitySettings.legacyCLIProviderID {
            return .defaultGoogle(explicitMarker: AntigravitySettings.builtInProviderID, scrubAPIEnv: true)
        }
        if id == AntigravitySettings.adcProviderID {
            return .adc
        }
        #if os(macOS)
            if case let .managed(shortID) = ManagedSubscriptionProviderID.parse(id, pluginID: Self.pluginID) {
                guard let account = accountRegistry.accountByID(Self.pluginID, shortID) else {
                    throw AgentProviderError("Managed Antigravity account '\(id)' was not found.")
                }
                return .managedGoogle(
                    accountID: account.id,
                    alias: account.alias,
                    configRoot: URL(fileURLWithPath: account.path).standardizedFileURL.path,
                    providerID: account.providerID
                )
            }
        #endif
        if let profile = settings.providers.first(where: { $0.id == id }) {
            return .customProfile(profile)
        }
        if id == AntigravitySettings.legacyGeminiProviderID {
            #if os(macOS)
                // R05: Use throwing metadata lookup so a corrupt/unreadable
                // providers.json fails closed instead of silently falling back
                // to legacy Keychain secrets.
                let meta: VaultProviderMetadata?
                do {
                    meta = try vaultMetadata.metadataThrowing(Self.pluginID, id)
                } catch {
                    throw AgentProviderError("Could not read CtrlXVault metadata index (~/.ctrlx/vault/providers.json): \(error.localizedDescription)")
                }
                if let meta {
                    return .customProfile(AntigravityProviderProfile(
                        id: id,
                        name: AntigravitySettings.legacyGeminiProvider.name,
                        baseURL: meta.allowedBaseUrl,
                        environmentKey: "GEMINI_API_KEY",
                        storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
                    ))
                }
            #endif
            return .legacyGemini
        }
        throw AgentProviderError("Choose a supported Antigravity account or Provider ('\(id)' was not found).")
    }

    #if os(macOS)
        private func resolvedTarget(from resolved: ResolvedSubscriptionLaunch) -> ResolvedAuthTarget {
            if resolved.usesDefaultDirectory {
                return .defaultGoogle(
                    explicitMarker: resolved.isExplicitOrConfigured ? AntigravitySettings.builtInProviderID : nil,
                    scrubAPIEnv: resolved.isExplicitOrConfigured
                )
            }
            return .managedGoogle(
                accountID: resolved.accountID,
                alias: resolved.alias,
                configRoot: resolved.configDirectory.standardizedFileURL.path,
                providerID: resolved.providerID
            )
        }
    #endif

    static func validateOverridingArguments(_ overrides: [String], for target: ResolvedAuthTarget) throws {
        var idx = 0
        while idx < overrides.count {
            let arg = overrides[idx]
            if arg == "--" { break }
            if arg == "--gemini_dir" || arg.hasPrefix("--gemini_dir=")
                || arg == "--gemini-dir" || arg.hasPrefix("--gemini-dir=")
                || arg == "--app_data_dir" || arg.hasPrefix("--app_data_dir=")
                || arg == "--app-data-dir" || arg.hasPrefix("--app-data-dir=") {
                throw AgentProviderError("Directory flags (--gemini_dir / --app_data_dir) cannot be overridden when launching a managed Antigravity account or Provider.")
            }
            if arg == "--settings" || arg.hasPrefix("--settings=") {
                let rawJSON: String?
                if arg == "--settings" {
                    rawJSON = (idx + 1 < overrides.count) ? overrides[idx + 1] : nil
                    idx += 1
                } else {
                    rawJSON = String(arg.dropFirst("--settings=".count))
                }
                guard let rawJSON, let parsed = safeInlineSettings(rawJSON) else {
                    throw AgentProviderError("Custom Antigravity --settings overrides must be managed in its terminal.")
                }
                if parsed["modelProvider"] != nil && (target.isManagedGoogle || target.isCustomAPI || target == .adc) {
                    throw AgentProviderError("Inline --settings modelProvider cannot conflict with the selected Antigravity account or Provider.")
                }
            }
            idx += 1
        }
    }

    static func sanitizedProbeEnvironment(
        for target: ResolvedAuthTarget,
        base: [String: String]
    ) -> [String: String] {
        var env = base
        env["TMUX_PANE"] = ""
        #if os(macOS)
            switch target {
            case let .managedGoogle(_, _, root, _):
                ManagedAccountPlugin.antigravity.applySubscriptionEnvironment(
                    to: &env,
                    configDirectoryPath: root,
                    usesDefaultDirectory: false
                )
            case .defaultGoogle:
                ManagedAccountPlugin.antigravity.applySubscriptionEnvironment(
                    to: &env,
                    configDirectoryPath: "",
                    usesDefaultDirectory: true
                )
            case .adc,
                 .legacyGemini,
                 .customProfile:
                env.removeValue(forKey: ManagedAccountPlugin.antigravityForceFileTokenStorageKey)
            }
        #endif
        return env
    }

    struct CustomProviderPreflightResult: Sendable {
        let isVaultBacked: Bool
        let normalizedVaultURL: String?
        let vaultHelperPath: String?

        static let nonVault = Self(isVaultBacked: false, normalizedVaultURL: nil, vaultHelperPath: nil)
    }

    /// Validates read-only launch prerequisites for a custom Vault provider
    /// (HTTPS URL normalization + CtrlXVault helper executable presence) without
    /// prompting Touch ID or reading plaintext secrets.
    @discardableResult
    func validateCustomProviderPreflight(_ target: ResolvedAuthTarget) throws -> CustomProviderPreflightResult {
        guard case let .customProfile(profile) = target else { return .nonVault }
        #if os(macOS)
            let isLoopbackURL = VaultLaunchSpec.isLoopbackBaseURL(profile.baseURL)
            // R06: Reject stale `direct_loopback` paired with a non-loopback URL.
            if profile.storageMode == VaultProviderStorageMode.directLoopback.rawValue && !isLoopbackURL {
                throw AgentProviderError("Provider '\(profile.name)' cannot use direct_loopback storage mode with a non-loopback Base URL.")
            }
            let isVaultBacked = try isProfileVaultBacked(profile)
            if isVaultBacked {
                let normalizedURL = try VaultLaunchSpec.normalizedBaseURLString(profile.baseURL)
                guard let helperURL = vaultHelper.resolveBinaryURL() else {
                    throw VaultError.unavailable(.helperNotFound)
                }
                return CustomProviderPreflightResult(
                    isVaultBacked: true,
                    normalizedVaultURL: normalizedURL,
                    vaultHelperPath: helperURL.path
                )
            } else if !isLoopbackURL {
                // R06: Remote Gemini endpoints must always use strict HTTPS
                // even when CtrlXVault is unavailable.
                _ = try VaultLaunchSpec.normalizedBaseURLString(profile.baseURL)
            } else {
                guard let url = URL(string: profile.baseURL),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https",
                      url.host != nil else {
                    throw AgentProviderError("Provider '\(profile.name)' has an invalid Base URL.")
                }
            }
            return .nonVault
        #else
            return .nonVault
        #endif
    }

    #if os(macOS)
        func isProfileVaultBacked(_ profile: AntigravityProviderProfile) throws -> Bool {
            if profile.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue {
                return true
            }
            do {
                return try vaultMetadata.metadataThrowing(Self.pluginID, profile.id) != nil
            } catch {
                throw AgentProviderError("Could not read CtrlXVault metadata index (~/.ctrlx/vault/providers.json): \(error.localizedDescription)")
            }
        }
    #endif

    /// Pure non-secret inner `agy` argument synthesis shared between
    /// `buildAuthenticatedLaunch` and post-ACP `fallbackRecoveryCommand` (`R11`),
    /// guaranteeing identical `--gemini_dir`, `modelProvider`,
    /// `customModelsConfig`, and default `--model`/`--effort` flags without
    /// touching Keychain or Vault metadata.
    static func synthesizeAuthenticatedInnerArguments(
        rawArguments: [String],
        target: ResolvedAuthTarget,
        dirPrefixArgs: [String],
        allowCustomModelDefault: Bool
    ) throws -> [String] {
        var passthroughArgs: [String] = []
        var inlineSettings: [String: Any] = [:]
        var remaining = rawArguments[...]
        while let value = remaining.popFirst() {
            if value == "--settings" {
                guard let json = remaining.popFirst(), let values = Self.safeInlineSettings(json, allowCustomModels: true) else {
                    throw AgentProviderError("Custom Antigravity settings must be managed in its terminal.")
                }
                inlineSettings.merge(values) { _, latest in latest }
            } else if value == "--gemini_dir" {
                // Canonical directory prefix is synthesized from target/historyRootOverride.
                _ = remaining.popFirst()
            } else if value.hasPrefix("--gemini_dir=") {
                continue
            } else {
                passthroughArgs.append(value)
            }
        }
        // Always rebuild customModelsConfig from live settings rather than carrying over a snapshot (D06).
        inlineSettings.removeValue(forKey: "customModelsConfig")
        inlineSettings["altScreenMode"] = inlineSettings["altScreenMode"] ?? "always"
        inlineSettings["showFeedbackSurvey"] = inlineSettings["showFeedbackSurvey"] ?? false

        var finalArgs = passthroughArgs
        switch target {
        case let .defaultGoogle(_, scrubAPIEnv):
            if scrubAPIEnv {
                // R04: Explicit Default Google ("google" / legacy "cli" / configured
                // default) overrides any persisted `"modelProvider":"gemini"` on disk.
                inlineSettings["modelProvider"] = ""
            } else {
                inlineSettings.removeValue(forKey: "modelProvider")
            }
        case .managedGoogle,
             .adc:
            inlineSettings["modelProvider"] = ""
        case .legacyGemini:
            inlineSettings["modelProvider"] = "gemini"
        case let .customProfile(profile):
            inlineSettings["modelProvider"] = "gemini"
            if profile.customModelsEnabled == true, !profile.modelIDs.isEmpty {
                inlineSettings["customModelsConfig"] = Self.customModelsConfigObject(
                    modelIDs: profile.modelIDs
                )
            }
            if allowCustomModelDefault,
               !profile.model.isEmpty,
               !Self.hasExplicitModelFlag(in: finalArgs) {
                let selection = AgentModelSelection(model: profile.model, effort: profile.reasoningEffort)
                for (flag, value) in Self.nativeModelArguments(for: selection) {
                    finalArgs += [flag, value]
                }
            }
        }

        let encoded = try Self.encodeInlineSettings(inlineSettings)
        return dirPrefixArgs + ["--settings", encoded] + finalArgs
    }

    /// Builds the final `LaunchCommand` (with optional `CtrlXVault` proxy wrap,
    /// managed `--gemini_dir` prefix, sanitized env/unset lists, and safe inline
    /// `--settings`).
    ///
    /// - Parameter historyRootOverride: Preserved history root for Resume and
    ///   same-root Fork (e.g., `g1 → Gemini API/ADC` retains `g1`). `nil` for
    ///   brand-new launches (new custom API sessions use default `~/.gemini`).
    func buildAuthenticatedLaunch(
        executable: String,
        arguments rawArguments: [String],
        baseEnvironment: [String: String],
        baseUnsetEnvironment: [String],
        target: ResolvedAuthTarget,
        historyRootOverride: String?,
        isNewLaunch: Bool,
        allowCustomModelDefault: Bool,
        usesStandalone16Mode: Bool = false,
        requireVaultBacked: Bool = false
    ) async throws -> LaunchCommand {
        var environment = baseEnvironment
        var unset = baseUnsetEnvironment
        func addUnset(_ keys: [String]) {
            for key in keys where !unset.contains(key) {
                unset.append(key)
            }
        }

        let defaultRoot = defaultConfigRootPath()
        let effectiveRoot: String? = switch target {
        case let .managedGoogle(_, _, root, _):
            root
        case .defaultGoogle,
             .adc,
             .legacyGemini,
             .customProfile:
            if let historyRootOverride,
               URL(fileURLWithPath: historyRootOverride).standardizedFileURL.path != defaultRoot {
                URL(fileURLWithPath: historyRootOverride).standardizedFileURL.path
            } else {
                nil
            }
        }

        let dirPrefixArgs: [String]
        if let effectiveRoot {
            let usesManagedIsolation = target.isManagedGoogle || isManagedConfigRoot(effectiveRoot)
            // R10: agy >= 1.6 ignores ANTIGRAVITY_GEMINI_DIR alone, so every
            // non-default history root on 1.6+ must receive `--gemini_dir`
            // (including removed managed roots and additional config folders).
            let needsGeminiDirFlag = usesManagedIsolation || usesStandalone16Mode
            dirPrefixArgs = needsGeminiDirFlag ? ["--gemini_dir", effectiveRoot] : []
            environment["ANTIGRAVITY_GEMINI_DIR"] = effectiveRoot
            let rootURL = URL(fileURLWithPath: effectiveRoot)
            let hasFileTokenMarker = usesStandalone16Mode && (
                FileManager.default.fileExists(
                    atPath: rootURL
                        .appendingPathComponent("antigravity-cli/antigravity-oauth-token-unified-session")
                        .path
                ) || FileManager.default.fileExists(
                    atPath: rootURL
                        .appendingPathComponent("antigravity-cli/antigravity-oauth-token")
                        .path
                )
            )
            if usesManagedIsolation || hasFileTokenMarker {
                environment["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1"
            }
        } else {
            dirPrefixArgs = []
            environment.removeValue(forKey: "ANTIGRAVITY_GEMINI_DIR")
            environment.removeValue(forKey: "AGY_CLI_FORCE_FILE_TOKEN_STORAGE")
            addUnset(["ANTIGRAVITY_GEMINI_DIR", "AGY_CLI_FORCE_FILE_TOKEN_STORAGE"])
        }

        if let marker = target.environmentMarker {
            environment[AgentProviderEnvironment.markerKey] = marker
        } else {
            // R04: Leave CTRLX_AGENT_PROVIDER_ID unset on unconfigured implicit
            // launches so Resume/Inherit Fork never misclassify them as explicit "cli".
            environment.removeValue(forKey: AgentProviderEnvironment.markerKey)
            addUnset([AgentProviderEnvironment.markerKey])
        }

        let innerArgs = try Self.synthesizeAuthenticatedInnerArguments(
            rawArguments: rawArguments,
            target: target,
            dirPrefixArgs: dirPrefixArgs,
            allowCustomModelDefault: allowCustomModelDefault
        )

        switch target {
        case let .defaultGoogle(_, scrubAPIEnv):
            if scrubAPIEnv {
                for key in ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL", "AGY_ADC_AUTH"] {
                    environment.removeValue(forKey: key)
                }
                addUnset(["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL", "AGY_ADC_AUTH"])
            }
            return LaunchCommand(
                command: executable,
                args: innerArgs,
                env: environment,
                unsetEnvironment: unset
            )

        case .managedGoogle:
            for key in ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL", "AGY_ADC_AUTH", "AGY_UNIFIED_LOGIN"] {
                environment.removeValue(forKey: key)
            }
            addUnset(["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL", "AGY_ADC_AUTH", "AGY_UNIFIED_LOGIN"])
            return LaunchCommand(
                command: executable,
                args: innerArgs,
                env: environment,
                unsetEnvironment: unset
            )

        case .adc:
            environment["AGY_ADC_AUTH"] = "true"
            for key in ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL"] {
                environment.removeValue(forKey: key)
            }
            addUnset(["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL"])
            return LaunchCommand(
                command: executable,
                args: innerArgs,
                env: environment,
                unsetEnvironment: unset
            )

        case .legacyGemini:
            @Dependency(SecretsService.self) var secrets
            let key: String?
            do { key = try await secrets.loadSecret(AntigravityAuthentication.geminiKeychainAccount) }
            catch { throw AgentProviderError("The Antigravity Gemini API key could not be read from Keychain.") }
            guard let key, !key.isEmpty else {
                throw AgentProviderError("Save a Gemini API key in Settings → Agents → Antigravity CLI before starting this Agent.")
            }
            environment["GEMINI_API_KEY"] = key
            environment["AGY_ADC_AUTH"] = "false"
            environment.removeValue(forKey: "GOOGLE_API_KEY")
            environment.removeValue(forKey: "GOOGLE_GEMINI_BASE_URL")
            addUnset(["GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL"])
            return LaunchCommand(
                command: executable,
                args: innerArgs,
                env: environment,
                unsetEnvironment: unset
            )

        case let .customProfile(profile):
            environment["AGY_ADC_AUTH"] = "false"
            environment.removeValue(forKey: "GOOGLE_API_KEY")
            addUnset(["GOOGLE_API_KEY"])

            #if os(macOS)
                let isLoopbackURL = VaultLaunchSpec.isLoopbackBaseURL(profile.baseURL)
                if profile.storageMode == VaultProviderStorageMode.directLoopback.rawValue && !isLoopbackURL {
                    throw AgentProviderError("Provider '\(profile.name)' cannot use direct_loopback storage mode with a non-loopback Base URL.")
                }
                let isVaultBacked = try isProfileVaultBacked(profile)
                if requireVaultBacked && !isVaultBacked {
                    // R18: Never downgrade a pre-ACP verified Vault provider to
                    // legacy Login Keychain if the Vault binding was removed mid-fork.
                    throw VaultError.notFound(
                        "CtrlXVault binding for Antigravity provider '\(profile.name)' was removed before launch. Re-save its API key with CtrlXVault before resuming."
                    )
                }
                if isVaultBacked {
                    guard let vaultBinary = vaultHelper.resolveBinaryURL() else {
                        throw VaultError.unavailable(.helperNotFound)
                    }
                    let normalizedURL = try VaultLaunchSpec.normalizedBaseURLString(profile.baseURL)
                    let unsetForProxy = Array(Set([
                        "GEMINI_API_KEY",
                        "GOOGLE_API_KEY",
                        "GOOGLE_GEMINI_BASE_URL",
                        "AGY_ADC_AUTH",
                        profile.environmentKey,
                    ])).sorted()
                    let proxyArgs = VaultLaunchSpec.buildProxyArguments(
                        pluginID: Self.pluginID,
                        providerID: profile.id,
                        expectURL: normalizedURL,
                        envKey: profile.environmentKey,
                        baseURLEnvKey: "GOOGLE_GEMINI_BASE_URL",
                        unsetKeys: unsetForProxy,
                        targetCommand: executable,
                        targetArguments: innerArgs
                    )
                    // Never leak any pre-existing plaintext API key in outer launch env.
                    for key in unsetForProxy {
                        environment.removeValue(forKey: key)
                    }
                    addUnset(unsetForProxy)
                    return LaunchCommand(
                        command: vaultBinary.path,
                        args: proxyArgs,
                        env: environment,
                        unsetEnvironment: unset
                    )
                }

                if !isLoopbackURL {
                    // R06: Remote non-loopback gateways require strict HTTPS even
                    // when CtrlXVault is unavailable.
                    _ = try VaultLaunchSpec.normalizedBaseURLString(profile.baseURL)
                }
                let legacyAccount = AgentProviderKeychainAccount.account(pluginID: Self.pluginID, providerID: profile.id)
                @Dependency(SecretsService.self) var secrets
                let resolvedKey: String
                if let saved = try? await secrets.loadSecret(legacyAccount), !saved.isEmpty {
                    resolvedKey = saved
                } else if isLoopbackURL {
                    resolvedKey = "local-loopback"
                } else {
                    throw AgentProviderError("No API key found in Keychain for Antigravity provider '\(profile.name)'. Save one in Settings → Agents → Antigravity CLI or migrate it with `ctrlx vault migrate`.")
                }
                environment[profile.environmentKey] = resolvedKey
                let trimmedBase = profile.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedBase.lowercased() != AntigravitySettings.officialGeminiBaseURL {
                    environment["GOOGLE_GEMINI_BASE_URL"] = trimmedBase
                } else {
                    environment.removeValue(forKey: "GOOGLE_GEMINI_BASE_URL")
                    addUnset(["GOOGLE_GEMINI_BASE_URL"])
                }
                return LaunchCommand(
                    command: executable,
                    args: innerArgs,
                    env: environment,
                    unsetEnvironment: unset
                )
            #else
                throw AgentProviderError("Custom Antigravity API Providers require macOS.")
            #endif
        }
    }

    /// Builds `agy`'s native `types.CustomModelsConfig` map
    /// (`customModels: { id: { modelName: "gemini-api://<id>", label: "<id>" } }`).
    /// Upstream base URL routing uses `GOOGLE_GEMINI_BASE_URL` (injected via CtrlXVault proxy).
    static func customModelsConfigObject(modelIDs: [String]) -> [String: Any] {
        var entries: [String: [String: String]] = [:]
        for id in modelIDs {
            let modelName = id.hasPrefix("gemini-api://") ? id : "gemini-api://\(id)"
            entries[id] = ["modelName": modelName, "label": id]
        }
        return ["customModels": entries]
    }

    static func encodeInlineSettings(_ settings: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        guard let inline = String(bytes: data, encoding: .utf8) else {
            throw AgentProviderError("Could not encode Antigravity startup settings.")
        }
        return inline
    }

    static func hasExplicitModelFlag(in args: [String]) -> Bool {
        for arg in args {
            if arg == "--" { break }
            if arg == "--model" || arg.hasPrefix("--model=") {
                return true
            }
        }
        return false
    }

    static func safeInlineSettings(_ value: String, allowCustomModels: Bool = false) -> [String: Any]? {
        guard let values = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any], !values.isEmpty else {
            return nil
        }
        var allowedKeys: Set<String> = ["altScreenMode", "modelProvider", "agentViewOnStart", "showFeedbackSurvey"]
        if allowCustomModels {
            allowedKeys.insert("customModelsConfig")
        }
        guard Set(values.keys).isSubset(of: allowedKeys) else { return nil }
        guard
            values["altScreenMode"].map({ ["always", "default", "never"].contains($0 as? String ?? "") }) ?? true,
            values["modelProvider"].map({ ($0 as? String).map(["", "gemini"].contains) ?? false }) ?? true,
            values["agentViewOnStart"].map({ value in
                guard let boolean = value as? NSNumber else { return false }
                return CFGetTypeID(boolean) == CFBooleanGetTypeID() && !boolean.boolValue
            }) ?? true,
            values["showFeedbackSurvey"].map({ value in
                guard let boolean = value as? NSNumber else { return false }
                return CFGetTypeID(boolean) == CFBooleanGetTypeID()
            }) ?? true else { return nil }
        if let rawCustom = values["customModelsConfig"] {
            guard isValidCustomModelsConfig(rawCustom) else { return nil }
        }
        return values
    }

    private static func isValidCustomModelsConfig(_ raw: Any) -> Bool {
        guard
            let dict = raw as? [String: Any],
            Set(dict.keys) == ["customModels"],
            let entries = dict["customModels"] as? [String: [String: Any]],
            entries.count <= 100 else {
            return false
        }
        let allowedEntryKeys: Set<String> = ["modelName", "label", "apiProvider", "maxTokens", "maxOutputTokens", "thinkingLevel"]
        for (key, entry) in entries {
            guard AgentProviderModels.isValidID(key), !key.hasPrefix("-") else {
                return false
            }
            let keys = Set(entry.keys)
            guard keys.isSubset(of: allowedEntryKeys),
                  let modelName = entry["modelName"] as? String,
                  !modelName.isEmpty,
                  modelName.utf8.count <= 200,
                  !modelName.contains(where: \.isWhitespace),
                  !modelName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return false
            }
            if let label = entry["label"] {
                guard let labelStr = label as? String,
                      !labelStr.isEmpty,
                      labelStr.utf8.count <= 200,
                      !labelStr.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    return false
                }
            }
        }
        return true
    }

    /// Strips `customModelsConfig` from inline `--settings` JSON so temporary
    /// proxy URLs never enter durable `AgentResumeDescriptor` snapshots (D06).
    static func strippingCustomModelsConfig(fromInlineSettings value: String) -> String? {
        guard var parsed = safeInlineSettings(value, allowCustomModels: true) else { return nil }
        parsed.removeValue(forKey: "customModelsConfig")
        guard !parsed.isEmpty else { return nil }
        return try? encodeInlineSettings(parsed)
    }
}

extension AntigravityPluginCore {
    static func authenticationEnvironment(_ descriptor: AgentResumeDescriptor) throws -> [String: String] {
        guard descriptor.providerID == AntigravitySettings.adcProviderID else { return [:] }
        let roots = descriptor.configurationRoots ?? [:]
        guard
            Set(roots.keys).isSubset(of: ["GOOGLE_APPLICATION_CREDENTIALS", "XDG_CONFIG_HOME"]),
            roots.values.allSatisfy({ $0.hasPrefix("/") && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) else {
            throw AgentResumeConfigurationError("The native ADC credential location cannot be restored safely.")
        }
        return roots
    }
}
