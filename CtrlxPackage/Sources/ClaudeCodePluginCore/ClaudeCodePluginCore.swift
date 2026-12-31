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
public actor ClaudeCodePluginCore: AgentProviderSelecting, AgentSourceSessionForking, AgentProviderForking, AgentSessionResuming, AgentPluginMaintenance, AgentAccountReporting {
    public static let pluginID = "claude-code"

    private var host: (any PluginHost)?
    var settings = ClaudeCodeSettings()
    private var settingsLoadError: String?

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

    var forkDefaultModelCache: [ClaudeForkDefaultModelCacheKey: ClaudeForkDefaultModelCacheEntry] = [:]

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
        forkDefaultModelCache.removeAll()
        await refreshProjects()
        #if os(macOS)
            stopWatchers()
            startWatchers()
        #endif
    }

    /// Returns static model options for a configured custom API Provider so
    /// Settings → Model Shortcuts never invokes `CtrlXVault` or triggers Touch ID.
    public func customProviderModelOptions(providerID: String) -> [AgentModelOption]? {
        guard settingsLoadError == nil else { return nil }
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
        do {
            settings = try ClaudeCodeSettings.decodeStrict(from: env.settings)
            settingsLoadError = nil
        } catch {
            settings = ClaudeCodeSettings()
            settingsLoadError = "Could not load Claude Code settings: \(error.localizedDescription)"
        }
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

    private func resolvedLaunchProviderID(requested: String?, projectPath: String) throws -> String? {
        if let requested {
            return requested
        }
        #if os(macOS)
            let cwd = projectPath.isEmpty ? nil : projectPath
            let resolved = try accountRegistry.resolveLaunchTarget(Self.pluginID, nil, cwd)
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
                    return ClaudeCodeSettings.builtInProviderID
                }
            #endif
            return defaultID
        }
        return ClaudeCodeSettings.builtInProviderID
    }

    public func commandForLaunch(projectPath: String, providerID: String?) async throws -> LaunchCommand? {
        try await commandForLaunch(projectPath: projectPath, providerID: providerID, overridingArguments: nil)
    }

    public func commandForLaunch(
        projectPath: String,
        providerID: String?,
        overridingArguments: [String]?
    ) async throws -> LaunchCommand? {
        if let settingsLoadError {
            throw AgentProviderError(settingsLoadError)
        }
        guard settings.autoRun else { return nil }
        let effectiveProviderID = try resolvedLaunchProviderID(requested: providerID, projectPath: projectPath)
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

    public func forkHasSideEffects(for targetProviderID: String?, inheriting: Bool) async -> Bool {
        guard !inheriting, let targetProviderID else { return false }
        return Self.isOfficialSubscriptionProviderID(targetProviderID)
    }

    public func validateFork(
        sessionID: String,
        projectPath: String,
        locatingWith invocation: AgentResumeInvocation?,
        inheriting: Bool,
        targetProviderID: String?
    ) async throws {
        try await validateFork(
            sessionID: sessionID,
            projectPath: projectPath,
            locatingWith: invocation,
            inheriting: inheriting,
            targetProviderID: targetProviderID,
            modelOptions: nil
        )
    }

    public func validateFork(
        sessionID: String,
        projectPath: String,
        locatingWith invocation: AgentResumeInvocation?,
        inheriting: Bool,
        targetProviderID: String?,
        modelOptions: AgentForkModelOptions?
    ) async throws {
        guard UUID(uuidString: sessionID) != nil else { throw AgentForkError("Invalid Claude Code conversation ID.") }
        if inheriting {
            guard modelOptions?.hasExplicitCustomization != true || modelOptions?.policy == .inheritSource && modelOptions?.selection == nil && modelOptions?.customEffort == nil else {
                throw AgentForkError("An inherited Fork cannot override model policy or custom model settings.")
            }
            guard let invocation else {
                throw AgentForkError("The source Agent process configuration is unavailable.")
            }
            let descriptor = try await recoveryDescriptor(sessionID: sessionID, projectPath: projectPath, invocation: invocation)
            @Dependency(AgentResumeExecutableClient.self) var executables
            _ = try await executables.resolve(descriptor.executable, settings.commandPath)
            try await validateCustomProviderPreflight(descriptor.providerID)
            return
        }
        _ = try await prepareForkPlan(
            sessionID: sessionID,
            projectPath: projectPath,
            targetProviderID: targetProviderID,
            locatingWith: invocation,
            modelOptions: modelOptions,
            validateCrossRootDetails: true
        )
    }

    public func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch {
        try await commandForFork(sessionID: sessionID, projectPath: projectPath, targetProviderID: nil, locatingWith: nil, modelOptions: nil)
    }

    public func commandForFork(sessionID: String, projectPath: String, locatingWith invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        try await commandForFork(sessionID: sessionID, projectPath: projectPath, targetProviderID: nil, locatingWith: invocation, modelOptions: nil)
    }

    public func commandForFork(sessionID: String, projectPath: String, targetProviderID: String?) async throws -> AgentForkLaunch {
        try await commandForFork(sessionID: sessionID, projectPath: projectPath, targetProviderID: targetProviderID, locatingWith: nil, modelOptions: nil)
    }

    public func commandForFork(
        sessionID: String,
        projectPath: String,
        targetProviderID: String?,
        locatingWith invocation: AgentResumeInvocation?
    ) async throws -> AgentForkLaunch {
        try await commandForFork(
            sessionID: sessionID,
            projectPath: projectPath,
            targetProviderID: targetProviderID,
            locatingWith: invocation,
            modelOptions: nil
        )
    }

    public func commandForFork(
        sessionID: String,
        projectPath: String,
        targetProviderID: String?,
        locatingWith invocation: AgentResumeInvocation?,
        modelOptions: AgentForkModelOptions?
    ) async throws -> AgentForkLaunch {
        let mightCrossRoot = targetProviderID != nil && Self.isOfficialSubscriptionProviderID(targetProviderID)
        let plan: PreparedClaudeForkPlan
        do {
            plan = try await prepareForkPlan(
                sessionID: sessionID,
                projectPath: projectPath,
                targetProviderID: targetProviderID,
                locatingWith: invocation,
                modelOptions: modelOptions,
                validateCrossRootDetails: true
            )
        } catch {
            if mightCrossRoot {
                throw AgentForkPreflightError(error)
            }
            throw error
        }

        if let crossRoot = plan.crossRoot {
            let provider: ClaudeProviderLaunch
            do {
                provider = try await providerConfiguration(plan.effectiveTargetProviderID, preservesConfigDir: false)
            } catch {
                throw AgentForkPreflightError(error)
            }
            var environment = provider.environment
            if crossRoot.usesDefaultRoot {
                environment.removeValue(forKey: "CLAUDE_CONFIG_DIR")
            } else {
                environment["CLAUDE_CONFIG_DIR"] = crossRoot.targetRoot
            }
            // Setting even the default root changes where Claude stores .claude.json.
            let unsetEnvironment = Self.unique(provider.unsetEnvironment + (crossRoot.usesDefaultRoot ? ["CLAUDE_CONFIG_DIR"] : []))

            var providerArgs = provider.arguments
            let modelArgs: [String]
            if let selection = plan.modelSelection {
                environment.removeValue(forKey: "ANTHROPIC_MODEL")
                if selection.effort != nil {
                    providerArgs = Self.strippingEffortFlag(from: providerArgs)
                }
                modelArgs = Self.forkModelOverrideArguments(for: selection)
            } else {
                modelArgs = []
                if environment["ANTHROPIC_MODEL"] == nil {
                    do {
                        environment["ANTHROPIC_MODEL"] = try await forkDefaultModel(
                            command: settings.commandPath,
                            projectPath: projectPath,
                            environment: environment,
                            unsetEnvironment: unsetEnvironment
                        )
                    } catch {
                        let guidance = "Could not resolve default model for \(crossRoot.targetLabel): \(error.localizedDescription) Choose a custom Model / Reasoning Effort in Fork and retry."
                        throw AgentForkPreflightError(AgentForkError(guidance))
                    }
                }
            }

            // R5/R7: Re-verify Workflow Room membership / delegation authorization and
            // persist write-ahead anti-duplicate guard AFTER async preflight, provider
            // configuration, and default-model probing, right before cloning the transcript.
            do {
                try await AgentForkCopyTracker.current?.verifyBeforeMutatingCopy()
                try await AgentForkCopyTracker.current?.prepareForMutatingCopy()
                try AgentForkCopyTracker.current?.assertCopyStillAuthorizedSynchronously()
            } catch {
                throw AgentForkPreflightError(error)
            }

            // All preflight validation succeeded. Clone transcript atomically into
            // a brand-new UUID under the target CLAUDE_CONFIG_DIR.
            @Dependency(ClaudeForkCloneClient.self) var cloneClient
            let newSessionID: String
            do {
                newSessionID = try await cloneClient.cloneSession(ClaudeForkCloneRequest(
                    sourceSessionID: sessionID,
                    sourceFilePath: crossRoot.sourceFilePath,
                    targetConfigRoot: crossRoot.targetRoot,
                    projectPath: projectPath,
                    sourceWorkingDirectory: crossRoot.sourceWorkingDirectory
                ))
            } catch {
                // Failed clone always rolls back temp/partial target files; safe to retry.
                throw AgentForkPreflightError(error)
            }

            let recovery = Self.crossAccountRecoveryCommand(
                command: settings.commandPath,
                targetRoot: crossRoot.targetRoot,
                usesDefaultRoot: crossRoot.usesDefaultRoot,
                sessionID: newSessionID,
                projectPath: projectPath
            )
            let created = AgentForkCreatedSession(
                pluginID: Self.pluginID,
                targetAccountLabel: crossRoot.targetLabel,
                targetConfigRoot: crossRoot.targetRoot,
                targetUsesDefaultRoot: crossRoot.usesDefaultRoot,
                sessionID: newSessionID,
                projectPath: projectPath,
                recoveryCommand: recovery
            )
            return AgentForkLaunch(
                command: wrapVaultIfNeeded(LaunchCommand(
                    command: settings.commandPath,
                    args: ["--resume", newSessionID] + providerArgs + modelArgs + provider.modelPickerArguments,
                    env: environment,
                    unsetEnvironment: unsetEnvironment
                ), vaultProxy: provider.vaultProxy),
                unsetEnvironment: unsetEnvironment,
                createdSession: created
            )
        }

        let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path
        let usesDefaultRoot = URL(fileURLWithPath: plan.sourceRoot).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: defaultRoot).resolvingSymlinksInPath().path
        let provider = try await providerConfiguration(plan.effectiveTargetProviderID, preservesConfigDir: true)
        var environment = provider.environment
        if !usesDefaultRoot {
            environment["CLAUDE_CONFIG_DIR"] = plan.sourceRoot
        }
        // Setting even the default root changes where Claude stores .claude.json.
        let unsetEnvironment = Self.unique(provider.unsetEnvironment + (usesDefaultRoot ? ["CLAUDE_CONFIG_DIR"] : []))

        var providerArgs = provider.arguments
        let modelArgs: [String]
        if let selection = plan.modelSelection {
            environment.removeValue(forKey: "ANTHROPIC_MODEL")
            if selection.effort != nil {
                providerArgs = Self.strippingEffortFlag(from: providerArgs)
            }
            modelArgs = Self.forkModelOverrideArguments(for: selection)
        } else {
            modelArgs = []
            if environment["ANTHROPIC_MODEL"] == nil {
                // Override the resumed transcript's model, but keep an explicit
                // --model from a shell wrapper ahead of this default.
                environment["ANTHROPIC_MODEL"] = try await forkDefaultModel(
                    command: settings.commandPath,
                    projectPath: projectPath,
                    environment: environment,
                    unsetEnvironment: unsetEnvironment
                )
            }
        }
        return AgentForkLaunch(
            command: wrapVaultIfNeeded(LaunchCommand(
                command: settings.commandPath,
                args: ["--resume", sessionID, "--fork-session"] + providerArgs + modelArgs + provider.modelPickerArguments,
                env: environment,
                unsetEnvironment: unsetEnvironment
            ), vaultProxy: provider.vaultProxy),
            unsetEnvironment: unsetEnvironment
        )
    }

    private struct ClaudeCrossRootPlan: Sendable {
        let targetRoot: String
        let targetLabel: String
        let usesDefaultRoot: Bool
        let sourceFilePath: String
        let sourceWorkingDirectory: String?
    }

    private struct PreparedClaudeForkPlan: Sendable {
        let sourceRoot: String
        let effectiveTargetProviderID: String?
        let modelSelection: AgentModelSelection?
        let crossRoot: ClaudeCrossRootPlan?
    }

    private func prepareForkPlan(
        sessionID: String,
        projectPath: String,
        targetProviderID: String?,
        locatingWith invocation: AgentResumeInvocation?,
        modelOptions: AgentForkModelOptions?,
        validateCrossRootDetails: Bool
    ) async throws -> PreparedClaudeForkPlan {
        guard UUID(uuidString: sessionID) != nil else { throw AgentForkError("Invalid Claude Code conversation ID.") }
        // `targetProviderID == nil` explicitly means Current CLI configuration;
        // never re-derive a source Provider from `invocation?.providerID` here
        // (R03/R13: keeps `forkHasSideEffects` and explicit CLI-config choices aligned).
        let effectiveTargetProviderID = targetProviderID
        @Dependency(AgentForkHistoryClient.self) var history
        var candidateRoots: [String] = []
        if let sourceDir = invocation?.configurationRoots["CLAUDE_CONFIG_DIR"], !sourceDir.isEmpty {
            candidateRoots.append(sourceDir)
        }
        for path in claudeConfigRoots().map(\.path) where !candidateRoots.contains(path) {
            candidateRoots.append(path)
        }
        let root = try await history.root(sessionID, candidateRoots, .claude)
        let normalizedSource = URL(fileURLWithPath: root).resolvingSymlinksInPath().path

        let officialTarget = try resolveOfficialTargetRoot(targetProviderID: effectiveTargetProviderID)
        let isCrossRoot = officialTarget.map { $0.root != normalizedSource } ?? false

        let modelSelection = try resolveForkModelPlan(
            isCrossRoot: isCrossRoot,
            invocation: invocation,
            modelOptions: modelOptions
        )

        var crossRootPlan: ClaudeCrossRootPlan?
        if isCrossRoot, let officialTarget {
            let sourceFilePath: String
            if validateCrossRootDetails {
                let location = try await history.locate(sessionID, [root], .claude)
                sourceFilePath = location.filePath
            } else {
                sourceFilePath = ""
            }
            crossRootPlan = ClaudeCrossRootPlan(
                targetRoot: officialTarget.root,
                targetLabel: officialTarget.label,
                usesDefaultRoot: officialTarget.usesDefaultRoot,
                sourceFilePath: sourceFilePath,
                sourceWorkingDirectory: invocation?.workingDirectory
            )
        } else if let effectiveTargetProviderID {
            try await validateCustomProviderPreflight(effectiveTargetProviderID)
        }

        return PreparedClaudeForkPlan(
            sourceRoot: root,
            effectiveTargetProviderID: effectiveTargetProviderID,
            modelSelection: modelSelection,
            crossRoot: crossRootPlan
        )
    }

    /// Read-only preflight for Claude custom API Providers shared by explicit
    /// and inherited Worktree Fork paths (R19 sibling): checks profile fields,
    /// Vault auth header compatibility, strict Vault URL normalization, and
    /// Vault Helper binary presence without reading secrets or triggering Touch ID.
    private func validateCustomProviderPreflight(_ providerID: String?) async throws {
        guard let providerID else { return }
        guard await providerOptions().contains(where: { $0.id == providerID }) else {
            throw AgentProviderError("The selected Claude Code Provider no longer exists in Settings → Agents → Claude Code.")
        }
        guard let profile = settings.providers.first(where: { $0.id == providerID }) else { return }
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
            let vaultMeta: VaultProviderMetadata?
            do {
                vaultMeta = try vaultMetadata.metadataThrowing(Self.pluginID, profile.id)
            } catch {
                throw AgentProviderError("Could not read CtrlXVault metadata index (~/.ctrlx/vault/providers.json): \(error.localizedDescription)")
            }
            let isVaultBacked = profile.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue
                || vaultMeta != nil
            if isVaultBacked {
                if let meta = vaultMeta {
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
                do {
                    _ = try VaultLaunchSpec.normalizedBaseURLString(profile.baseURL)
                } catch {
                    throw AgentProviderError(error.localizedDescription)
                }
                guard vaultHelper.resolveBinaryURL() != nil else {
                    throw AgentProviderError(VaultUnavailableReason.helperNotFound.message)
                }
            }
        #endif
    }

    private func resolveOfficialTargetRoot(
        targetProviderID: String?
    ) throws -> (root: String, label: String, usesDefaultRoot: Bool)? {
        guard let targetProviderID else { return nil }
        if targetProviderID == ClaudeCodeSettings.builtInProviderID {
            let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude")
                .resolvingSymlinksInPath()
                .path
            return (defaultRoot, "Anthropic (Default)", true)
        }
        #if os(macOS)
            if case let .managed(shortID) = ManagedSubscriptionProviderID.parse(targetProviderID, pluginID: Self.pluginID) {
                guard let account = accountRegistry.accountByID(Self.pluginID, shortID) else {
                    throw AgentProviderError("The selected Claude Code subscription account '\(targetProviderID)' no longer exists.")
                }
                let targetHome = URL(fileURLWithPath: account.path).resolvingSymlinksInPath().path
                return (targetHome, "Anthropic · \(account.alias)", false)
            }
        #endif
        return nil
    }

    private static func validateClaudeEffort(_ effort: String) throws {
        guard !effort.isEmpty, ClaudeReasoningEffort(rawValue: effort) != nil else {
            let supported = ClaudeReasoningEffort.allCases.map(\.rawValue).joined(separator: ", ")
            throw AgentForkError("Unsupported Claude Code reasoning effort '\(effort)'. Choose one of: \(supported).")
        }
    }

    private static func validateForkModelToken(_ model: String) throws {
        guard
            !model.isEmpty,
            !model.hasPrefix("-"),
            model.utf8.count <= 199,
            !model.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) else {
            throw AgentForkError("Choose a valid custom model ID without a leading '-' or whitespace.")
        }
    }

    private func resolveForkModelPlan(
        isCrossRoot: Bool,
        invocation: AgentResumeInvocation?,
        modelOptions: AgentForkModelOptions?
    ) throws -> AgentModelSelection? {
        let sourceModel = invocation?.modelSelection ?? invocation.flatMap { Self.extractStartupModelSelection(from: $0.arguments) }

        switch modelOptions?.policy {
        case .custom:
            guard let selection = modelOptions?.selection, !selection.model.isEmpty else {
                throw AgentForkError("Choose a custom model ID to Fork with custom model settings.")
            }
            try Self.validateForkModelToken(selection.model)
            if let effort = selection.effort, !effort.isEmpty {
                try Self.validateClaudeEffort(effort)
            }
            return selection
        case .targetDefault:
            return nil
        case .inheritSource:
            if let customEffort = modelOptions?.customEffort {
                try Self.validateClaudeEffort(customEffort)
            }
            guard var inherited = sourceModel else {
                throw AgentForkError(
                    "The source session's current model could not be determined. Choose Target Account Default or a custom Model / Reasoning Effort in Fork and retry."
                )
            }
            try Self.validateForkModelToken(inherited.model)
            if let customEffort = modelOptions?.customEffort {
                inherited.effort = customEffort
            }
            return inherited
        case nil:
            if let customEffort = modelOptions?.customEffort {
                try Self.validateClaudeEffort(customEffort)
                guard var inherited = sourceModel else {
                    throw AgentForkError(
                        "The source session's current model could not be determined for --effort \(customEffort). Specify --model or choose Target Account Default and retry."
                    )
                }
                try Self.validateForkModelToken(inherited.model)
                inherited.effort = customEffort
                return inherited
            }
            if isCrossRoot {
                if let sourceModel {
                    try Self.validateForkModelToken(sourceModel.model)
                }
                return sourceModel
            }
            return nil
        }
    }

    private static func forkModelOverrideArguments(for selection: AgentModelSelection) -> [String] {
        var args = ["--model", selection.model]
        if let effort = selection.effort, !effort.isEmpty {
            args += ["--effort", effort]
        }
        return args
    }

    private static func strippingEffortFlag(from arguments: [String]) -> [String] {
        var filtered: [String] = []
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--effort" {
                index += 2
                continue
            }
            if arg.hasPrefix("--effort=") {
                index += 1
                continue
            }
            filtered.append(arg)
            index += 1
        }
        return filtered
    }

    private static func shellSingleQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func crossAccountRecoveryCommand(
        command: String,
        targetRoot: String,
        usesDefaultRoot: Bool,
        sessionID: String,
        projectPath: String
    ) -> String {
        let cdPrefix = "cd \(shellSingleQuoted(projectPath)) && env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u ANTHROPIC_BASE_URL"
        if usesDefaultRoot {
            return "\(cdPrefix) -u CLAUDE_CONFIG_DIR \(shellSingleQuoted(command)) --resume \(sessionID)"
        }
        return "\(cdPrefix) CLAUDE_CONFIG_DIR=\(shellSingleQuoted(targetRoot)) \(shellSingleQuoted(command)) --resume \(sessionID)"
    }

    /// Extracts a confirmable startup model (and optional reasoning effort) from
    /// Claude Code CLI launch arguments (`--model`, `--effort`).
    public static func extractStartupModelSelection(from arguments: [String]) -> AgentModelSelection? {
        var model: String?
        var effort: String?
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--" { break }
            if arg == "--model", index + 1 < arguments.count {
                let candidate = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty { model = candidate }
                index += 2
                continue
            }
            if arg.hasPrefix("--model=") {
                let candidate = String(arg.dropFirst("--model=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty { model = candidate }
                index += 1
                continue
            }
            if arg == "--effort", index + 1 < arguments.count {
                let candidate = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty { effort = candidate }
                index += 2
                continue
            }
            if arg.hasPrefix("--effort=") {
                let candidate = String(arg.dropFirst("--effort=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty { effort = candidate }
                index += 1
                continue
            }
            index += 1
        }
        guard let model, !model.isEmpty else { return nil }
        return AgentModelSelection(model: model, effort: effort)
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
                guard let account = accountRegistry.accountByID(Self.pluginID, shortID) else {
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
            let vaultMeta: VaultProviderMetadata?
            do {
                vaultMeta = try vaultMetadata.metadataThrowing(Self.pluginID, profile.id)
            } catch {
                throw AgentProviderError("Could not read CtrlXVault metadata index (~/.ctrlx/vault/providers.json): \(error.localizedDescription)")
            }
            let isVaultBacked = profile.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue
                || vaultMeta != nil
            if isVaultBacked {
                if let meta = vaultMeta {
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
        let decoded: ClaudeCodeSettings
        do {
            decoded = try ClaudeCodeSettings.decodeStrict(from: raw)
        } catch {
            return .error(field: "settings", message: "Invalid Claude Code settings: \(error.localizedDescription)")
        }
        let foldersChanged = decoded.additionalConfigFolders != settings.additionalConfigFolders
        settings = decoded
        settingsLoadError = nil
        command = decoded.commandPath
        forkDefaultModelCache.removeAll()
        #if os(macOS)
            if foldersChanged {
                stopWatchers()
                startWatchers()
            }
        #endif
        return .applied
    }

    /// Applies an external on-disk `settings.json` reload. Unlike GUI saves
    /// (which roll back disk on rejection), a corrupt or unreadable file on
    /// disk marks the plugin fail-closed for new launches until valid settings
    /// are loaded again.
    public func reloadSettingsFromDisk(_ raw: Data) async -> SettingsResult {
        let result = await applySettings(raw)
        if case let .error(_, message) = result {
            settingsLoadError = message
        }
        return result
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
