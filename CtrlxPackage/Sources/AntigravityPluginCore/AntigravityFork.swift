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

extension AntigravityPluginCore: AgentSourceSessionForking, AgentProviderForking {
    public nonisolated var forkHasSideEffects: Bool {
        true
    }

    public func validateFork(
        sessionID: String,
        projectPath: String,
        locatingWith invocation: AgentResumeInvocation?,
        inheriting: Bool,
        targetProviderID: String? = nil,
        modelOptions: AgentForkModelOptions? = nil
    ) async throws {
        _ = try await validatedForkPlan(
            sessionID,
            directory: projectPath,
            source: invocation,
            inherit: inheriting,
            targetProviderID: targetProviderID,
            modelOptions: modelOptions,
            readOnlyPreflight: true
        )
    }

    public func commandForFork(sessionID: String, projectPath: String, targetProviderID: String?) async throws -> AgentForkLaunch {
        try await fork(sessionID, directory: projectPath, source: nil, inherit: false, targetProviderID: targetProviderID, modelOptions: nil)
    }

    public func commandForFork(sessionID: String, projectPath: String, targetProviderID: String?, locatingWith invocation: AgentResumeInvocation?) async throws -> AgentForkLaunch {
        try await fork(sessionID, directory: projectPath, source: invocation, inherit: false, targetProviderID: targetProviderID, modelOptions: nil)
    }

    public func commandForFork(
        sessionID: String,
        projectPath: String,
        targetProviderID: String?,
        locatingWith invocation: AgentResumeInvocation?,
        modelOptions: AgentForkModelOptions?
    ) async throws -> AgentForkLaunch {
        try await fork(
            sessionID,
            directory: projectPath,
            source: invocation,
            inherit: false,
            targetProviderID: targetProviderID,
            modelOptions: modelOptions
        )
    }

    public func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch {
        try await fork(sessionID, directory: projectPath, source: nil, inherit: false, targetProviderID: nil, modelOptions: nil)
    }

    public func commandForFork(sessionID: String, projectPath: String, locatingWith invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        try await fork(sessionID, directory: projectPath, source: invocation, inherit: false, targetProviderID: nil, modelOptions: nil)
    }

    public func commandForFork(sessionID: String, projectPath: String, inheriting invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        try await fork(sessionID, directory: projectPath, source: invocation, inherit: true, targetProviderID: nil, modelOptions: nil)
    }

    private struct ForkPlan: Sendable {
        let executable: String
        let root: String
        let isManagedRoot: Bool
        let isNonDefaultRoot: Bool
        let usesStandalone16Mode: Bool
        let target: ResolvedAuthTarget
        let targetAccountLabel: String
        let acpEnvironment: [String: String]
        let launchArguments: [String]
        let authenticatedInnerArguments: [String]
        let isVaultBacked: Bool
        let normalizedVaultURL: String?
        let vaultHelperPath: String?
        let baseEnvironment: [String: String]
        let allowCustomModelDefault: Bool
    }

    private func validatedForkPlan(
        _ sessionID: String,
        directory: String,
        source: AgentResumeInvocation?,
        inherit: Bool,
        targetProviderID: String?,
        modelOptions: AgentForkModelOptions?,
        readOnlyPreflight: Bool
    ) async throws -> ForkPlan {
        let descriptor = try await recoveryDescriptor(sessionID: sessionID, projectPath: directory, invocation: source)
        if inherit, let reason = descriptor.automaticResumeUnavailableReason {
            throw AgentResumeConfigurationError(reason)
        }
        guard
            directory.hasPrefix("/"),
            !directory.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
            source?.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil else {
            throw AgentResumeConfigurationError("Choose an absolute Antigravity Fork directory and supported configuration.")
        }

        let defaultRoot = defaultConfigRootPath()
        let sourceRoot = URL(fileURLWithPath: descriptor.configurationRoot).standardizedFileURL.path
        let sourceIsNonDefault = sourceRoot != defaultRoot
        let sourceIsManaged = isManagedConfigRoot(sourceRoot)
        let allowedRoots = Set(allConfigRoots())
        guard allowedRoots.contains(sourceRoot) else {
            throw AgentResumeConfigurationError("The source Antigravity configuration directory (\(sourceRoot)) is not a managed or registered configuration folder. Fork this session in its original terminal.")
        }

        // D05: Resolve target provider and enforce same-root native Fork
        // BEFORE worktree creation or ACP invocation.
        let target = try resolveForkTarget(
            descriptor: descriptor,
            sourceRoot: sourceRoot,
            defaultRoot: defaultRoot,
            inherit: inherit,
            targetProviderID: targetProviderID,
            readOnlyPreflight: readOnlyPreflight
        )

        // D05: Cross-account native Fork (`Default ↔ gN` or `g1 ↔ g2`) is
        // rejected with zero side effects and guides the user to Context Fork.
        switch target {
        case .defaultGoogle:
            if sourceRoot != defaultRoot {
                let sourceLabel = accountLabel(forRoot: sourceRoot, defaultRoot: defaultRoot)
                throw AgentForkPreflightError(AgentForkError(
                    "Native Fork cannot copy Antigravity conversations across Google accounts (\(sourceLabel) → Default). Use Context Fork (enable 'Use Context Fork' or pass --context) instead."
                ))
            }
        case let .managedGoogle(_, alias, targetRoot, _):
            if targetRoot != sourceRoot {
                let sourceLabel = accountLabel(forRoot: sourceRoot, defaultRoot: defaultRoot)
                throw AgentForkPreflightError(AgentForkError(
                    "Native Fork cannot copy Antigravity conversations across Google accounts (\(sourceLabel) → \(alias)). Use Context Fork (enable 'Use Context Fork' or pass --context) instead."
                ))
            }
        case .adc,
             .legacyGemini,
             .customProfile:
            // D05: Switching to Gemini API or ADC preserves `sourceRoot` (e.g., `g1 → Gemini API/ADC` retains `g1`).
            break
        }

        // Validate custom provider URL / helper presence without Touch ID or secrets
        // and capture the verified Vault plan + helper absolute path for post-ACP launch/recovery.
        let customPreflight = try validateCustomProviderPreflight(target)

        // Validate custom model / effort options before any side effects.
        try validateModelOptions(modelOptions, source: source, target: target)

        @Dependency(AntigravitySessionClient.self) var sessions
        @Dependency(AgentResumeExecutableClient.self) var executables
        let executable = try await executables.resolve(descriptor.executable, command)

        let acpEnv = buildACPEnvironment(root: sourceRoot, isManaged: sourceIsManaged || sourceIsNonDefault)
        let version = try await verifiedCLIVersion(
            executable,
            environment: acpEnv,
            requireManagedIsolation: sourceIsManaged || target.isManagedGoogle,
            requireIsolationOn16: sourceIsNonDefault
        )
        guard VersionCompatibility.compare(version, "1.5.26") != .orderedAscending else {
            throw AgentResumeConfigurationError("Native Fork requires agy 1.5.26 or later within the supported 1.5.x and 1.6.x series.")
        }
        try await sessions.verify(sourceRoot, sessionID)

        let effectiveModelSelection = try resolvedForkModelSelection(
            inherit: inherit,
            source: source,
            modelOptions: modelOptions
        )
        var arguments = inherit ? try Self.capture(source?.arguments ?? []) : Self.terminalLaunchArguments
        if inherit {
            let modelOverrides = effectiveModelSelection.map(Self.nativeModelArguments(for:)) ?? []
            let stripsEffort = effectiveModelSelection != nil && !modelOverrides.contains(where: { $0.0 == "--effort" })
            let ignored: Set<String> = stripsEffort ? ["--project", "--effort"] : ["--project"]
            arguments = try AgentResumeArguments.capture(
                arguments,
                values: Self.resumeValues,
                flags: Self.resumeFlags,
                ignoredValues: ignored,
                ignoredFlags: [],
                valueOverrides: modelOverrides
            )
        } else if let selection = effectiveModelSelection {
            arguments = AgentLaunchModelArguments.stripping(
                valueFlags: ["--model", "--effort"],
                from: arguments
            )
            for (flag, value) in Self.nativeModelArguments(for: selection) {
                arguments += [flag, value]
            }
        }
        arguments = try Self.standaloneArguments(arguments, version: version)
        let baseEnv = (inherit || target == .adc) ? try Self.authenticationEnvironment(descriptor) : [:]
        let allowCustomModelDefault = !inherit && effectiveModelSelection == nil && modelOptions?.policy != .inheritSource

        // R09/R11/R18: Validate legacy credentials BEFORE mutating ACP history
        // while reusing the preflight-verified Vault plan & helper path.
        switch target {
        case .legacyGemini:
            @Dependency(SecretsService.self) var secrets
            let key: String?
            do {
                key = try await secrets.loadSecret(AntigravityAuthentication.geminiKeychainAccount)
            } catch {
                throw AgentProviderError("The Antigravity Gemini API key could not be read from Keychain.")
            }
            guard let key, !key.isEmpty else {
                throw AgentProviderError("Save a Gemini API key in Settings → Agents → Antigravity CLI before starting this Agent.")
            }
        case let .customProfile(profile):
            #if os(macOS)
                let isLoopbackURL = VaultLaunchSpec.isLoopbackBaseURL(profile.baseURL)
                if !customPreflight.isVaultBacked && !isLoopbackURL {
                    @Dependency(SecretsService.self) var secrets
                    let legacyAccount = AgentProviderKeychainAccount.account(pluginID: Self.pluginID, providerID: profile.id)
                    let saved = try? await secrets.loadSecret(legacyAccount)
                    guard let saved, !saved.isEmpty else {
                        throw AgentProviderError(
                            "No API key found in Keychain for Antigravity provider '\(profile.name)'. Save one in Settings → Agents → Antigravity CLI or migrate it with `ctrlx vault migrate`."
                        )
                    }
                }
            #endif
        case .defaultGoogle,
             .managedGoogle,
             .adc:
            break
        }

        let usesStandalone16 = Self.usesStandalone16Mode(version)
        let dirPrefixArgs = (sourceIsNonDefault && (sourceIsManaged || usesStandalone16)) ? ["--gemini_dir", sourceRoot] : []
        let authenticatedInnerArgs = try Self.synthesizeAuthenticatedInnerArguments(
            rawArguments: arguments,
            target: target,
            dirPrefixArgs: dirPrefixArgs,
            allowCustomModelDefault: allowCustomModelDefault
        )

        return ForkPlan(
            executable: executable,
            root: sourceRoot,
            isManagedRoot: sourceIsManaged,
            isNonDefaultRoot: sourceIsNonDefault,
            usesStandalone16Mode: usesStandalone16,
            target: target,
            targetAccountLabel: displayLabel(for: target, root: sourceRoot, defaultRoot: defaultRoot),
            acpEnvironment: acpEnv,
            launchArguments: arguments,
            authenticatedInnerArguments: authenticatedInnerArgs,
            isVaultBacked: customPreflight.isVaultBacked,
            normalizedVaultURL: customPreflight.normalizedVaultURL,
            vaultHelperPath: customPreflight.vaultHelperPath,
            baseEnvironment: baseEnv,
            allowCustomModelDefault: allowCustomModelDefault
        )
    }

    private func resolveForkTarget(
        descriptor: AgentResumeDescriptor,
        sourceRoot: String,
        defaultRoot: String,
        inherit: Bool,
        targetProviderID: String?,
        readOnlyPreflight: Bool
    ) throws -> ResolvedAuthTarget {
        if inherit {
            if let sourceProvider = descriptor.providerID, !sourceProvider.isEmpty {
                return try resolveExplicitProviderTarget(sourceProvider)
            }
            return targetForRoot(sourceRoot, defaultRoot: defaultRoot)
        }
        if let explicit = targetProviderID?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return try resolveExplicitProviderTarget(explicit)
        }
        // D05: When `targetProviderID == nil` (e.g., Fork panel `prepare()` or
        // keeping current CLI configuration on a managed account), stay on the
        // source account's root so managed accounts can open the Fork panel and
        // same-root native Fork succeeds cleanly without false cross-account errors.
        if readOnlyPreflight || sourceRoot != defaultRoot {
            return targetForRoot(sourceRoot, defaultRoot: defaultRoot)
        }
        if !nativeAuthentication.isEmpty {
            return try resolveExplicitProviderTarget(nativeAuthentication)
        }
        return .defaultGoogle(explicitMarker: nil, scrubAPIEnv: false)
    }

    private func targetForRoot(_ root: String, defaultRoot: String) -> ResolvedAuthTarget {
        if root == defaultRoot {
            return .defaultGoogle(explicitMarker: nil, scrubAPIEnv: false)
        }
        #if os(macOS)
            if let managed = accountRegistry.accounts(Self.pluginID).first(where: {
                URL(fileURLWithPath: $0.path).standardizedFileURL.path == root
            }) {
                return .managedGoogle(
                    accountID: managed.id,
                    alias: managed.alias,
                    configRoot: root,
                    providerID: managed.providerID
                )
            }
        #endif
        return .managedGoogle(
            accountID: URL(fileURLWithPath: root).lastPathComponent,
            alias: URL(fileURLWithPath: root).lastPathComponent,
            configRoot: root,
            providerID: AntigravitySettings.builtInProviderID
        )
    }

    private static func effectiveSourceModelSelection(_ source: AgentResumeInvocation?) -> AgentModelSelection? {
        source?.modelSelection ?? source.flatMap { Self.extractStartupModelSelection(from: $0.arguments) }
    }

    private func validateModelOptions(
        _ modelOptions: AgentForkModelOptions?,
        source: AgentResumeInvocation?,
        target: ResolvedAuthTarget
    ) throws {
        guard let modelOptions else { return }
        if let selection = modelOptions.selection {
            guard AgentProviderModels.isValidID(selection.model), !selection.model.hasPrefix("-") else {
                throw AgentForkPreflightError(AgentModelError("Choose a valid Antigravity model ID."))
            }
            if let effort = selection.effort, !effort.isEmpty {
                let lower = effort.lowercased()
                guard !lower.hasPrefix("-"), Self.effortOrder.contains(lower) || lower == "none" else {
                    throw AgentForkPreflightError(AgentModelError("Choose a valid Antigravity reasoning effort (none, low, medium, high, xhigh, max)."))
                }
            }
        }
        if let customEffort = modelOptions.customEffort, !customEffort.isEmpty {
            let lower = customEffort.lowercased()
            guard !lower.hasPrefix("-"), Self.effortOrder.contains(lower) || lower == "none" else {
                throw AgentForkPreflightError(AgentModelError("Choose a valid Antigravity reasoning effort (none, low, medium, high, xhigh, max)."))
            }
        }
        let policy = modelOptions.policy
        if policy == .custom && modelOptions.selection == nil {
            throw AgentForkPreflightError(AgentModelError("Choose a custom Antigravity model ID, or switch to Target Account Default."))
        }
        let sourceModel = Self.effectiveSourceModelSelection(source)
        if (policy == .inheritSource || (modelOptions.selection == nil && modelOptions.customEffort != nil))
            && sourceModel == nil {
            let targetHint = target.isCustomAPI ? "Target Provider Default" : "Target Account Default"
            throw AgentForkPreflightError(AgentModelError(
                "Could not determine the source Antigravity model. Choose \(targetHint) or specify a Custom Model and retry Fork."
            ))
        }
    }

    private func resolvedForkModelSelection(
        inherit: Bool,
        source: AgentResumeInvocation?,
        modelOptions: AgentForkModelOptions?
    ) throws -> AgentModelSelection? {
        if inherit {
            // Inherited launches already preserve startup `--model` / `--effort`
            // flags in their original order; only apply a value override when a
            // live terminal model selection overrides the startup arguments.
            return source?.modelSelection
        }
        let sourceModel = Self.effectiveSourceModelSelection(source)
        guard let modelOptions else {
            return nil
        }
        switch modelOptions.policy {
        case .targetDefault:
            return nil
        case .custom:
            return modelOptions.selection
        case .inheritSource:
            guard let sourceModel else {
                throw AgentForkPreflightError(AgentModelError(
                    "Could not determine the source Antigravity model. Choose Target Account Default or Custom Model and retry Fork."
                ))
            }
            let effectiveEffort = modelOptions.customEffort?.lowercased() ?? sourceModel.effort
            return AgentModelSelection(model: sourceModel.model, effort: effectiveEffort)
        case nil:
            if let selection = modelOptions.selection {
                return selection
            }
            if let customEffort = modelOptions.customEffort {
                guard let sourceModel else {
                    throw AgentForkPreflightError(AgentModelError(
                        "Could not determine the source Antigravity model for --effort. Specify --model or --default-configuration."
                    ))
                }
                return AgentModelSelection(model: sourceModel.model, effort: customEffort.lowercased())
            }
            return nil
        }
    }

    private func buildACPEnvironment(root: String, isManaged: Bool) -> [String: String] {
        @Dependency(LoginShellPath.self) var loginShellPath
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ProcessRunner.effectivePath(
            resolved: loginShellPath.resolve(),
            inherited: env["PATH"]
        )
        #if os(macOS)
            ManagedAccountPlugin.antigravity.applySubscriptionEnvironment(
                to: &env,
                configDirectoryPath: root,
                usesDefaultDirectory: !isManaged
            )
        #endif
        env["TMUX_PANE"] = ""
        return env
    }

    private func accountLabel(forRoot root: String, defaultRoot: String) -> String {
        if root == defaultRoot { return "Default" }
        #if os(macOS)
            if let alias = accountRegistry.aliasByPath(Self.pluginID)[root] {
                return alias
            }
        #endif
        return URL(fileURLWithPath: root).lastPathComponent
    }

    private func displayLabel(for target: ResolvedAuthTarget, root: String, defaultRoot: String) -> String {
        switch target {
        case .defaultGoogle:
            "Google (Default)"
        case let .managedGoogle(_, alias, _, providerID):
            "Google · \(alias) (\(providerID))"
        case .adc:
            "Application Default Credentials (\(accountLabel(forRoot: root, defaultRoot: defaultRoot)))"
        case .legacyGemini:
            "Gemini API (\(accountLabel(forRoot: root, defaultRoot: defaultRoot)))"
        case let .customProfile(profile):
            "\(profile.name) (\(profile.id))"
        }
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func recoveryCommand(
        for plan: ForkPlan,
        launch: LaunchCommand,
        directory: String,
        childSessionID: String
    ) -> String {
        let cdPrefix = "cd \(Self.shellQuoted(directory)) && "
        #if os(macOS)
            // For default-root non-Vault legacy Gemini providers, guide recovery
            // through `ctrlx agent run` so Keychain lookup runs cleanly without
            // exposing secrets. For all Vault-backed providers (both Default and
            // managed roots), emit the zero-secret absolute-path `CtrlXVault proxy`
            // command directly so recovery stays pinned to Vault and never
            // downgrades to legacy Keychain if Vault metadata changes (`R18`).
            if !plan.isNonDefaultRoot, !plan.isVaultBacked, plan.target == .legacyGemini {
                var extra: [String] = ["--conversation", childSessionID]
                if let idx = plan.launchArguments.firstIndex(of: "--model"), idx + 1 < plan.launchArguments.count {
                    extra += ["--model", plan.launchArguments[idx + 1]]
                }
                if let idx = plan.launchArguments.firstIndex(of: "--effort"), idx + 1 < plan.launchArguments.count {
                    extra += ["--effort", plan.launchArguments[idx + 1]]
                }
                let extraStr = extra.map(Self.shellQuoted).joined(separator: " ")
                return cdPrefix + "ctrlx agent run antigravity --provider \(Self.shellQuoted(plan.target.providerID)) -- \(extraStr)"
            }
        #endif
        var envParts: [String] = ["env"]
        for key in launch.unsetEnvironment.sorted() {
            envParts += ["-u", key]
        }
        if plan.isNonDefaultRoot {
            envParts.append("ANTIGRAVITY_GEMINI_DIR=\(Self.shellQuoted(plan.root))")
            if plan.isManagedRoot || launch.env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1" {
                envParts.append("AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1")
            }
        }
        // R11: Preserve non-secret routing & ADC credential location vars,
        // and never print any real Keychain API key.
        for safeKey in ["AGY_ADC_AUTH", "GOOGLE_APPLICATION_CREDENTIALS", "XDG_CONFIG_HOME", "GOOGLE_GEMINI_BASE_URL"] {
            if let value = launch.env[safeKey], !value.isEmpty {
                envParts.append("\(safeKey)=\(Self.shellQuoted(value))")
            }
        }
        switch plan.target {
        case .legacyGemini:
            envParts.append("GEMINI_API_KEY='<your-gemini-api-key>'")
        case let .customProfile(profile):
            #if os(macOS)
                let isVault = VaultLaunchSpec.unwrapProxyInvocation(command: launch.command, arguments: launch.args) != nil
                if !isVault {
                    if launch.env[profile.environmentKey] == "local-loopback" {
                        envParts.append("\(profile.environmentKey)='local-loopback'")
                    } else {
                        envParts.append("\(profile.environmentKey)='<your-api-key>'")
                    }
                }
            #endif
        case .defaultGoogle,
             .managedGoogle,
             .adc:
            break
        }
        let cmdParts = ([launch.command] + launch.args).map(Self.shellQuoted)
        let prefix = envParts.count > 1 ? envParts.joined(separator: " ") + " " : ""
        return cdPrefix + prefix + cmdParts.joined(separator: " ")
    }

    private static func fallbackRecoveryCommand(
        for plan: ForkPlan,
        directory: String,
        childSessionID: String
    ) -> String {
        let cdPrefix = "cd \(Self.shellQuoted(directory)) && "
        #if os(macOS)
            if !plan.isNonDefaultRoot, !plan.isVaultBacked {
                switch plan.target {
                case .legacyGemini,
                     .customProfile:
                    var extra: [String] = ["--conversation", childSessionID]
                    if let idx = plan.launchArguments.firstIndex(of: "--model"), idx + 1 < plan.launchArguments.count {
                        extra += ["--model", plan.launchArguments[idx + 1]]
                    }
                    if let idx = plan.launchArguments.firstIndex(of: "--effort"), idx + 1 < plan.launchArguments.count {
                        extra += ["--effort", plan.launchArguments[idx + 1]]
                    }
                    let extraStr = extra.map(Self.shellQuoted).joined(separator: " ")
                    return cdPrefix + "ctrlx agent run antigravity --provider \(Self.shellQuoted(plan.target.providerID)) -- \(extraStr)"
                case .defaultGoogle,
                     .managedGoogle,
                     .adc:
                    break
                }
            }
        #endif
        var envParts: [String] = ["env"]
        if plan.isNonDefaultRoot {
            envParts.append("ANTIGRAVITY_GEMINI_DIR=\(Self.shellQuoted(plan.root))")
            if plan.isManagedRoot {
                envParts.append("AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1")
            }
        } else {
            envParts += ["-u", "ANTIGRAVITY_GEMINI_DIR", "-u", "AGY_CLI_FORCE_FILE_TOKEN_STORAGE"]
        }
        let innerArgs = plan.authenticatedInnerArguments + ["--conversation", childSessionID]
        switch plan.target {
        case .adc:
            envParts.append("AGY_ADC_AUTH='true'")
            for key in ["GOOGLE_APPLICATION_CREDENTIALS", "XDG_CONFIG_HOME"] {
                if let val = plan.baseEnvironment[key], !val.isEmpty {
                    envParts.append("\(key)=\(Self.shellQuoted(val))")
                }
            }
        case .legacyGemini:
            envParts.append("GEMINI_API_KEY='<your-gemini-api-key>'")
        case let .customProfile(profile):
            #if os(macOS)
                if plan.isVaultBacked {
                    // R11: Reuse the pre-ACP verified Vault flag, normalized URL,
                    // and full synthesized inner auth arguments (including
                    // modelProvider, customModelsConfig, default --model, and
                    // --gemini_dir). Never re-read metadata or fall back to raw keys.
                    let normalizedURL = plan.normalizedVaultURL ?? profile.baseURL
                    let proxyArgs = VaultLaunchSpec.buildProxyArguments(
                        pluginID: Self.pluginID,
                        providerID: profile.id,
                        expectURL: normalizedURL,
                        envKey: profile.environmentKey,
                        baseURLEnvKey: "GOOGLE_GEMINI_BASE_URL",
                        unsetKeys: Array(Set(["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL", "AGY_ADC_AUTH", profile.environmentKey])).sorted(),
                        targetCommand: plan.executable,
                        targetArguments: innerArgs
                    )
                    let prefix = envParts.count > 1 ? envParts.joined(separator: " ") + " " : ""
                    @Dependency(VaultHelperClient.self) var vaultHelperClient
                    if let helperURL = vaultHelperClient.resolveBinaryURL() {
                        let cmdParts = ([helperURL.path] + proxyArgs).map(Self.shellQuoted)
                        return cdPrefix + prefix + cmdParts.joined(separator: " ")
                    }
                    // R11: Never emit bare `CtrlXVault` (not installed on PATH);
                    // reuse the preflight-resolved absolute helper path or the
                    // canonical app-bundle path so recovery succeeds once restored.
                    let restoredHelperPath = plan.vaultHelperPath
                        ?? VaultLaunchSpec.vaultBinaryURL(relativeToAppBundle: Bundle.main.bundleURL).path
                    let cmdParts = ([restoredHelperPath] + proxyArgs).map(Self.shellQuoted)
                    return "Restore CtrlXVault.app helper and re-authorize via Vault: " + cdPrefix + prefix + cmdParts.joined(separator: " ")
                }
            #endif
            let trimmedBase = profile.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedBase.isEmpty && trimmedBase.lowercased() != AntigravitySettings.officialGeminiBaseURL {
                envParts.append("GOOGLE_GEMINI_BASE_URL=\(Self.shellQuoted(trimmedBase))")
            }
            if VaultLaunchSpec.isLoopbackBaseURL(profile.baseURL) {
                envParts.append("\(profile.environmentKey)='local-loopback'")
            } else {
                envParts.append("\(profile.environmentKey)='<your-api-key>'")
            }
        case .defaultGoogle,
             .managedGoogle:
            break
        }
        let cmdArgs = [plan.executable] + innerArgs
        let prefix = envParts.count > 1 ? envParts.joined(separator: " ") + " " : ""
        return cdPrefix + prefix + cmdArgs.map(Self.shellQuoted).joined(separator: " ")
    }

    private static func postCopyFailureError(
        _ error: any Error,
        targetAccountLabel: String,
        childSessionID: String,
        fallbackRecovery: String
    ) -> any Error {
        let summary = """
        \(error.localizedDescription)
        The forked session was already created in \(targetAccountLabel) (session ID: \(childSessionID)) and was preserved.
        Resume it directly with: \(fallbackRecovery)
        """
        #if os(macOS)
            if let wrapped = error as? VaultWrappedError {
                return VaultWrappedError(vaultError: wrapped.vaultError, descriptionText: summary)
            }
            if let vaultError = error as? VaultError {
                return VaultWrappedError(vaultError: vaultError, descriptionText: summary)
            }
        #endif
        return AgentForkError(summary)
    }

    private func fork(
        _ sessionID: String,
        directory: String,
        source: AgentResumeInvocation?,
        inherit: Bool,
        targetProviderID: String?,
        modelOptions: AgentForkModelOptions?
    ) async throws -> AgentForkLaunch {
        AgentForkCopyTracker.current?.markBeforeCopy()
        let plan: ForkPlan
        do {
            plan = try await validatedForkPlan(
                sessionID,
                directory: directory,
                source: source,
                inherit: inherit,
                targetProviderID: targetProviderID,
                modelOptions: modelOptions,
                readOnlyPreflight: false
            )
        } catch let preflight as AgentForkPreflightError {
            throw preflight
        } catch where inherit {
            throw AgentForkPreflightError(error)
        }
        @Dependency(AntigravitySessionClient.self) var sessions
        @Dependency(AntigravityACPClient.self) var acp
        // R5: Re-verify Workflow Room membership / delegation authorization AFTER async
        // version, session, and credential checks, immediately before invoking ACP.
        try await AgentForkCopyTracker.current?.verifyBeforeMutatingCopy()
        let makeFallbackCreated: @Sendable (String) -> (session: AgentForkCreatedSession, recovery: String) = { childID in
            let fallbackRecovery = Self.fallbackRecoveryCommand(
                for: plan,
                directory: directory,
                childSessionID: childID
            )
            let created = AgentForkCreatedSession(
                pluginID: AntigravityPluginCore.pluginID,
                targetAccountLabel: plan.targetAccountLabel,
                targetConfigRoot: plan.root,
                targetUsesDefaultRoot: !plan.isNonDefaultRoot,
                sessionID: childID,
                projectPath: directory,
                recoveryCommand: fallbackRecovery
            )
            return (created, fallbackRecovery)
        }
        final class ParsedChildBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String?

            func set(_ childID: String) {
                lock.withLock { value = childID }
            }

            func get() -> String? {
                lock.withLock { value }
            }
        }
        let parsedChild = ParsedChildBox()
        let recordParsedChild: @Sendable (String) -> Void = { childID in
            parsedChild.set(childID)
            let created = makeFallbackCreated(childID).session
            AgentForkCopyTracker.current?.markSessionCreated(created)
        }
        let liveEntryFlag = AntigravityACPClient.LiveEntryFlag()
        // ACP owns the database mutation. No file copying or writes to the source.
        // Live ACP persists the write-ahead guard and marks `.copyDispatched` right
        // before sending `session/fork` (so launch/`initialize` failures stay `.beforeCopy`);
        // test stubs that replace `acp.fork` persist the write-ahead guard right here.
        if !acp.usesLiveStageTracking() {
            try await AgentForkCopyTracker.current?.prepareForMutatingCopy()
            try AgentForkCopyTracker.current?.assertCopyStillAuthorizedSynchronously()
        }
        let child: String
        do {
            child = try await AntigravityACPClient.$liveEntryFlag.withValue(liveEntryFlag) {
                try await AntigravityACPClient.$onChildSessionParsed.withValue(recordParsedChild) {
                    try await AntigravityACPClient.$environmentOverride.withValue(plan.acpEnvironment) {
                        try await acp.fork(plan.executable, plan.root, sessionID, directory)
                    }
                }
            }
        } catch {
            if let alreadyParsed = parsedChild.get() {
                let fallback = makeFallbackCreated(alreadyParsed)
                AgentForkCopyTracker.current?.markSessionCreated(fallback.session)
                throw Self.postCopyFailureError(
                    error,
                    targetAccountLabel: plan.targetAccountLabel,
                    childSessionID: alreadyParsed,
                    fallbackRecovery: fallback.recovery
                )
            }
            if !liveEntryFlag.wasEntered {
                AgentForkCopyTracker.current?.markCopyDispatched()
            }
            throw error
        }
        let finalLaunch: LaunchCommand
        do {
            try await sessions.verify(plan.root, child)
            finalLaunch = try await buildAuthenticatedLaunch(
                executable: plan.executable,
                arguments: plan.launchArguments + ["--conversation", child],
                baseEnvironment: plan.baseEnvironment,
                baseUnsetEnvironment: [],
                target: plan.target,
                historyRootOverride: plan.isNonDefaultRoot ? plan.root : nil,
                isNewLaunch: false,
                allowCustomModelDefault: plan.allowCustomModelDefault,
                usesStandalone16Mode: plan.usesStandalone16Mode,
                requireVaultBacked: plan.isVaultBacked
            )
        } catch {
            // D05/D09/R11/R7: Child session already exists in `plan.root` after ACP returned `child`.
            // Preserve the created session ID, target-aware recovery command, and structured VaultError code
            // directly so callers catching `VaultWrappedError` retain exact error-code semantics while
            // `AgentForkCopyTracker` carries structured recovery metadata to `AgentForkService`.
            let fallback = makeFallbackCreated(child)
            AgentForkCopyTracker.current?.markSessionCreated(fallback.session)
            throw Self.postCopyFailureError(
                error,
                targetAccountLabel: plan.targetAccountLabel,
                childSessionID: child,
                fallbackRecovery: fallback.recovery
            )
        }
        let recovery = recoveryCommand(
            for: plan,
            launch: finalLaunch,
            directory: directory,
            childSessionID: child
        )
        let createdSession = AgentForkCreatedSession(
            pluginID: AntigravityPluginCore.pluginID,
            targetAccountLabel: plan.targetAccountLabel,
            targetConfigRoot: plan.root,
            targetUsesDefaultRoot: !plan.isNonDefaultRoot,
            sessionID: child,
            projectPath: directory,
            recoveryCommand: recovery
        )
        AgentForkCopyTracker.current?.markSessionCreated(createdSession)
        return AgentForkLaunch(
            command: finalLaunch,
            createdSession: createdSession,
            expectedConversationID: child
        )
    }
}
