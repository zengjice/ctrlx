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
            throw AgentResumeConfigurationError("The source Antigravity launch was not verified as a standalone conversation. Resume this session in its original terminal.")
        }
    }

    /// Captures safe startup arguments for Resume/Fork snapshots.
    /// - Strips `--gemini_dir` (configurationRoot owns canonical isolation).
    /// - Validates and strips `customModelsConfig` from inline `--settings` so
    ///   ephemeral proxy URLs never enter durable recovery snapshots (D06).
    static func capture(_ arguments: [String]) throws -> [String] {
        let captured = try AgentResumeArguments.capture(
            arguments,
            values: resumeValues,
            flags: resumeFlags,
            ignoredValues: ["--conversation", "--prompt-interactive", "--print", "--prompt", "--gemini_dir"],
            ignoredFlags: ["--continue"],
            aliases: ["-r": "--conversation", "--resume": "--conversation", "-c": "--continue", "-p": "--print", "-i": "--prompt-interactive"],
            forbiddenPositionals: ["agentview", "server"]
        )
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
                    throw AgentResumeConfigurationError("Custom Antigravity startup settings must be resumed in the terminal.")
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
            throw AgentResumeConfigurationError("Custom Antigravity app-data directories must be resumed in the terminal.")
        }
        let arguments = try Self.capture(invocation?.arguments ?? [])
        if let invocation {
            try Self.validateStandaloneRecovery(arguments, processVersion: invocation.processVersion)
        }
        let recognizedManagedAPI = isManagedAPIProviderID(invocation?.providerID)
        let unmanagedKey = !recognizedManagedAPI && arguments.contains(where: {
            Self.safeInlineSettings($0, allowCustomModels: true)?["modelProvider"] as? String == "gemini"
        })
        let credentialLocations = invocation?.providerID == AntigravitySettings.adcProviderID
            ? invocation?.configurationRoots.filter { ["GOOGLE_APPLICATION_CREDENTIALS", "XDG_CONFIG_HOME"].contains($0.key) }
            : nil
        return .init(
            pluginID: Self.pluginID,
            sessionID: sessionID,
            projectPath: projectPath,
            configurationRoot: root,
            usesDefaultConfiguration: root == defaultRoot,
            executable: invocation?.executable ?? command,
            cliVersion: invocation?.version,
            sourceProcessVersion: invocation?.processVersion,
            arguments: arguments,
            automaticResumeUnavailableReason: invocation == nil
                ? "The Antigravity CLI startup options have not been verified."
                : unmanagedKey
                ? "This Gemini API key was not configured by CtrlX. Resume it in its original terminal environment."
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
        return .init(command: launch)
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
