import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation
#if os(macOS)
    import CtrlxVaultProtocol
#endif

@DependencyClient
public struct AntigravitySessionClient: Sendable {
    public var verify: @Sendable (_ root: String, _ id: String) async throws -> Void
}

extension AntigravitySessionClient: DependencyKey {
    public static let liveValue = Self(verify: { root, id in
        guard UUID(uuidString: id) != nil else { throw AgentResumeConfigurationError("Invalid Antigravity conversation identity.") }
        let directory = URL(fileURLWithPath: root).appendingPathComponent("antigravity-cli/conversations").resolvingSymlinksInPath()
        let file = directory.appendingPathComponent(id + ".db").resolvingSymlinksInPath()
        guard file.deletingLastPathComponent() == directory else { throw AgentResumeConfigurationError("Antigravity conversation escapes its configuration directory.") }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard try handle.read(upToCount: 16) == Data("SQLite format 3\0".utf8) else { throw AgentResumeConfigurationError("The native Antigravity conversation database is unavailable.") }
    })
}

extension AntigravityPluginCore: AgentSessionResuming {
    static let resumeValues: Set = ["--model", "--effort", "--mode", "--agent", "--add-dir", "--project", "--settings"]
    static let resumeFlags: Set = ["--sandbox", "--dangerously-skip-permissions", "--no-server"]
    static let unverifiedStandaloneReason = "The source Antigravity launch was not verified as a standalone conversation. Resume this session in its original terminal."
    static let unverifiedStartupOptionsReason = "The Antigravity CLI startup options have not been verified."
    static let unmanagedGeminiKeyReason = "This Gemini API key was not configured by CtrlX. Resume it in its original terminal environment."
    private static let customAppDataReason = "Custom Antigravity app-data directories must be resumed in the terminal."
    private static let customSettingsReason = "Custom Antigravity startup settings must be resumed in the terminal."
    private static let customConfigDirectoryReason = "Custom Antigravity configuration directories require verified standalone launch options."
    private static let unsupportedAuthMethodReason = "Choose a supported native Antigravity authentication method."
    private static let blockedCaptureReasonPrefixes = [
        customAppDataReason,
        customSettingsReason,
        "Custom Antigravity settings must be managed in its terminal.",
        customConfigDirectoryReason,
        unmanagedGeminiKeyReason,
        unsupportedAuthMethodReason,
        "The native ADC credential location cannot be restored safely.",
        "A native subcommand must be restored in its own terminal:",
        "An unsupported startup option must be restored manually:",
        "A startup option has no value:",
        "A custom startup configuration cannot be restored automatically:",
    ]

    public func automaticResumeUnavailableReason(_ descriptor: AgentResumeDescriptor, currentVersion: String?) async -> String? {
        if let reason = descriptor.automaticResumeUnavailableReason {
            return reason
        }
        guard let recordedExecutable = descriptor.executable else {
            return "The original process invocation was not recorded. Choose Resume to reopen it explicitly."
        }
        @Dependency(AgentResumeExecutableClient.self) var executables
        let resolvedExecutable = (try? await executables.resolve(recordedExecutable, command)) ?? recordedExecutable
        guard let recorded = descriptor.cliVersion,
              await Self.supportsVerifiedRuntimeVersionAsync(recorded, executable: resolvedExecutable) else {
            return "The saved Antigravity CLI version is unknown or unsupported. Choose Resume to reopen it explicitly."
        }
        guard let currentVersion,
              await Self.supportsVerifiedRuntimeVersionAsync(currentVersion, executable: resolvedExecutable) else {
            return "Automatic resume supports \(Self.supportedCLIVersions); found \(currentVersion ?? "unknown version"). Choose Resume to reopen it explicitly."
        }
        do {
            try Self.validateStandaloneRecovery(Self.capture(descriptor.arguments), processVersion: descriptor.sourceProcessVersion)
        } catch { return error.localizedDescription }
        return nil
    }

    public func allowsHistoryRecovery(unavailableCaptureReason: String?) async -> Bool {
        guard let unavailableCaptureReason else { return true }
        return unavailableCaptureReason == Self.unverifiedStandaloneReason
    }

    public func manualResumeUnavailableReason(_ descriptor: AgentResumeDescriptor, unavailableCaptureReason: String?) async -> String? {
        if let issue = manualResumeSafetyIssue(descriptor) {
            return issue
        }
        if let unavailableCaptureReason {
            if Self.isManualResumeBlockedCaptureReason(unavailableCaptureReason) {
                return unavailableCaptureReason
            }
            if descriptor.automaticResumeUnavailableReason != nil, unavailableCaptureReason != Self.unverifiedStandaloneReason {
                return unavailableCaptureReason
            }
        }
        return nil
    }

    private static func isManualResumeBlockedCaptureReason(_ reason: String) -> Bool {
        blockedCaptureReasonPrefixes.contains(where: reason.hasPrefix)
    }

    private static func hasUnmanagedGeminiKey(in arguments: [String], isManagedAPIProvider: Bool) -> Bool {
        guard !isManagedAPIProvider else { return false }
        var options = arguments[...]
        while let key = options.popFirst() {
            if resumeFlags.contains(key) {
                continue
            }
            guard let value = options.popFirst() else { break }
            if key == "--settings", safeInlineSettings(value, allowCustomModels: true)?["modelProvider"] as? String == "gemini" {
                return true
            }
        }
        return false
    }

    private func manualResumeSafetyIssue(_ descriptor: AgentResumeDescriptor) -> String? {
        if let reason = descriptor.automaticResumeUnavailableReason, reason != Self.unverifiedStartupOptionsReason {
            return reason
        }
        if let providerID = descriptor.providerID, !providerID.isEmpty {
            do {
                _ = try resolveExplicitProviderTarget(providerID)
            } catch {
                return Self.unsupportedAuthMethodReason
            }
        }
        guard
            descriptor.pluginID == Self.pluginID, UUID(uuidString: descriptor.sessionID) != nil,
            descriptor.configurationRoot.hasPrefix("/"),
            !descriptor.configurationRoot.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
            descriptor.projectPath.hasPrefix("/"),
            !descriptor.projectPath.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return "Invalid Antigravity CLI recovery identity or configuration directory."
        }
        guard descriptor.configurationRoots?["ANTIGRAVITY_APP_DATA_DIR"] == nil else {
            return Self.customAppDataReason
        }
        let captured: [String]
        do {
            captured = try Self.capture(descriptor.arguments)
        } catch {
            return error.localizedDescription
        }
        if Self.hasUnmanagedGeminiKey(in: captured, isManagedAPIProvider: isManagedAPIProviderID(descriptor.providerID)) {
            return Self.unmanagedGeminiKeyReason
        }
        do {
            _ = try Self.authenticationEnvironment(descriptor)
        } catch {
            return error.localizedDescription
        }
        return nil
    }

    static func validateStandaloneRecovery(_ arguments: [String], processVersion: String?) throws {
        // Only a proven 1.5 source predates Agent View. A disk downgrade is not
        // evidence about the still-running process or its startup mode.
        if supportedVersion(processVersion ?? "")?.hasPrefix("1.5.") == true {
            return
        }
        var options = arguments[...], noServer = false, agentViewDisabled = false
        while let key = options.popFirst() {
            if resumeFlags.contains(key) {
                noServer = noServer || key == "--no-server"
                continue
            }
            guard let value = options.popFirst() else { break }
            if key == "--settings" {
                // Native --settings takes the last override; an earlier false
                // cannot establish the source mode after a later display override.
                agentViewDisabled = safeInlineSettings(value, allowCustomModels: true)?["agentViewOnStart"] as? Bool == false
            }
        }
        guard noServer, agentViewDisabled else {
            throw AgentResumeConfigurationError(Self.unverifiedStandaloneReason)
        }
    }

    /// Captures safe startup arguments for Resume/Fork snapshots.
    /// - Strips `--gemini_dir` (configurationRoot owns canonical isolation).
    /// - Validates and strips `customModelsConfig` from inline `--settings` so
    ///   ephemeral proxy URLs never enter durable recovery snapshots (D06).
    static func capture(_ arguments: [String]) throws -> [String] {
        let captured: [String]
        do {
            captured = try AgentResumeArguments.capture(
                arguments,
                values: resumeValues,
                flags: resumeFlags,
                ignoredValues: ["--conversation", "--prompt-interactive", "--print", "--prompt", "--gemini_dir"],
                ignoredFlags: ["--continue"],
                aliases: ["-r": "--conversation", "--resume": "--conversation", "-c": "--continue", "-p": "--print", "-i": "--prompt-interactive"],
                forbiddenPositionals: ["agentview", "server"]
            )
        } catch let error as AgentResumeConfigurationError {
            throw AgentResumeConfigurationError(error.message, blocksManualResume: true)
        }
        var options = captured[...]
        var sanitized: [String] = []
        var hasDisplayOverride = false
        while let key = options.popFirst() {
            if resumeFlags.contains(key) {
                sanitized.append(key)
                continue
            }
            guard let value = options.popFirst() else { break }
            if key == "--settings" {
                // Persist only display/authentication selectors. Keys, temporary
                // proxy URLs, and customModelsConfig are rebuilt from live Host
                // settings on Resume (D06).
                guard let parsed = Self.safeInlineSettings(value, allowCustomModels: true) else {
                    throw AgentResumeConfigurationError(Self.customSettingsReason, blocksManualResume: true)
                }
                hasDisplayOverride = hasDisplayOverride || parsed["altScreenMode"] != nil
                if parsed["customModelsConfig"] != nil {
                    if let stripped = Self.strippingCustomModelsConfig(fromInlineSettings: value) {
                        sanitized += ["--settings", stripped]
                    }
                } else {
                    sanitized += ["--settings", value]
                }
            } else {
                sanitized += [key, value]
            }
        }
        return (hasDisplayOverride ? [] : terminalLaunchArguments) + sanitized
    }

    func isManagedAPIProviderID(_ providerID: String?) -> Bool {
        guard let providerID, !providerID.isEmpty else { return false }
        if providerID == AntigravitySettings.legacyGeminiProviderID {
            return true
        }
        return settings.providers.contains(where: { $0.id == providerID })
    }

    public func recoveryDescriptor(sessionID: String, projectPath: String, invocation: AgentResumeInvocation?) async throws -> AgentResumeDescriptor {
        let defaultRoot = defaultConfigRootPath()
        let rawRoot = invocation?.configurationRoots["ANTIGRAVITY_GEMINI_DIR"]
        let root = rawRoot.map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? defaultRoot
        guard invocation?.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil else {
            throw AgentResumeConfigurationError(Self.customAppDataReason, blocksManualResume: true)
        }
        guard root.hasPrefix("/"), !root.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AgentResumeConfigurationError("Invalid Antigravity CLI recovery identity or configuration directory.", blocksManualResume: true)
        }
        if let providerID = invocation?.providerID, !providerID.isEmpty {
            do {
                _ = try resolveExplicitProviderTarget(providerID)
            } catch {
                throw AgentResumeConfigurationError(Self.unsupportedAuthMethodReason, blocksManualResume: true)
            }
        }
        let arguments = try Self.capture(invocation?.arguments ?? [])
        let recognizedManagedAPI = isManagedAPIProviderID(invocation?.providerID)
        let unmanagedKey = (invocation?.hasGeminiAPIKey == true && !recognizedManagedAPI)
            || Self.hasUnmanagedGeminiKey(in: arguments, isManagedAPIProvider: recognizedManagedAPI)
        let credentialLocations = invocation?.providerID == AntigravitySettings.adcProviderID
            ? invocation?.configurationRoots.filter { ["GOOGLE_APPLICATION_CREDENTIALS", "XDG_CONFIG_HOME"].contains($0.key) }
            : nil
        let usesDefaultConfiguration = root == defaultRoot
        if let invocation {
            if invocation.providerID == AntigravitySettings.adcProviderID {
                let probe = AgentResumeDescriptor(
                    pluginID: Self.pluginID, sessionID: sessionID, projectPath: projectPath,
                    configurationRoot: root, usesDefaultConfiguration: usesDefaultConfiguration,
                    providerID: invocation.providerID, configurationRoots: credentialLocations
                )
                do {
                    _ = try Self.authenticationEnvironment(probe)
                } catch let error as AgentResumeConfigurationError {
                    throw AgentResumeConfigurationError(error.message, blocksManualResume: true)
                }
            }
            do {
                try Self.validateStandaloneRecovery(arguments, processVersion: invocation.processVersion)
            } catch {
                if unmanagedKey {
                    throw AgentResumeConfigurationError(Self.unmanagedGeminiKeyReason, blocksManualResume: true)
                }
                if !usesDefaultConfiguration, !isManagedConfigRoot(root) {
                    throw AgentResumeConfigurationError(Self.customConfigDirectoryReason, blocksManualResume: true)
                }
                throw error
            }
        }
        return .init(
            pluginID: Self.pluginID,
            sessionID: sessionID,
            projectPath: projectPath,
            configurationRoot: root,
            usesDefaultConfiguration: usesDefaultConfiguration,
            executable: invocation?.executable ?? command,
            cliVersion: invocation?.version,
            sourceProcessVersion: invocation?.processVersion,
            arguments: arguments,
            automaticResumeUnavailableReason: invocation == nil
                ? Self.unverifiedStartupOptionsReason
                : unmanagedKey
                ? Self.unmanagedGeminiKeyReason
                : nil,
            providerID: invocation?.providerID,
            configurationRoots: credentialLocations
        )
    }

    public func commandForResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
        if let reason = descriptor.automaticResumeUnavailableReason {
            throw AgentResumeConfigurationError(reason)
        }
        guard descriptor.pluginID == Self.pluginID, UUID(uuidString: descriptor.sessionID) != nil, descriptor.configurationRoot.hasPrefix("/"), descriptor.projectPath.hasPrefix("/") else {
            throw AgentResumeConfigurationError("Invalid Antigravity CLI recovery identity or configuration directory.")
        }
        let captured = try Self.capture(descriptor.arguments)
        try Self.validateStandaloneRecovery(captured, processVersion: descriptor.sourceProcessVersion)
        @Dependency(AntigravitySessionClient.self) var sessions
        try await sessions.verify(descriptor.configurationRoot, descriptor.sessionID)
        @Dependency(AgentResumeExecutableClient.self) var executables
        let executable = try await executables.resolve(descriptor.executable, command)
        let standardizedRoot = URL(fileURLWithPath: descriptor.configurationRoot).standardizedFileURL.path
        let isNonDefaultRoot = standardizedRoot != defaultConfigRootPath()
        let isManagedRoot = isManagedConfigRoot(standardizedRoot)
        let target = try resolveResumeTarget(descriptor: descriptor, standardizedRoot: standardizedRoot)
        // R03: Verify managed account root consistency so a restored descriptor
        // can never silently jump to a different account directory.
        if case let .managedGoogle(_, _, targetRoot, _) = target, targetRoot != standardizedRoot {
            throw AgentResumeConfigurationError("The recorded Antigravity account directory no longer matches the registered managed account.")
        }

        var probeEnv = try Self.authenticationEnvironment(descriptor)
        probeEnv = Self.sanitizedProbeEnvironment(for: target, base: probeEnv)
        if isNonDefaultRoot {
            probeEnv["ANTIGRAVITY_GEMINI_DIR"] = standardizedRoot
            if isManagedRoot || target.isManagedGoogle {
                probeEnv["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1"
            }
        }
        let version = try await verifiedCLIVersion(
            executable,
            environment: probeEnv,
            requireManagedIsolation: isManagedRoot || target.isManagedGoogle,
            requireIsolationOn16: isNonDefaultRoot
        )
        let standaloneArgs = try Self.standaloneArguments(captured, version: version)
        let baseEnv = try Self.authenticationEnvironment(descriptor)
        let launch = try await buildAuthenticatedLaunch(
            executable: executable,
            arguments: standaloneArgs + ["--conversation", descriptor.sessionID],
            baseEnvironment: baseEnv,
            baseUnsetEnvironment: [],
            target: target,
            historyRootOverride: isNonDefaultRoot ? standardizedRoot : nil,
            isNewLaunch: false,
            allowCustomModelDefault: false,
            usesStandalone16Mode: Self.usesStandalone16Mode(version)
        )
        return .init(command: launch, expectedConversationID: descriptor.sessionID)
    }

    public func commandForManualResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
        if let issue = manualResumeSafetyIssue(descriptor) {
            throw AgentResumeConfigurationError(issue, blocksManualResume: true)
        }
        @Dependency(AntigravitySessionClient.self) var sessions
        try await sessions.verify(descriptor.configurationRoot, descriptor.sessionID)
        @Dependency(AgentResumeExecutableClient.self) var executables
        let executable = try await executables.resolve(descriptor.executable, command)

        let standardizedRoot = URL(fileURLWithPath: descriptor.configurationRoot).standardizedFileURL.path
        let isNonDefaultRoot = standardizedRoot != defaultConfigRootPath()
        let isManagedRoot = isManagedConfigRoot(standardizedRoot)
        let target = try resolveResumeTarget(descriptor: descriptor, standardizedRoot: standardizedRoot)
        if case let .managedGoogle(_, _, targetRoot, _) = target, targetRoot != standardizedRoot {
            throw AgentResumeConfigurationError("The recorded Antigravity account directory no longer matches the registered managed account.", blocksManualResume: true)
        }

        var probeEnv = try Self.authenticationEnvironment(descriptor)
        probeEnv = Self.sanitizedProbeEnvironment(for: target, base: probeEnv)
        if isNonDefaultRoot {
            probeEnv["ANTIGRAVITY_GEMINI_DIR"] = standardizedRoot
            if isManagedRoot || target.isManagedGoogle {
                probeEnv["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1"
            }
        }
        let version = try await verifiedCLIVersion(
            executable,
            environment: probeEnv,
            requireManagedIsolation: isManagedRoot || target.isManagedGoogle,
            requireIsolationOn16: isNonDefaultRoot
        )
        let arguments = try Self.standaloneManualArguments(descriptor.arguments, version: version)
        let baseEnv = try Self.authenticationEnvironment(descriptor)
        let launch = try await buildAuthenticatedLaunch(
            executable: executable,
            arguments: arguments + ["--conversation", descriptor.sessionID],
            baseEnvironment: baseEnv,
            baseUnsetEnvironment: [],
            target: target,
            historyRootOverride: isNonDefaultRoot ? standardizedRoot : nil,
            isNewLaunch: false,
            allowCustomModelDefault: false,
            usesStandalone16Mode: Self.usesStandalone16Mode(version)
        )
        return .init(command: launch, expectedConversationID: descriptor.sessionID)
    }

    private func resolveResumeTarget(
        descriptor: AgentResumeDescriptor,
        standardizedRoot: String
    ) throws -> ResolvedAuthTarget {
        if let providerID = descriptor.providerID, !providerID.isEmpty {
            return try resolveExplicitProviderTarget(providerID)
        }
        #if os(macOS)
            if let managed = accountRegistry.accounts(Self.pluginID).first(where: {
                URL(fileURLWithPath: $0.path).standardizedFileURL.path == standardizedRoot
            }) {
                return .managedGoogle(
                    accountID: managed.id,
                    alias: managed.alias,
                    configRoot: standardizedRoot,
                    providerID: managed.providerID
                )
            }
        #endif
        return .defaultGoogle(explicitMarker: nil, scrubAPIEnv: false)
    }
}
