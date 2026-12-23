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

/// The Claude Code agent, behind the agent-blind `PluginCore` contract (spec §4).
/// An in-process actor constructed from the compile-time registry.
///
/// All Claude-specific behavior lives here: project scanning, the host-agent
/// hook bridge install, the raw-hook → `PluginEvent` translation (the 30→5 event
/// mapping), keystroke building for response delivery, and notification copy.
/// The per-event behavioral contract is documented in `docs/plugins/claude-code.md`.
///
/// Defensive by mandate (spec §13): this core parses real-world on-disk data
/// (`~/.claude.json`, transcripts) and hook payloads, so it must never trap —
/// `do/try/catch` around every decode, no force-unwraps, skip-and-log malformed
/// entries.
public actor ClaudeCodePluginCore: AgentProviderSelecting, AgentProviderForking, AgentSessionResuming, AgentPluginMaintenance, AgentAccountReporting {
    public static let pluginID = "claude-code"

    private var host: (any PluginHost)?
    var settings = ClaudeCodeSettings()

    private let scanner = ClaudeCodeScanner()
    private let accountReporter = ClaudeAccountReporter()

    @Dependency(ProcessRunner.self) private var processRunner
    @Dependency(SecretsService.self) private var secrets
    @Dependency(StopFinalityClassifier.self) private var stopFinalityClassifier
    #if os(macOS)
        @Dependency(AccountRegistryClient.self) private var accountRegistry
        @Dependency(VaultMetadataClient.self) private var vaultMetadata
        @Dependency(VaultHelperClient.self) private var vaultHelper
    #endif

    private var marketplaceSource = URL(fileURLWithPath: "/")
    private var command = "claude"

    /// Per-`requestID` context retained from `handleIngress` so `deliverResponse`
    /// can translate the structured answer into keystrokes (spec §7.1).
    private var pendingRequests: [String: PendingRequest] = [:]

    #if os(macOS)
        private var watchers: [ClaudeCodeProjectsWatcher] = []
    #endif

    public init() { }

    public func dashboardAccounts() async -> [DashboardAccount] {
        #if os(macOS)
            let aliases = accountRegistry.aliasByPath(Self.pluginID)
        #else
            let aliases: [String: String] = [:]
        #endif
        return await accountReporter.accounts(command: command, roots: claudeConfigRoots(), aliasesByPath: aliases)
    }

    public func managedAccountRootsChanged() async {
        await refreshProjects()
        #if os(macOS)
            stopWatchers()
            startWatchers()
        #endif
    }

    /// Returns static model options for a configured custom API Provider so
    /// Settings → Model Shortcuts never invokes `CtrlXVault` or triggers Touch ID.
    public func customProviderModelOptions(providerID: String) -> [AgentModelOption]? {
        guard let profile = settings.providers.first(where: { $0.id == providerID }) else { return nil }
        let efforts = ClaudeReasoningEffort.allCases.map(\.rawValue)
        let defaultEffort = profile.reasoningEffort?.rawValue
        return profile.modelIDs.map { modelID in
            AgentModelOption(
                id: modelID,
                name: modelID,
                efforts: efforts,
                defaultEffort: defaultEffort,
                contextWindowTokens: profile.contextWindowTokens
            )
        }
    }

    // MARK: - Lifecycle

    public func initialize(_ env: PluginEnv, host: any PluginHost) async throws {
        self.host = host
        // `env.settings` is the authoritative initial settings value (spec §11).
        settings = ClaudeCodeSettings.decode(from: env.settings)
        marketplaceSource = env.marketplaceSource
        command = settings.commandPath
        await refreshProjects()
        #if os(macOS)
            startWatchers()
        #endif
    }

    public func shutdown() async {
        #if os(macOS)
            stopWatchers()
        #endif
        host = nil
    }

    // MARK: - Ingress translation

    /// Parse the raw Claude hook payload and translate it into a `PluginEvent`.
    /// Returns `nil` to drop frames that produce no state change (the dispatcher
    /// no-ops). Reuses `HookAction.from(jsonData:)` for the 30-case parse and the
    /// durable `HookEvent` / `HookEventMessage` semantics for working state and
    /// notification copy (additive phase — those types still live in networking).
    public func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
        // Drop subagent (`Task`) hook events — those carrying an `agent_id` — the
        // way the legacy shared `HookServerService` did for every agent. They
        // describe a subagent's lifecycle, not the main agent's, and must not drive
        // the main session's status: a trailing `SubagentStop` fires ~seconds AFTER
        // the main `Stop` and would flip the just-stopped session back to "Working".
        // `PermissionRequest` is the sole exception. Shared with Codex so neither
        // core can drift (see `CommonHookFields.droppableSubagentEventName`).
        if let dropped = CommonHookFields.droppableSubagentEventName(payload: frame.payload) {
            await log(.debug, "Ignoring subagent hook event: \(dropped)")
            return nil
        }

        let action: HookAction
        do {
            action = try HookAction.from(jsonData: frame.payload)
        } catch {
            await log(.warn, "Dropping unparseable Claude hook payload: \(error)")
            return nil
        }

        // Drop message-less main-agent Stops. Subagents fire the plain `Stop` too
        // (not always with an `agent_id` for the pre-parse drop above to catch);
        // only main-agent stops carry `last_assistant_message`. Applying a
        // message-less one would flip a mid-task session to doneWorking and fire a
        // bogus notification. Co-located with the subagent drop above (rather than
        // buried in the pure/stateless translator) so a stuck-"Working" report is
        // diagnosable from the log.
        if case let .stop(stopBody) = action, stopBody.lastAssistantMessage == nil {
            await log(.debug, "Ignoring message-less Stop hook (subagent stop)")
            return nil
        }

        // Downgrade Stops that are a pause, not a finish (issue #644): Claude
        // also fires Stop when it parks the turn waiting on background tasks /
        // session crons to wake it back up. The payload's arrays alone can't
        // distinguish the two (a task pending termination lingers after a
        // genuinely final message), so when background work is in flight, Apple
        // Intelligence gets the last word on whether the message reads as final.
        // A still-waiting Stop keeps the session "Working" but still surfaces the
        // interim summary as a notification — flavored "still working", not done;
        // the real final Stop drives the done state (and its notification) later.
        // The classifier fails open to `.final`, so a wrong downgrade can't
        // happen on classifier failure — and a wrong keep is just today's
        // behavior. Opt-out per agent via the `detect_false_stops` setting
        // (Settings → Agents → Claude Code).
        if
            settings.detectFalseStops,
            case let .stop(stopBody) = action,
            let message = stopBody.lastAssistantMessage,
            !message.isEmpty {
            let pendingWork = stopBody.pendingBackgroundWork
            if
                !pendingWork.isEmpty,
                // The classifier judges the message alone — no pending-work
                // info reaches the prompt (task descriptions are agent-authored
                // free text that steers the verdict, and even neutral counts
                // anchor it). The labels go to the log below.
                await stopFinalityClassifier.classify(message: message) == .stillWaiting {
                await log(
                    .info,
                    "Stop hook downgraded to still-working — background work in flight "
                        + "(\(pendingWork.joined(separator: ", "))) and the last assistant "
                        + "message doesn't read as final"
                )
                return PluginWorkflowHook.addingEvidence(
                    to: stillWorkingEvent(for: stopBody, frame: frame, summary: message),
                    from: frame, nativeTurnKey: "prompt_id"
                )
            }
        }

        guard
            let output = ClaudeCodeTranslator.translate(
                action: action,
                pluginID: frame.pluginID,
                tmuxPane: frame.tmuxPane,
                contextProjectDir: frame.context["CLAUDE_PROJECT_DIR"],
                // Mint a unique id per ingress frame so each opened form gets a
                // distinct requestID. Claude hooks carry no timestamp/sequence, so
                // this is the only disambiguator between two same-type forms in one
                // session — without it iOS reuses the first form's persisted answer.
                occurrenceID: UUID().uuidString,
                closePaneOnSessionEnd: settings.closePaneOnSessionEnd
            )
        else {
            return nil
        }

        // Retain the per-request context keyed by requestID so a later
        // `deliverResponse` can build the right keystrokes. The open form rides
        // the state's `awaiting*` case; `deliverResponse` clears the entry once
        // answered (a non-awaiting state simply opens no form, so nothing to
        // retract here).
        if let form = output.event.state?.openForm, let pending = output.pending {
            pendingRequests[form.requestID] = pending
        }

        return PluginWorkflowHook.addingEvidence(to: output.event, from: frame, nativeTurnKey: "prompt_id")
    }

    /// Builds the event for a Stop downgraded to still-working (issue #644):
    /// the session keeps its spinner (`.working` emitted explicitly, so the
    /// state is guaranteed regardless of what preceded it) while the user still
    /// gets the turn's summary as a notification — flavored as an interim
    /// update, not a finish. No app actions: a pause must not trigger anything
    /// a real finish can (pane close, markdown-open suggestions). The copy
    /// mirrors the translator's Stop notification (project-name prefix, 256-char
    /// truncation) so the two read as siblings.
    private func stillWorkingEvent(
        for body: StopBody,
        frame: IngressFrame,
        summary: String
    ) -> PluginEvent {
        let projectPath = frame.context["CLAUDE_PROJECT_DIR"] ?? body.cwd
        let projectName = projectPath.flatMap { path in
            path.isEmpty ? nil : URL(fileURLWithPath: path).lastPathComponent
        } ?? ClaudeCodeTranslator.agentDisplayName
        let truncated = summary.count > 256
            ? String(summary.prefix(256)) + "..."
            : summary
        return PluginEvent(
            pluginID: frame.pluginID,
            sessionID: body.sessionId,
            state: .working,
            notification: NotificationSpec(
                title: "Still Working",
                body: "\(projectName): \(truncated)", kind: .progress
            ),
            appActions: [],
            tmuxPane: frame.tmuxPane,
            projectPath: projectPath,
            permissionMode: body.permissionMode
        )
    }

    // MARK: - Response delivery

    /// Translate the structured `AgentResponse` into Claude keystrokes and drive
    /// delivery through the host, then clear the retained context for the request.
    public func deliverResponse(sessionID: String, requestID: String, _ response: AgentResponse) async {
        guard let host else { return }

        let pending = pendingRequests[requestID]
        let deliveries = ClaudeCodeKeystrokes.deliveries(for: response, pending: pending)

        for delivery in deliveries {
            switch delivery {
            case let .text(text):
                await host.sendText(sessionID: sessionID, text)
            case let .keys(keys):
                await host.sendKeys(sessionID: sessionID, keys)
            }
        }

        pendingRequests.removeValue(forKey: requestID)
    }

    // MARK: - Projects

    /// Rescan `~/.claude.json` + `~/.claude/projects/` (and managed + extra config folders)
    /// and push the agent-blind project list to the host.
    public func refreshProjects() async {
        guard let host else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let extraFolders = claudeExtraConfigFolderPaths()
        let projects = scanner.scan(
            home: home,
            additionalConfigFolders: extraFolders
        )
        await host.setProjects(projects)
    }

    // MARK: - Auto-launch

    public func commandForLaunch(projectPath: String) async -> LaunchCommand? {
        try? await commandForLaunch(projectPath: projectPath, providerID: nil)
    }

    public func providerOptions() async -> [AgentProviderOption] {
        settings.providerOptions(managedAccounts: managedSubscriptionProviderOptions())
    }

    private func managedSubscriptionProviderOptions() -> [AgentProviderOption] {
        #if os(macOS)
            return accountRegistry.accounts(Self.pluginID).map { account in
                AgentProviderOption(
                    id: account.providerID,
                    name: "Anthropic · \(account.alias)",
                    kind: .officialSubscription
                )
            }
        #else
            return []
        #endif
    }

    private static func isOfficialSubscriptionProviderID(_ providerID: String?) -> Bool {
        guard let providerID else { return true }
        if providerID == ClaudeCodeSettings.builtInProviderID {
            return true
        }
        #if os(macOS)
            return ManagedSubscriptionProviderID.isOfficialSubscription(providerID, pluginID: Self.pluginID)
        #else
            return false
        #endif
    }

    private func resolvedLaunchProviderID(requested: String?, projectPath: String) -> String? {
        if let requested {
            return requested
        }
        #if os(macOS)
            let cwd = projectPath.isEmpty ? nil : projectPath
            let resolved = try? accountRegistry.resolveLaunchTarget(Self.pluginID, nil, cwd)
            // Longest-prefix project binding wins over any global default
            // (including a custom API Provider default).
            if let resolved, resolved.matchedProjectBinding {
                return resolved.providerID
            }
            if let defaultID = settings.defaultProviderID,
               !Self.isOfficialSubscriptionProviderID(defaultID) {
                return defaultID
            }
            if let resolved {
                return resolved.providerID
            }
        #endif
        if let defaultID = settings.defaultProviderID {
            #if os(macOS)
                if case .managed = ManagedSubscriptionProviderID.parse(defaultID, pluginID: Self.pluginID) {
                    return nil
                }
            #endif
            return defaultID
        }
        return nil
    }

    public func commandForLaunch(projectPath: String, providerID: String?) async throws -> LaunchCommand? {
        try await commandForLaunch(projectPath: projectPath, providerID: providerID, overridingArguments: nil)
    }

    public func commandForLaunch(
        projectPath: String,
        providerID: String?,
        overridingArguments: [String]?
    ) async throws -> LaunchCommand? {
        guard settings.autoRun else { return nil }
        let effectiveProviderID = resolvedLaunchProviderID(requested: providerID, projectPath: projectPath)
        let provider = try await providerConfiguration(effectiveProviderID, preservesConfigDir: false)
        let args: [String] = if let overridingArguments, !overridingArguments.isEmpty {
            provider.arguments + overridingArguments
        } else {
            provider.arguments + provider.modelPickerArguments
        }
        return wrapVaultIfNeeded(LaunchCommand(
            command: settings.commandPath,
            args: args,
            env: provider.environment,
            unsetEnvironment: provider.unsetEnvironment
        ), vaultProxy: provider.vaultProxy)
    }

    public func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch {
        try await commandForFork(sessionID: sessionID, projectPath: projectPath, targetProviderID: nil)
    }

    public func commandForFork(sessionID: String, projectPath: String, targetProviderID: String?) async throws -> AgentForkLaunch {
        try await commandForFork(sessionID: sessionID, projectPath: projectPath, targetProviderID: targetProviderID, locatingWith: nil)
    }

    public func commandForFork(
        sessionID: String,
        projectPath: String,
        targetProviderID: String?,
        locatingWith invocation: AgentResumeInvocation?
    ) async throws -> AgentForkLaunch {
        guard UUID(uuidString: sessionID) != nil else { throw AgentForkError("Invalid Claude Code conversation ID.") }
        @Dependency(AgentForkHistoryClient.self) var history
        let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path
        var candidateRoots: [String] = []
        if let sourceDir = invocation?.configurationRoots["CLAUDE_CONFIG_DIR"], !sourceDir.isEmpty {
            candidateRoots.append(sourceDir)
        }
        for path in claudeConfigRoots().map(\.path) where !candidateRoots.contains(path) {
            candidateRoots.append(path)
        }
        let root = try await history.root(sessionID, candidateRoots, .claude)
        try validateCrossSubscriptionFork(
            sourceRoot: root,
            defaultRoot: defaultRoot,
            targetProviderID: targetProviderID,
            sourceInvocation: invocation
        )
        let usesDefaultRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: defaultRoot).resolvingSymlinksInPath().path
        let provider = try await providerConfiguration(targetProviderID, preservesConfigDir: true)
        var environment = provider.environment
        if !usesDefaultRoot {
            environment["CLAUDE_CONFIG_DIR"] = root
        }
        // Setting even the default root changes where Claude stores .claude.json.
        let unsetEnvironment = Self.unique(provider.unsetEnvironment + (usesDefaultRoot ? ["CLAUDE_CONFIG_DIR"] : []))
        if environment["ANTHROPIC_MODEL"] == nil {
            // Override the resumed transcript's model, but keep an explicit
            // --model from a shell wrapper ahead of this default.
            environment["ANTHROPIC_MODEL"] = try await forkDefaultModel(command: settings.commandPath, projectPath: projectPath, environment: environment, unsetEnvironment: unsetEnvironment)
        }
        return AgentForkLaunch(
            command: wrapVaultIfNeeded(LaunchCommand(
                command: settings.commandPath,
                args: ["--resume", sessionID, "--fork-session"] + provider.arguments + provider.modelPickerArguments,
                env: environment,
                unsetEnvironment: unsetEnvironment
            ), vaultProxy: provider.vaultProxy),
            unsetEnvironment: unsetEnvironment
        )
    }

    /// Rejects native Fork when switching between different official Claude Code
    /// subscription roots (`CLAUDE_CONFIG_DIR`), including managed directories
    /// that were already removed from `accounts.json` without `--purge`.
    /// Preserves unmanaged additional config folders switching back to built-in `anthropic`.
    private func validateCrossSubscriptionFork(
        sourceRoot: String,
        defaultRoot _: String,
        targetProviderID: String?,
        sourceInvocation: AgentResumeInvocation?
    ) throws {
        guard let targetProviderID else { return }
        let normalizedSource = URL(fileURLWithPath: sourceRoot).resolvingSymlinksInPath().path
        #if os(macOS)
            let accountsRoot = accountRegistry.accountsRootDirectory().resolvingSymlinksInPath().path
            let accountsPrefix = accountsRoot.hasSuffix("/") ? accountsRoot : accountsRoot + "/"
            let sourceUnderManagedRoot = normalizedSource.hasPrefix(accountsPrefix)
            let sourceUsedManagedSubscription: Bool = {
                guard let sourceProvider = sourceInvocation?.providerID else { return false }
                if case .managed = ManagedSubscriptionProviderID.parse(sourceProvider, pluginID: Self.pluginID) {
                    return true
                }
                return false
            }()

            if targetProviderID == ClaudeCodeSettings.builtInProviderID {
                let managedPaths = Set(
                    accountRegistry.allManagedRoots(Self.pluginID).map {
                        $0.resolvingSymlinksInPath().path
                    }
                )
                if managedPaths.contains(normalizedSource)
                    || sourceUnderManagedRoot
                    || sourceUsedManagedSubscription {
                    throw AgentForkError(
                        "Native Fork cannot switch between different official Claude Code subscription accounts because Claude Code binds login state to CLAUDE_CONFIG_DIR. Use Context Handoff (--context) to continue under Anthropic (Default)."
                    )
                }
                return
            }
            if case let .managed(shortID) = ManagedSubscriptionProviderID.parse(targetProviderID, pluginID: Self.pluginID) {
                guard let account = accountRegistry.account(Self.pluginID, shortID) else {
                    throw AgentProviderError("The selected Claude Code subscription account '\(targetProviderID)' no longer exists.")
                }
                let targetHome = URL(fileURLWithPath: account.path).resolvingSymlinksInPath().path
                guard normalizedSource == targetHome else {
                    throw AgentForkError(
                        "Native Fork cannot switch between different official Claude Code subscription accounts because Claude Code binds login state to CLAUDE_CONFIG_DIR. Use Context Handoff (--context) to continue under 'Anthropic · \(account.alias)'."
                    )
                }
            }
        #endif
    }

    public func automaticResumeUnavailableReason(_ descriptor: AgentResumeDescriptor, currentVersion: String?) async -> String? {
        guard descriptor.executable != nil else { return "The original process invocation was not recorded. Choose Resume to reopen it explicitly." }
        return AgentCLIVersionPolicy.claudeCode.automaticResumeUnavailableReason(currentVersion)
    }

    public func recoveryDescriptor(sessionID: String, projectPath: String, invocation: AgentResumeInvocation? = nil) async throws -> AgentResumeDescriptor {
        guard UUID(uuidString: sessionID) != nil else { throw AgentForkError("Invalid Claude Code conversation ID.") }
        @Dependency(AgentForkHistoryClient.self) var history
        let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").resolvingSymlinksInPath().path
        let roots = invocation.map { [$0.configurationRoots["CLAUDE_CONFIG_DIR"] ?? defaultRoot] }
            ?? claudeConfigRoots().map(\.path)
        let root = try await history.root(sessionID, roots, .claude)
        let invocationArguments = invocation?.arguments ?? []
        let captured: (arguments: [String], settings: [String: Any]?)
        do {
            captured = try ClaudeProviderModelPicker.extracting(from: invocationArguments)
        } catch {
            throw AgentResumeConfigurationError(error.localizedDescription)
        }
        guard captured.settings == nil || invocation?.providerID != nil else {
            throw AgentResumeConfigurationError("Inline model settings require the original Provider for recovery.")
        }
        let arguments = try Self.resumeArguments(captured.arguments, selection: invocation?.modelSelection)
        return AgentResumeDescriptor(
            pluginID: Self.pluginID,
            sessionID: sessionID,
            projectPath: projectPath,
            configurationRoot: root,
            usesDefaultConfiguration: invocation.map { $0.configurationRoots["CLAUDE_CONFIG_DIR"] == nil } ?? (root == defaultRoot),
            executable: invocation?.executable,
            cliVersion: invocation?.version,
            arguments: arguments,
            automaticResumeUnavailableReason: invocation == nil ? "The original process invocation was not recorded." : AgentCLIVersionPolicy.claudeCode.automaticResumeUnavailableReason(invocation?.version),
            providerID: invocation?.providerID
        )
    }

    private static func resumeArguments(_ arguments: [String], selection: AgentModelSelection? = nil) throws -> [String] {
        var overrides: [(String, String)] = []
        if let selection {
            overrides.append(("--model", selection.model))
            if let effort = selection.effort {
                overrides.append(("--effort", effort))
            }
        }
        return try AgentResumeArguments.capture(
            arguments,
            values: ["--model", "--permission-mode", "--effort", "--fallback-model", "--agent"],
            flags: ["--dangerously-skip-permissions", "--allow-dangerously-skip-permissions", "--brief", "--disable-slash-commands", "--chrome", "--no-chrome"],
            ignoredValues: ["--resume", "--name"],
            ignoredFlags: ["--continue", "--fork-session"],
            aliases: ["-r": "--resume", "-c": "--continue", "-n": "--name"],
            valueOverrides: overrides
        )
    }

    public func commandForLogoutAndResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
        guard Self.isOfficialSubscriptionProviderID(descriptor.providerID) else {
            throw AgentProviderError("Log Out and Log In is not supported for custom API Providers. Do not log out. Update the API key in Settings → Agents → Claude Code → Providers.")
        }
        return try await commandForResume(descriptor).loggingOutFirst(arguments: ["auth", "logout"])
    }

    public func commandForFork(sessionID: String, projectPath: String, inheriting invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        let descriptor = try await recoveryDescriptor(sessionID: sessionID, projectPath: projectPath, invocation: invocation)
        return try await commandForRestore(descriptor, isFork: true, selection: invocation.modelSelection)
    }

    public func commandForResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
        try await commandForRestore(descriptor, isFork: false)
    }

    private func commandForRestore(_ descriptor: AgentResumeDescriptor, isFork: Bool, selection: AgentModelSelection? = nil) async throws -> AgentForkLaunch {
        guard
            descriptor.pluginID == Self.pluginID, UUID(uuidString: descriptor.sessionID) != nil,
            descriptor.configurationRoot.hasPrefix("/"), descriptor.projectPath.hasPrefix("/") else {
            throw AgentForkError("Invalid Claude Code recovery identity.")
        }
        @Dependency(AgentForkHistoryClient.self) var history
        let root = try await history.root(descriptor.sessionID, [descriptor.configurationRoot], .claude)
        let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").resolvingSymlinksInPath().path
        guard !descriptor.usesDefaultConfiguration || root == defaultRoot else {
            throw AgentForkError("The recorded default Claude configuration directory has changed.")
        }
        guard try Self.resumeArguments(descriptor.arguments) == descriptor.arguments else { throw AgentForkError("Invalid Claude Code recovery options.") }
        let arguments = try Self.resumeArguments(descriptor.arguments, selection: selection)
        @Dependency(AgentResumeExecutableClient.self) var executables
        let executable = try await executables.resolve(descriptor.executable, settings.commandPath)
        let provider = try await providerConfiguration(descriptor.providerID, preservesConfigDir: true)
        var environment = provider.environment
        if isFork {
            environment.removeValue(forKey: "ANTHROPIC_MODEL")
        }
        if !descriptor.usesDefaultConfiguration {
            environment["CLAUDE_CONFIG_DIR"] = root
        }
        let unsetEnvironment = Self.unique(provider.unsetEnvironment + (descriptor.usesDefaultConfiguration ? ["CLAUDE_CONFIG_DIR"] : []))
        return AgentForkLaunch(
            command: wrapVaultIfNeeded(LaunchCommand(
                command: executable,
                args: ["--resume", descriptor.sessionID] + (isFork ? ["--fork-session"] : []) + arguments + provider.modelPickerArguments,
                env: environment,
                unsetEnvironment: unsetEnvironment
            ), vaultProxy: provider.vaultProxy),
            unsetEnvironment: unsetEnvironment
        )
    }

    private func wrapVaultIfNeeded(_ command: LaunchCommand, vaultProxy: ClaudeVaultProxySpec?) -> LaunchCommand {
        #if os(macOS)
            if let vaultProxy {
                let proxyArgs = VaultLaunchSpec.buildProxyArguments(
                    pluginID: Self.pluginID,
                    providerID: vaultProxy.providerID,
                    expectURL: vaultProxy.expectURL,
                    envKey: vaultProxy.envKey,
                    baseURLEnvKey: "ANTHROPIC_BASE_URL",
                    unsetKeys: vaultProxy.unsetKeys,
                    targetCommand: command.command,
                    targetArguments: command.args
                )
                return LaunchCommand(
                    command: vaultProxy.binaryPath,
                    args: proxyArgs,
                    env: command.env,
                    unsetEnvironment: command.unsetEnvironment
                )
            }
        #endif
        return command
    }

    // MARK: - Provider launch configuration

    private func providerConfiguration(_ requestedID: String?, preservesConfigDir: Bool = false) async throws -> ClaudeProviderLaunch {
        guard let providerID = requestedID else {
            return ClaudeProviderLaunch(arguments: [], environment: [:], unsetEnvironment: [])
        }
        guard await providerOptions().contains(where: { $0.id == providerID }) else {
            throw AgentProviderError("The selected Claude Code Provider no longer exists in Settings → Agents → Claude Code.")
        }
        if providerID == ClaudeCodeSettings.builtInProviderID {
            let unset = Self.providerEnvironmentKeys + (preservesConfigDir ? [] : ["CLAUDE_CONFIG_DIR"])
            return ClaudeProviderLaunch(
                arguments: [],
                environment: [AgentProviderEnvironment.markerKey: providerID],
                unsetEnvironment: unset
            )
        }
        #if os(macOS)
            if case let .managed(shortID) = ManagedSubscriptionProviderID.parse(providerID, pluginID: Self.pluginID) {
                guard let account = accountRegistry.account(Self.pluginID, shortID) else {
                    throw AgentProviderError("The selected Claude Code subscription account '\(providerID)' no longer exists.")
                }
                var environment = [AgentProviderEnvironment.markerKey: providerID]
                if !preservesConfigDir {
                    environment["CLAUDE_CONFIG_DIR"] = account.path
                }
                return ClaudeProviderLaunch(
                    arguments: [],
                    environment: environment,
                    unsetEnvironment: Self.providerEnvironmentKeys
                )
            }
        #endif
        guard let profile = settings.providers.first(where: { $0.id == providerID }) else {
            throw AgentProviderError("The selected Claude Code Provider no longer exists in Settings → Agents → Claude Code.")
        }
        guard
            ClaudeCodeSettings.isValidProviderID(profile.id),
            ClaudeCodeSettings.isValidEnvironmentKey(profile.environmentKey),
            profile.environmentKey == profile.authKind.environmentKey,
            !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let url = URL(string: profile.baseURL), url.scheme == "http" || url.scheme == "https", url.host != nil,
            AgentProviderModels.isValid(defaultModel: profile.model, models: profile.models),
            profile.contextWindowTokens.map(ClaudeCodeSettings.isValidContextWindowTokens) ?? true
        else {
            throw AgentProviderError("The selected Claude Code Provider has invalid settings. Edit it in Settings → Agents → Claude Code → Providers.")
        }

        #if os(macOS)
            let isVaultBacked = profile.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue
                || vaultMetadata.metadata(Self.pluginID, profile.id) != nil
            if isVaultBacked {
                if let meta = vaultMetadata.metadata(Self.pluginID, profile.id) {
                    let matchesAuth: Bool = switch profile.authKind {
                    case .apiKey:
                        meta.authHeader == .xAPIKey
                    case .authToken:
                        meta.authHeader == .anthropicAuthToken || meta.authHeader == .authorizationBearer
                    }
                    guard matchesAuth else {
                        throw AgentProviderError(
                            "Claude Code Provider '\(profile.name)' auth type (\(profile.authKind.rawValue)) does not match its CtrlXVault binding (\(meta.authHeader.rawValue)). Re-save the API key in Settings → Agents → Claude Code → Providers."
                        )
                    }
                }
                let normalizedURL: String
                do {
                    normalizedURL = try VaultLaunchSpec.normalizedBaseURLString(profile.baseURL)
                } catch {
                    throw AgentProviderError(error.localizedDescription)
                }
                guard let vaultBinary = vaultHelper.resolveBinaryURL() else {
                    throw AgentProviderError(VaultUnavailableReason.helperNotFound.message)
                }
                var environment = [
                    "ANTHROPIC_MODEL": profile.model,
                    AgentProviderEnvironment.markerKey: profile.id,
                ]
                if let contextWindowTokens = profile.contextWindowTokens {
                    environment["CLAUDE_CODE_MAX_CONTEXT_TOKENS"] = String(contextWindowTokens)
                }
                let unset = ["ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]
                return try ClaudeProviderLaunch(
                    arguments: profile.reasoningEffort.map { ["--effort", $0.rawValue] } ?? [],
                    environment: environment,
                    unsetEnvironment: Self.providerEnvironmentKeys,
                    modelPickerArguments: ["--settings", ClaudeProviderModelPicker.settings(for: profile)],
                    vaultProxy: ClaudeVaultProxySpec(
                        binaryPath: vaultBinary.path,
                        providerID: profile.id,
                        expectURL: normalizedURL,
                        envKey: profile.environmentKey,
                        unsetKeys: unset
                    )
                )
            }
        #endif

        let account = AgentProviderKeychainAccount.account(pluginID: Self.pluginID, providerID: profile.id)
        let apiKey: String?
        do {
            apiKey = try await secrets.loadSecret(account)
        } catch {
            throw AgentProviderError("The API key for Claude Code Provider '\(profile.name)' could not be read from Keychain.")
        }
        let resolvedKey: String
        if let apiKey, !apiKey.isEmpty {
            resolvedKey = apiKey
        } else if profile.storageMode == "direct_loopback" {
            resolvedKey = "local-loopback"
        } else {
            throw AgentProviderError("Add an API key for Claude Code Provider '\(profile.name)' in Settings → Agents → Claude Code → Providers.")
        }
        var environment = [
            "ANTHROPIC_BASE_URL": profile.baseURL,
            profile.environmentKey: resolvedKey,
            "ANTHROPIC_MODEL": profile.model,
            AgentProviderEnvironment.markerKey: profile.id,
        ]
        if let contextWindowTokens = profile.contextWindowTokens {
            environment["CLAUDE_CODE_MAX_CONTEXT_TOKENS"] = String(contextWindowTokens)
        }
        return try ClaudeProviderLaunch(
            arguments: profile.reasoningEffort.map { ["--effort", $0.rawValue] } ?? [],
            environment: environment,
            unsetEnvironment: Self.providerEnvironmentKeys,
            modelPickerArguments: ["--settings", ClaudeProviderModelPicker.settings(for: profile)]
        )
    }

    private static let providerEnvironmentKeys = [
        "ANTHROPIC_BASE_URL",
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_MODEL",
        "CLAUDE_CODE_MAX_CONTEXT_TOKENS",
    ]

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    // MARK: - CLI-based plugin install

    public func install(configRoot: String?) async throws -> InstallResult {
        try await cliInstaller().install(configRoot: configRoot)
    }

    public func uninstall(configRoot: String?) async throws {
        try await cliInstaller().uninstall(configRoot: configRoot)
    }

    public func installStatus(configRoot: String?) async -> PluginInstallStatus {
        await cliInstaller().installStatus(configRoot: configRoot)
    }

    public func bundledPluginVersion() async throws -> String {
        try await cliInstaller().bundledVersion()
    }

    public func reinstall(configRoot: String?) async throws -> PluginInstallStatus {
        try await cliInstaller().reinstall(configRoot: configRoot)
    }

    // MARK: - Settings

    public func applySettings(_ raw: Data) async -> SettingsResult {
        let decoded = ClaudeCodeSettings.decode(from: raw)
        let foldersChanged = decoded.additionalConfigFolders != settings.additionalConfigFolders
        settings = decoded
        command = decoded.commandPath
        #if os(macOS)
            if foldersChanged {
                stopWatchers()
                startWatchers()
            }
        #endif
        return .applied
    }

    // MARK: - Private helpers

    private func cliInstaller() -> ClaudeCodeCLIInstaller {
        ClaudeCodeCLIInstaller(
            processRunner: processRunner,
            command: command,
            marketplaceSource: marketplaceSource
        )
    }

    func claudeConfigRoots() -> [URL] {
        let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        var candidates: [URL] = [defaultRoot]
        if let envDir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !envDir.isEmpty {
            candidates.append(URL(fileURLWithPath: envDir))
        }
        #if os(macOS)
            candidates += accountRegistry.allManagedRoots(Self.pluginID)
        #endif
        candidates += settings.additionalConfigFolders.map { URL(fileURLWithPath: $0) }
        var seen = Set<String>()
        return candidates.map(\.standardizedFileURL).filter { seen.insert($0.path).inserted }
    }

    private func claudeExtraConfigFolderPaths() -> [String] {
        var extra: [String] = []
        #if os(macOS)
            extra += accountRegistry.allManagedRoots(Self.pluginID).map(\.path)
        #endif
        extra += settings.additionalConfigFolders
        return Self.unique(extra)
    }

    #if os(macOS)
        private func startWatchers() {
            guard watchers.isEmpty else { return }
            for root in claudeConfigRoots() {
                let projectsPath = root.appendingPathComponent("projects").path
                let created = ClaudeCodeProjectsWatcher(path: projectsPath) { [weak self] in
                    Task { [weak self] in
                        await self?.refreshProjects()
                    }
                }
                created.start()
                watchers.append(created)
            }
        }

        private func stopWatchers() {
            for watcher in watchers {
                watcher.stop()
            }
            watchers = []
        }
    #endif

    private func log(_ level: LogLevel, _ message: String) async {
        // Honor the per-plugin "Log level" setting (Settings → Agents): drop lines
        // below the configured threshold instead of writing every line.
        guard level >= settings.logLevel else { return }
        await host?.log(LogLine(level: level, message: message))
    }
}

private struct ClaudeVaultProxySpec {
    let binaryPath: String
    let providerID: String
    let expectURL: String
    let envKey: String
    let unsetKeys: [String]
}

private struct ClaudeProviderLaunch {
    let arguments: [String]
    let environment: [String: String]
    let unsetEnvironment: [String]
    var modelPickerArguments: [String] = []
    var vaultProxy: ClaudeVaultProxySpec?
}
