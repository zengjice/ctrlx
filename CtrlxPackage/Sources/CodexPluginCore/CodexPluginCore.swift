import ClaudeCodePluginCore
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

/// The OpenAI Codex CLI agent, behind the agent-blind `PluginCore` contract.
/// An in-process actor constructed from the compile-time registry.
///
/// All Codex-specific behavior lives here: project scanning of
/// `~/.codex/sessions/` rollout files, the pane↔session correlation file at
/// `~/.ctrlx/codex-sessions/<tmux_pane>.json` (core-internal — spec §12),
/// the hook-bridge install, the raw-hook → `PluginEvent` translation, and
/// keystroke building. The per-event behavioral contract is documented in
/// `docs/plugins/codex.md`.
///
/// Defensive by mandate (spec §13): never trap on hostile on-disk data.
public actor CodexPluginCore: PluginNativePermissionIngress, PluginQuestionAnswering, AgentProviderSelecting, AgentSourceSessionForking, AgentProviderForking, AgentSessionResuming, AgentPluginMaintenance, AgentAccountReporting {
    public static let pluginID = "codex"
    public nonisolated let distribution: CodexDistribution

    private var host: (any PluginHost)?
    private var settings = CodexSettings()
    private var settingsLoadError: String?

    private let scanner: CodexScanner
    private var correlation: CodexSessionCorrelation
    private let correlationWasInjected: Bool
    private let configReader = CodexConfigReader()
    private let postureReader = CodexRolloutPostureReader()
    private let accountReporter = CodexAccountReporter()

    @Dependency(ProcessRunner.self) private var processRunner
    @Dependency(SecretsService.self) private var secrets
    #if os(macOS)
        @Dependency(AccountRegistryClient.self) private var accountRegistry
        @Dependency(VaultMetadataClient.self) private var vaultMetadata
        @Dependency(VaultHelperClient.self) private var vaultHelper
    #endif

    private var marketplaceSource = URL(fileURLWithPath: "/")
    private var command = "codex"
    private var stateDirectory: URL?

    /// Base URL of the Mac-local OTLP receiver (e.g. `http://127.0.0.1:24318`),
    /// from `PluginEnv`. Used to build the `-c otel.…` launch overrides that
    /// point Codex's OTLP log export here (issue #602). `nil` when no receiver
    /// is running, in which case Codex launches with no OTEL overrides.
    private var otlpReceiverEndpoint: URL?

    /// Per-`requestID` context retained from `handleIngress` so `deliverResponse`
    /// can translate the structured answer into keystrokes (spec §7.1).
    private var pendingRequests: [String: PendingRequest] = [:]
    private var nativePendingRequests: [String: PendingRequest] = [:]
    private var notifiedQuestionCalls: [String: Set<String>] = [:]
    private var questions: [String: CodexQuestionNotification] = [:]
    private var answeredQuestionIndices: [String: Set<Int>] = [:]

    /// Per-session reviewer snapshots (issue #585, multi-session divergence):
    /// what the session's CODEX_HOME `config.toml` said when the session
    /// started — the same value Codex itself loaded. `approvals_reviewer` is a
    /// GLOBAL file but a PER-SESSION runtime value: a TUI "Approve for me"
    /// toggle overrides only the toggling session's turn context while
    /// persisting the new value globally, so with two live sessions the file
    /// and a session's actual posture can diverge. See
    /// `approvalsReviewer(for:)` for how the snapshot gates suppression.
    private var reviewerSnapshots: [String: CodexApprovalsReviewer] = [:]

    /// Per-session cache of the last RESOLVED effective posture, so the
    /// per-tool events that only feed the permission-mode chip (`PreToolUse`
    /// / `PostToolUse` / `Stop`) don't re-read the rollout file on every tool
    /// call. Refreshed by every full resolution (session start, turn start,
    /// permission request) — see `approvalsReviewer(for:)`.
    private var reviewerPostures: [String: CodexApprovalsReviewer] = [:]

    #if os(macOS)
        private var watchers: [CodexSessionsWatcher] = []
        private var watchedRootPaths: Set<String> = []

        /// Panes confirmed running a `codex` process on the previous monitor tick.
        /// A recorded pane dropping out of this set means its Codex process exited.
        private var previouslyAlivePanes: Set<String> = []
        private var sessionEndOrigins: [String: PluginEventOrigin] = [:]
        /// On its first tick the monitor reconciles correlation files left over
        /// from a prior app run instead of reporting them as fresh session ends.
        private var didReconcileOrphans = false
        private var sessionEndMonitor: Task<Void, Never>?

        /// How often to poll for Codex process exits (seconds). Codex CLI emits no
        /// `SessionEnd` hook, so this poll is the only end signal.
        private static let sessionEndPollSeconds: Double = 5
    #endif

    public init(distribution: CodexDistribution = .codex) {
        self.distribution = distribution
        self.scanner = CodexScanner(distribution: distribution)
        self.correlation = .live(pluginID: distribution.pluginID)
        self.correlationWasInjected = false
        self.settings = distribution.settings(from: Data())
        self.command = distribution.command
    }

    /// Test seam: inject the pane↔session correlation store so a test can point
    /// it at a temp directory instead of the real `~/.ctrlx/codex-sessions/`.
    init(correlation: CodexSessionCorrelation, distribution: CodexDistribution = .codex) {
        self.distribution = distribution
        self.scanner = CodexScanner(distribution: distribution)
        self.correlation = correlation
        self.correlationWasInjected = true
        self.settings = distribution.settings(from: Data())
        self.command = distribution.command
    }

    // MARK: - Lifecycle

    public func dashboardAccounts() async -> [DashboardAccount] {
        guard distribution == .codex else { return [] }
        #if os(macOS)
            let aliases = accountRegistry.aliasByPath(CodexPluginCore.pluginID)
        #else
            let aliases: [String: String] = [:]
        #endif
        return await accountReporter.accounts(command: command, roots: codexSubscriptionRoots(), aliasesByPath: aliases)
    }

    /// Call after managed subscription accounts or `~/.ctrlx/a/` directories
    /// change so session watchers, hooks, and project discovery track the
    /// updated roots idempotently.
    public func managedAccountRootsChanged() async {
        guard distribution == .codex else { return }
        #if os(macOS)
            await syncCleanAPIRootIfNeeded(restartWatchersIfMissing: false)
            stopWatchers()
            startWatchers()
        #endif
        await refreshProjects()
    }

    /// Returns static model options for a configured custom API Provider so
    /// Settings → Model Shortcuts never invokes `CtrlXVault` or triggers Touch ID.
    public func customProviderModelOptions(providerID: String) -> [AgentModelOption]? {
        guard settingsLoadError == nil else { return nil }
        guard let profile = settings.providers.first(where: { $0.id == providerID }) else { return nil }
        let efforts = CodexReasoningEffort.allCases.map(\.rawValue)
        let defaultEffort = profile.reasoningEffort?.rawValue
        return profile.modelIDs.map { modelID in
            AgentModelOption(id: modelID, name: modelID, efforts: efforts, defaultEffort: defaultEffort)
        }
    }

    public func initialize(_ env: PluginEnv, host: any PluginHost) async throws {
        if !correlationWasInjected {
            correlation = .live(stateDirectory: env.stateDir, pluginID: distribution.pluginID)
        }
        self.host = host
        // `env.settings` is the authoritative initial settings value (spec §11).
        do {
            settings = try distribution.settingsStrict(from: env.settings)
            settingsLoadError = nil
        } catch {
            settings = distribution.settings(from: Data())
            settingsLoadError = "Could not load \(distribution.displayName) settings: \(error.localizedDescription)"
        }
        marketplaceSource = env.marketplaceSource
        stateDirectory = env.stateDir
        otlpReceiverEndpoint = env.otlpReceiverEndpoint
        command = settings.commandPath
        do {
            try await synchronizeProviders(settings)
        } catch {
            await log(.warn, error.localizedDescription)
        }
        await refreshProjects()
        #if os(macOS)
            await syncCleanAPIRootIfNeeded(restartWatchersIfMissing: false)
            startWatchers()
            startSessionEndMonitor()
        #endif
    }

    public func shutdown() async {
        notifiedQuestionCalls.removeAll()
        questions.removeAll()
        answeredQuestionIndices.removeAll()
        #if os(macOS)
            stopWatchers()
            stopSessionEndMonitor()
        #endif
        host = nil
    }

    public func chatQuestions(requestIDs: [String]) async -> [AgentChatForm] {
        requestIDs.compactMap { id in
            guard let question = questions[id], !question.isSecret, case let .askUserQuestion(request) = question.form.request else { return nil }
            let completed = answeredQuestionIndices[id] ?? []
            let remaining = request.questions.enumerated().filter { !completed.contains($0.offset) }.map(\.element)
            return remaining.isEmpty ? nil : .init(requestID: id, request: .askUserQuestion(.init(questions: remaining)))
        }
    }

    public func answerQuestion(sessionID: String, requestID: String, answers: [QuestionAnswer], activeRequestIDs: Set<String>? = nil, terminal: PluginQuestionTerminal) async throws {
        guard let question = questions[requestID], !question.isSecret, case let .askUserQuestion(request) = question.form.request else {
            throw CodexQuestionAnswer.failure
        }
        let prefix = String(requestID.dropLast(question.callID.count))
        let all = questions.filter { $0.key.hasPrefix(prefix) && $0.value.isAsync == question.isAsync && (activeRequestIDs?.contains($0.key) ?? true) }.flatMap { id, value -> [AskUserQuestionRequest.Question] in
            if case let .askUserQuestion(request) = value.form.request {
                let completed = answeredQuestionIndices[id] ?? []
                return request.questions.enumerated().filter { !completed.contains($0.offset) }.map(\.element)
            }
            return []
        }
        let completed = answeredQuestionIndices[requestID] ?? []
        let remaining = request.questions.enumerated().filter { !completed.contains($0.offset) }.map(\.element)
        guard !remaining.isEmpty else { throw CodexQuestionAnswer.failure }
        try await CodexQuestionAnswer.submit(.init(questions: remaining), answers: answers, allQuestions: all, terminal: terminal, asynchronous: question.isAsync)
    }

    // MARK: - Ingress translation

    /// Parse the raw Codex hook payload and translate it into a `PluginEvent`.
    /// Returns `nil` to drop frames that produce no state change (the dispatcher
    /// no-ops). Codex routes through the SAME `HookAction.from(jsonData:)` parse
    /// and the durable `HookEvent` / `HookEventMessage` semantics as Claude
    /// Code, so the parser is reused (additive phase).
    public func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
        guard frame.pluginID == distribution.pluginID else { return nil }
        // Drop subagent (`Task`) hook events the way the legacy shared
        // `HookServerService` did for every agent. Codex's bridge forwards
        // SubagentStart/SubagentStop, and a trailing SubagentStop after the main
        // `Stop` would otherwise flip a just-stopped session back to "Working".
        // `PermissionRequest` is the sole exception. Shared with Claude Code so
        // neither core can drift (see `CommonHookFields.droppableSubagentEventName`).
        if let dropped = CommonHookFields.droppableSubagentEventName(payload: frame.payload) {
            await log(.debug, "Ignoring subagent hook event: \(dropped)")
            return nil
        }

        let action: HookAction
        do {
            action = try HookAction.from(jsonData: frame.payload)
        } catch {
            await log(.warn, "Dropping unparseable Codex hook payload: \(error)")
            return nil
        }

        // Resolve the pane: prefer the frame's TMUX_PANE; on a session start
        // persist the pane↔session correlation; otherwise, if the frame has no
        // pane, fall back to the correlation file by session id (spec §12).
        let tmuxPane = resolvePane(action: action, frame: frame)

        if
            case let .preToolUse(body) = action,
            let question = CodexQuestionNotification(payload: frame.payload, distribution: distribution) {
            guard notifiedQuestionCalls[body.sessionId, default: []].insert(question.callID).inserted else { return nil }
            questions[question.form.requestID] = question
            // A question can be asynchronous. Notify without opening a blocking
            // form, retracting another form, or changing the agent's working state.
            let event = PluginEvent(
                pluginID: frame.pluginID,
                sessionID: body.sessionId,
                notification: question.notification,
                tmuxPane: tmuxPane,
                projectPath: frame.context["CODEX_PROJECT_DIR"] ?? body.cwd
            )
            return PluginWorkflowHook.addingEvidence(to: event, from: frame, nativeTurnKey: "turn_id")
        }

        // Maintain the per-session reviewer snapshots: a session start is the
        // moment Codex itself loads `config.toml`, so capture what it read; a
        // session end (synthesized by the pane poll today, honored here too in
        // case the bridge ever forwards a real one) drops the entry.
        switch action {
        case let .sessionStart(body):
            recordReviewerSnapshot(sessionID: body.sessionId, transcriptPath: body.transcriptPath)
        case let .sessionEnd(body):
            notifiedQuestionCalls.removeValue(forKey: body.sessionId)
            questions = questions.filter { !$0.key.hasPrefix(body.sessionId + ":") }
            answeredQuestionIndices = answeredQuestionIndices.filter { !$0.key.hasPrefix(body.sessionId + ":") }
            reviewerSnapshots.removeValue(forKey: body.sessionId)
            reviewerPostures.removeValue(forKey: body.sessionId)
        default:
            break
        }

        let reviewer = await approvalsReviewer(for: action)
        let indices = CodexQuestionNotification.answeredIndices(payload: frame.payload)
        let resolvedQuestions = CodexQuestionNotification.resolvedIDs(payload: frame.payload).filter { id in
            if let answered = indices[id], let question = questions[id], case let .askUserQuestion(request) = question.form.request {
                answeredQuestionIndices[id, default: []].formUnion(answered.filter { $0 < request.questions.count })
                guard answeredQuestionIndices[id]?.count == request.questions.count else { return false }
            }
            questions.removeValue(forKey: id)
            answeredQuestionIndices.removeValue(forKey: id)
            return true
        }
        guard
            let output = CodexTranslator.translate(
                action: action,
                pluginID: frame.pluginID,
                tmuxPane: tmuxPane,
                contextProjectDir: frame.context["CODEX_PROJECT_DIR"],
                // Mint a unique id per ingress frame so each opened form gets a
                // distinct requestID. Hooks carry no timestamp/sequence, so this is
                // the only disambiguator between two same-type forms in one session
                // — without it iOS reuses the first form's persisted answer.
                occurrenceID: frame.context["CTRLX_PERMISSION_REQUEST_ID"].flatMap { UUID(uuidString: $0)?.uuidString } ?? UUID().uuidString,
                closePaneOnSessionEnd: settings.closePaneOnSessionEnd,
                approvalsReviewer: reviewer,
                agentName: distribution.displayName,
                autoApprovalSupported: distribution != .codex || frame.context["CTRLX_NATIVE_PERMISSION"] == "1"
            )
        else {
            if !resolvedQuestions.isEmpty {
                var event = PluginEvent(pluginID: frame.pluginID, sessionID: action.sessionId, tmuxPane: tmuxPane)
                event.resolvedQuestionIDs = resolvedQuestions
                return event
            }
            return nil
        }

        if output.guardianHandled {
            await log(
                .debug,
                "Guardian (auto_review) will decide this permission request — suppressing notification and form"
            )
        }

        // Retain the per-request context keyed by requestID so a later
        // `deliverResponse` can build the right keystrokes. The open form rides
        // the state's `awaiting*` case; `deliverResponse` clears the entry once
        // answered (a non-awaiting state simply opens no form, so nothing to
        // retract here).
        if let form = output.event.state?.openForm, let pending = output.pending {
            if frame.context["CTRLX_NATIVE_PERMISSION"] == "1", case .permission = pending {
                nativePendingRequests[form.requestID] = pending
            } else {
                pendingRequests[form.requestID] = pending
            }
        }

        var event = output.event
        event.resolvedQuestionIDs = resolvedQuestions.isEmpty ? nil : resolvedQuestions
        if case let .postToolUse(body) = action {
            event.completedNativeToolID = body.toolUseId
            event.completedNativePermissionFingerprint = CodexPermissionFingerprint.tool(in: frame.payload)
        } else if case let .postToolUseFailure(body) = action {
            event.completedNativeToolID = body.toolUseId
            event.completedNativePermissionFingerprint = CodexPermissionFingerprint.tool(in: frame.payload)
        }
        return PluginWorkflowHook.addingEvidence(to: event, from: frame, nativeTurnKey: "turn_id")
    }

    /// Resolve the tmux pane for an event. On a session start with a pane,
    /// persist the correlation file so later events that only carry a session id
    /// can still be routed. When the frame omits the pane, look it up by session
    /// id from the correlation store.
    private func resolvePane(action: HookAction, frame: IngressFrame) -> String? {
        if let pane = frame.tmuxPane, !pane.isEmpty {
            if CodexTranslator.isSessionStart(action) {
                correlation.record(
                    sessionID: action.sessionId,
                    tmuxPane: pane,
                    cwd: CodexTranslator.cwd(of: action),
                    startedAt: action.timestamp ?? Date()
                )
            }
            return pane
        }
        return correlation.pane(forSessionID: action.sessionId)
    }

    public func finishNativePermission(requestID: String, autoApproved: Bool) {
        guard let pending = nativePendingRequests.removeValue(forKey: requestID) else { return }
        if !autoApproved {
            pendingRequests[requestID] = pending
        }
    }

    // MARK: - Response delivery

    /// Translate the structured `AgentResponse` into Codex keystrokes and drive
    /// delivery through the host, then clear the retained context for the request.
    public func deliverResponse(sessionID: String, requestID: String, _ response: AgentResponse) async {
        guard let host else { return }

        let pending = pendingRequests.removeValue(forKey: requestID)
        if case .permission = response, pending == nil {
            await log(.warn, "Native approval needs Terminal; no current permission context for request \(requestID)")
            return
        }
        let deliveries = CodexKeystrokes.deliveries(for: response, pending: pending)

        for delivery in deliveries {
            switch delivery {
            case let .text(text):
                await host.sendText(sessionID: sessionID, text)
            case let .keys(keys):
                await host.sendKeys(sessionID: sessionID, keys)
            }
        }
    }

    // MARK: - Projects

    /// Rescan all configured CODEX_HOME roots (default + additionalConfigFolders)
    /// for rollout files and push the agent-blind project list to the host.
    public func refreshProjects() async {
        guard let host else { return }
        let projects = scanner.scan(codexHomeRoots: codexHomeRoots())
        await host.setProjects(projects)
    }

    // MARK: - Approvals-reviewer posture (issue #585)

    /// The effective reviewer posture governing this event's session. It
    /// decides permission suppression AND the chip's mode mapping (`default`
    /// → `auto` while the guardian decides approvals, PR #718).
    ///
    /// Which events resolve the posture fresh vs. reuse the session cache:
    /// - `PermissionRequest`: fresh — the suppress-or-notify decision must
    ///   track the ground truth exactly (a stale suppress eats a real prompt).
    /// - `SessionStart` / `UserPromptSubmit`: fresh — session birth and turn
    ///   boundaries are when codex (re)binds its runtime posture, so the chip
    ///   heals with at most one turn of lag after a toggle.
    /// - `PreToolUse` / `PostToolUse` / `Stop`: cached — they only feed the
    ///   permission-mode chip, and a fresh resolve per tool event would read
    ///   the whole rollout file once per tool call.
    /// - everything else: `.user` — those events carry no `permission_mode`,
    ///   so the posture is never consulted.
    private func approvalsReviewer(for action: HookAction) async -> CodexApprovalsReviewer {
        switch action {
        case let .permissionRequest(body):
            await refreshedPosture(sessionID: body.sessionId, transcriptPath: body.transcriptPath)
        case let .sessionStart(body):
            await refreshedPosture(sessionID: body.sessionId, transcriptPath: body.transcriptPath)
        case let .userPromptSubmit(body):
            await refreshedPosture(sessionID: body.sessionId, transcriptPath: body.transcriptPath)
        case let .preToolUse(body):
            await cachedPosture(sessionID: body.sessionId, transcriptPath: body.transcriptPath)
        case let .postToolUse(body):
            await cachedPosture(sessionID: body.sessionId, transcriptPath: body.transcriptPath)
        case let .stop(body):
            await cachedPosture(sessionID: body.sessionId, transcriptPath: body.transcriptPath)
        default:
            .user
        }
    }

    private func refreshedPosture(
        sessionID: String,
        transcriptPath: String?
    ) async -> CodexApprovalsReviewer {
        let resolved = await resolvePosture(sessionID: sessionID, transcriptPath: transcriptPath)
        reviewerPostures[sessionID] = resolved
        return resolved
    }

    private func cachedPosture(
        sessionID: String,
        transcriptPath: String?
    ) async -> CodexApprovalsReviewer {
        if let cached = reviewerPostures[sessionID] {
            return cached
        }
        return await refreshedPosture(sessionID: sessionID, transcriptPath: transcriptPath)
    }

    /// One full posture resolution.
    ///
    /// The hook's `transcript_path` (the rollout file, which lives under
    /// `<CODEX_HOME>/sessions/`) attributes the session to a known root.
    /// Suppression requires positive attribution: an event with no transcript
    /// path, or one under a CODEX_HOME we don't track, resolves to `.user`.
    /// Both sides of the prefix match are symlink-resolved so `/var/…` vs
    /// `/private/var/…` spellings (or a symlinked CODEX_HOME) still match.
    ///
    /// **Primary source (codex ≥ 0.146, issue #717):** the rollout's latest
    /// `turn_context` record, which persists the session's own
    /// `approvals_reviewer` + `approval_policy` — exact per-session ground
    /// truth. It survives resumes (which fire NO SessionStart hook, so the
    /// snapshot path below can only guess from timestamps — and for a
    /// multi-day thread any config write since the rollout's birth made that
    /// guess permanently "ambiguous" → notify-noise on every
    /// guardian-approved request), and it attributes mid-session "Approve
    /// for me" toggles to the toggling session.
    ///
    /// **Fallback (older rollouts, no turn_context signal):** the root's
    /// `config.toml` read fresh (rare, human-paced, tiny file), gated by the
    /// session's start snapshot. Codex loads `config.toml` once at session
    /// start; a mid-session TUI toggle overrides only the toggling session's
    /// runtime context while persisting globally — other live sessions keep
    /// their start-time posture. So suppression requires the fresh value AND
    /// the snapshot to agree on `auto_review`; disagreement means SOME
    /// session toggled and we cannot attribute which → fail safe to `.user`
    /// (notify): a still-`user` session can never have a real prompt eaten.
    private func resolvePosture(
        sessionID: String,
        transcriptPath: String?
    ) async -> CodexApprovalsReviewer {
        guard
            let transcriptPath,
            let root = codexHomeRoot(forTranscriptPath: transcriptPath)
        else { return .user }

        if let posture = postureReader.posture(transcriptPath: transcriptPath) {
            return posture
        }

        // Traex profiles are separate files, so Codex's persisted-profile
        // fallback cannot prove a Traex session's effective approval policy.
        guard distribution == .codex else { return .user }

        let fresh = configReader.approvalsReviewer(codexHome: root)
        let snapshot = reviewerSnapshot(sessionID: sessionID, root: root, transcriptPath: transcriptPath)
        guard fresh == snapshot else {
            await log(
                .debug,
                "approvals_reviewer changed since session \(sessionID) started "
                    + "(config.toml says \(fresh), session started under \(snapshot)) — "
                    + "cannot attribute the toggle, notifying"
            )
            return .user
        }
        return fresh
    }

    /// Captures the session's start-time reviewer posture (what Codex itself
    /// just loaded). Re-recorded on every session start, so resumed sessions —
    /// which re-read `config.toml` — refresh their snapshot.
    private func recordReviewerSnapshot(sessionID: String, transcriptPath: String?) {
        guard
            distribution == .codex,
            let transcriptPath,
            let root = codexHomeRoot(forTranscriptPath: transcriptPath)
        else { return }
        reviewerSnapshots[sessionID] = configReader.approvalsReviewer(codexHome: root)
    }

    /// The session's start snapshot, reconstructing one when the session
    /// started before this app did (no SessionStart hook was seen).
    private func reviewerSnapshot(
        sessionID: String,
        root: URL,
        transcriptPath: String
    ) -> CodexApprovalsReviewer {
        if let known = reviewerSnapshots[sessionID] {
            return known
        }
        let reconstructed = reconstructedSnapshot(root: root, transcriptPath: transcriptPath)
        reviewerSnapshots[sessionID] = reconstructed
        return reconstructed
    }

    /// Reconstructs a missed start snapshot from file timestamps: if
    /// `config.toml` hasn't been modified since the session's rollout file was
    /// created, the current file value is exactly what the session loaded at
    /// startup. Otherwise — a write happened during the session's lifetime, or
    /// either file can't be dated — the posture is ambiguous → `.user`.
    private func reconstructedSnapshot(root: URL, transcriptPath: String) -> CodexApprovalsReviewer {
        let fileManager = FileManager.default
        let configPath = root.appendingPathComponent("config.toml").path
        guard
            let rolloutCreated = (try? fileManager.attributesOfItem(atPath: transcriptPath))?[
                .creationDate
            ] as? Date,
            let configModified = (try? fileManager.attributesOfItem(atPath: configPath))?[
                .modificationDate
            ] as? Date,
            configModified < rolloutCreated
        else { return .user }
        return configReader.approvalsReviewer(codexHome: root)
    }

    /// Attributes a hook `transcript_path` to one of the tracked CODEX_HOME
    /// roots (the rollout lives under `<CODEX_HOME>/sessions/`), or nil when
    /// it belongs to none of them.
    private func codexHomeRoot(forTranscriptPath transcript: String) -> URL? {
        let transcriptPath = URL(fileURLWithPath: transcript).resolvingSymlinksInPath().path
        for root in codexHomeRoots() {
            let sessionsPrefix = root.appendingPathComponent(distribution.sessionsDirectory)
                .resolvingSymlinksInPath().path + "/"
            if transcriptPath.hasPrefix(sessionsPrefix) {
                return root
            }
        }
        return nil
    }

    // MARK: - Auto-launch

    private static let bypassHookTrustArgument = "--dangerously-bypass-hook-trust"

    public func commandForLaunch(projectPath: String) async -> LaunchCommand? {
        try? await commandForLaunch(projectPath: projectPath, providerID: nil)
    }

    public func providerOptions() async -> [AgentProviderOption] {
        guard distribution == .codex else {
            return settings.providerOptions.filter { $0.id != CodexSettings.builtInProviderID }
        }
        return settings.providerOptions(managedAccounts: managedSubscriptionProviderOptions())
    }

    private func managedSubscriptionProviderOptions() -> [AgentProviderOption] {
        #if os(macOS)
            guard distribution == .codex else { return [] }
            return accountRegistry.accounts(CodexPluginCore.pluginID).map { account in
                AgentProviderOption(
                    id: account.providerID,
                    name: "OpenAI · \(account.alias)",
                    kind: .officialSubscription
                )
            }
        #else
            return []
        #endif
    }

    private static func isOfficialSubscriptionProviderID(_ providerID: String?) -> Bool {
        guard let providerID else { return true }
        if providerID == CodexSettings.builtInProviderID {
            return true
        }
        #if os(macOS)
            return ManagedSubscriptionProviderID.isOfficialSubscription(providerID, pluginID: CodexPluginCore.pluginID)
        #else
            return false
        #endif
    }

    private struct ResolvedLaunchProvider {
        let providerID: String?
        let isImplicitOfficialFallback: Bool
    }

    private static func hasModelProviderConfigOverride(in arguments: [String]) -> Bool {
        #if os(macOS)
            return CodexPassthroughArguments.hasConfigOverride("model_provider", in: arguments)
        #else
            var idx = 0
            while idx < arguments.count {
                let arg = arguments[idx]
                if arg == "--" { break }
                if arg == "-c" || arg == "--config" {
                    if idx + 1 < arguments.count {
                        let key = arguments[idx + 1].split(separator: "=", maxSplits: 1).first?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if key == "model_provider" { return true }
                    }
                    idx += 2
                    continue
                }
                if arg.hasPrefix("--config=") {
                    let key = String(arg.dropFirst("--config=".count)).split(separator: "=", maxSplits: 1).first?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if key == "model_provider" { return true }
                } else if arg.hasPrefix("-c") && arg.count > 2 {
                    let key = String(arg.dropFirst(2)).split(separator: "=", maxSplits: 1).first?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if key == "model_provider" { return true }
                }
                idx += 1
            }
            return false
        #endif
    }

    private func resolvedLaunchProviderID(requested: String?, projectPath: String) throws -> ResolvedLaunchProvider {
        if let requested {
            return ResolvedLaunchProvider(providerID: requested, isImplicitOfficialFallback: false)
        }
        #if os(macOS)
            if distribution == .codex {
                let cwd = projectPath.isEmpty ? nil : projectPath
                let resolved = try accountRegistry.resolveLaunchTarget(CodexPluginCore.pluginID, nil, cwd)
                // Longest-prefix project binding wins over any global default
                // (including a custom API Provider default).
                if let resolved, resolved.matchedProjectBinding {
                    return ResolvedLaunchProvider(providerID: resolved.providerID, isImplicitOfficialFallback: false)
                }
                if let defaultID = settings.defaultProviderID,
                   !Self.isOfficialSubscriptionProviderID(defaultID) {
                    return ResolvedLaunchProvider(providerID: defaultID, isImplicitOfficialFallback: false)
                }
                if let resolved {
                    return ResolvedLaunchProvider(providerID: resolved.providerID, isImplicitOfficialFallback: false)
                }
            }
        #endif
        if let defaultID = settings.defaultProviderID {
            #if os(macOS)
                if case .managed = ManagedSubscriptionProviderID.parse(defaultID, pluginID: CodexPluginCore.pluginID) {
                    return ResolvedLaunchProvider(
                        providerID: distribution == .codex ? CodexSettings.builtInProviderID : nil,
                        isImplicitOfficialFallback: distribution == .codex
                    )
                }
            #endif
            return ResolvedLaunchProvider(providerID: defaultID, isImplicitOfficialFallback: false)
        }
        if distribution == .codex {
            return ResolvedLaunchProvider(providerID: CodexSettings.builtInProviderID, isImplicitOfficialFallback: true)
        }
        return ResolvedLaunchProvider(providerID: nil, isImplicitOfficialFallback: false)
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
        let overrides = (overridingArguments?.isEmpty == false) ? overridingArguments! : nil
        let resolution = try resolvedLaunchProviderID(requested: providerID, projectPath: projectPath)
        let provider: CodexProviderLaunch
        if distribution == .codex,
           resolution.isImplicitOfficialFallback,
           let overrides,
           Self.hasModelProviderConfigOverride(in: overrides) {
            // Preserve explicit `-c model_provider=...` overrides when no binding
            // or global default applies, scrub conflicting official env vars, and
            // leave CTRLX_AGENT_PROVIDER_ID unset so recovery keeps the override.
            provider = CodexProviderLaunch(
                arguments: [],
                environment: [:],
                unsetEnvironment: Self.officialSubscriptionUnsetKeys + [distribution.homeVariable, AgentProviderEnvironment.markerKey]
            )
        } else {
            provider = try await providerConfiguration(
                resolution.providerID,
                overridingArguments: overrides ?? []
            )
        }
        let userArgs = overrides ?? terminalLaunchArguments()
        return try terminalCommand(LaunchCommand(
            command: settings.commandPath,
            args: provider.arguments + userArgs,
            env: provider.environment,
            unsetEnvironment: provider.unsetEnvironment
        ), vaultProxy: provider.vaultProxy)
    }

    public func forkHasSideEffects(for targetProviderID: String?, inheriting: Bool) async -> Bool {
        guard !inheriting, let targetProviderID else { return false }
        if distribution == .codex, Self.isOfficialSubscriptionProviderID(targetProviderID) {
            return true
        }
        // Custom Providers write native config.toml entries (Codex) and/or
        // model_catalog_json files (Codex & Traex), so pre-worktree validation
        // must use read-only `validateFork` instead of calling `commandForFork`
        // before the worktree is created (R17).
        return settings.providers.contains { $0.id == targetProviderID }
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
        guard UUID(uuidString: sessionID) != nil else { throw AgentForkError("Invalid Codex conversation ID.") }
        if distribution != .codex, modelOptions?.hasExplicitCustomization == true {
            throw AgentForkError("Custom Fork model and reasoning effort options are not supported for \(distribution.displayName).")
        }
        if inheriting {
            guard modelOptions?.hasExplicitCustomization != true || modelOptions?.policy == .inheritSource && modelOptions?.selection == nil && modelOptions?.customEffort == nil else {
                throw AgentForkError("An inherited Fork cannot override model policy or custom model settings.")
            }
            guard let invocation else {
                throw AgentForkError("The source Agent process configuration is unavailable.")
            }
            let descriptor = try await recoveryDescriptor(
                sessionID: sessionID,
                projectPath: projectPath,
                invocation: invocation,
                preservesSourceOptions: true
            )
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
        if distribution != .codex, modelOptions?.hasExplicitCustomization == true {
            throw AgentForkError("Custom Fork model and reasoning effort options are not supported for \(distribution.displayName).")
        }
        let mightCrossRoot = distribution == .codex && targetProviderID != nil && Self.isOfficialSubscriptionProviderID(targetProviderID)
        let plan: PreparedCodexForkPlan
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
            let modelArgs = Self.forkModelOverrideArguments(for: plan.modelSelection)
            let provider: CodexProviderLaunch
            do {
                provider = try await providerConfiguration(
                    plan.effectiveTargetProviderID,
                    overridingArguments: modelArgs,
                    configurationRoot: crossRoot.targetRoot
                )
                // R5: Re-verify Workflow Room membership / delegation authorization AFTER
                // async preflight and provider configuration, right before mutating forkThread.
                try await AgentForkCopyTracker.current?.verifyBeforeMutatingCopy()
            } catch {
                throw AgentForkPreflightError(error)
            }
            @Dependency(CodexForkClient.self) var codexFork
            let newSessionID: String
            do {
                newSessionID = try await codexFork.forkThread(CodexForkRequest(
                    command: crossRoot.executable,
                    targetConfigRoot: crossRoot.targetRoot,
                    sourceConfigRoot: plan.sourceRoot,
                    sourceSessionID: sessionID,
                    sourceRolloutPath: crossRoot.sourceRolloutPath,
                    projectPath: projectPath,
                    model: plan.modelSelection?.model,
                    effort: plan.modelSelection?.effort
                ))
            } catch let error as CodexCrossAccountForkError {
                switch error {
                case let .unsupportedExperimentalFork(detail):
                    let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
                    let reason = trimmed.isEmpty ? "thread/fork.path" : trimmed
                    throw AgentForkPreflightError(AgentForkError(
                        "This Codex CLI version does not support cross-subscription native Fork (\(reason)). Upgrade Codex CLI or use Context Fork (--context)."
                    ))
                case let .modelIncompatible(detail):
                    let described = Self.describeModelSelection(plan.modelSelection)
                    if plan.usesInheritedDefaultModel {
                        throw AgentForkPreflightError(AgentForkError(
                            "The target subscription account (\(crossRoot.targetLabel)) rejected the inherited model or reasoning effort (\(described)): \(detail). Choose a custom Model / Reasoning Effort or Target Account Default in Fork and retry."
                        ))
                    }
                    throw AgentForkPreflightError(AgentForkError(
                        "The target subscription account (\(crossRoot.targetLabel)) rejected the selected model or reasoning effort (\(described)): \(detail). Choose another Model / Reasoning Effort or Target Account Default in Fork and retry."
                    ))
                case let .rpcFailed(_, detail):
                    throw AgentForkPreflightError(AgentForkError(
                        "Codex could not fork this session into \(crossRoot.targetLabel): \(detail)"
                    ))
                case let .outcomeUnknown(detail):
                    // Outcome is unknown after thread/fork was dispatched; do NOT
                    // wrap in AgentForkPreflightError so retries never duplicate.
                    throw AgentForkError(detail)
                }
            } catch {
                throw AgentForkPreflightError(error)
            }

            var environment = provider.environment
            environment[distribution.homeVariable] = crossRoot.targetRoot
            let recovery = Self.crossAccountRecoveryCommand(
                executable: crossRoot.executable,
                targetRoot: crossRoot.targetRoot,
                sessionID: newSessionID,
                projectPath: projectPath
            )
            let created = AgentForkCreatedSession(
                pluginID: distribution.pluginID,
                targetAccountLabel: crossRoot.targetLabel,
                targetConfigRoot: crossRoot.targetRoot,
                targetUsesDefaultRoot: crossRoot.usesDefaultRoot,
                sessionID: newSessionID,
                projectPath: projectPath,
                recoveryCommand: recovery
            )
            return try AgentForkLaunch(
                command: terminalCommand(LaunchCommand(
                    command: settings.commandPath,
                    args: ["resume", newSessionID, "-C", projectPath] + provider.arguments + modelArgs + terminalLaunchArguments(),
                    env: environment,
                    unsetEnvironment: provider.unsetEnvironment
                ), vaultProxy: provider.vaultProxy),
                unsetEnvironment: provider.unsetEnvironment,
                createdSession: created,
                expectedConversationID: newSessionID
            )
        }

        let modelArgs = Self.forkModelOverrideArguments(for: plan.modelSelection)
        let provider = try await providerConfiguration(
            plan.effectiveTargetProviderID,
            overridingArguments: modelArgs,
            configurationRoot: plan.sourceRoot
        )
        var environment = provider.environment
        // Same-root or custom-API Fork reads history from the source root; Provider
        // overrides only change how the copied conversation talks to its endpoint.
        environment[distribution.homeVariable] = plan.sourceRoot
        return try AgentForkLaunch(
            command: terminalCommand(LaunchCommand(
                command: settings.commandPath,
                args: ["fork", sessionID, "-C", projectPath] + provider.arguments + modelArgs + terminalLaunchArguments(),
                env: environment,
                unsetEnvironment: provider.unsetEnvironment
            ), vaultProxy: provider.vaultProxy),
            unsetEnvironment: provider.unsetEnvironment,
            expectedConversationID: sessionID
        )
    }

    private struct CodexCrossRootPlan: Sendable {
        let targetRoot: String
        let targetLabel: String
        let usesDefaultRoot: Bool
        let sourceRolloutPath: String
        let executable: String
    }

    private struct PreparedCodexForkPlan: Sendable {
        let sourceRoot: String
        let effectiveTargetProviderID: String?
        let modelSelection: AgentModelSelection?
        let usesInheritedDefaultModel: Bool
        let crossRoot: CodexCrossRootPlan?
    }

    private func prepareForkPlan(
        sessionID: String,
        projectPath: String,
        targetProviderID: String?,
        locatingWith invocation: AgentResumeInvocation?,
        modelOptions: AgentForkModelOptions?,
        validateCrossRootDetails: Bool
    ) async throws -> PreparedCodexForkPlan {
        guard UUID(uuidString: sessionID) != nil else { throw AgentForkError("Invalid Codex conversation ID.") }
        // `targetProviderID == nil` explicitly means Current CLI configuration;
        // never re-derive a source Provider from `invocation?.providerID` here
        // (R03/R13: keeps `forkHasSideEffects` and explicit CLI-config choices aligned).
        let effectiveTargetProviderID = targetProviderID
        @Dependency(AgentForkHistoryClient.self) var history
        var candidateRoots: [String] = []
        if let sourceHome = invocation?.configurationRoots[distribution.homeVariable], !sourceHome.isEmpty {
            candidateRoots.append(sourceHome)
        }
        for path in codexHomeRoots().map(\.path) where !candidateRoots.contains(path) {
            candidateRoots.append(path)
        }
        let root = try await history.root(sessionID, candidateRoots, distribution.historyLayout)
        let normalizedSource = URL(fileURLWithPath: root).resolvingSymlinksInPath().path

        let officialTarget = try await resolveOfficialTargetRoot(targetProviderID: effectiveTargetProviderID)
        let isCrossRoot = officialTarget.map { $0.root != normalizedSource } ?? false

        let (modelSelection, usesInheritedDefault) = try resolveForkModelPlan(
            isCrossRoot: isCrossRoot,
            invocation: invocation,
            modelOptions: modelOptions
        )
        var crossRootPlan: CodexCrossRootPlan?
        if isCrossRoot, let officialTarget {
            let sourceRolloutPath: String
            let executable: String
            if validateCrossRootDetails {
                let location = try await history.locate(sessionID, [root], distribution.historyLayout)
                sourceRolloutPath = location.filePath
                do {
                    try CodexPaginatedRolloutMaterializer.validatePreflight(
                        rolloutPath: sourceRolloutPath,
                        sourceSessionID: sessionID,
                        sourceConfigRoot: normalizedSource,
                        targetConfigRoot: officialTarget.root
                    )
                } catch let error as CodexCrossAccountForkError {
                    if case let .rpcFailed(_, detail) = error {
                        throw AgentForkError(detail)
                    }
                    throw AgentForkError("Could not validate Codex source rollout lineage.")
                }
                @Dependency(AgentResumeExecutableClient.self) var executables
                executable = try await executables.resolve(nil, settings.commandPath)
            } else {
                sourceRolloutPath = ""
                executable = settings.commandPath
            }
            crossRootPlan = CodexCrossRootPlan(
                targetRoot: officialTarget.root,
                targetLabel: officialTarget.label,
                usesDefaultRoot: officialTarget.usesDefaultRoot,
                sourceRolloutPath: sourceRolloutPath,
                executable: executable
            )
        } else if let effectiveTargetProviderID {
            try await validateCustomProviderPreflight(effectiveTargetProviderID)
        }

        return PreparedCodexForkPlan(
            sourceRoot: root,
            effectiveTargetProviderID: effectiveTargetProviderID,
            modelSelection: modelSelection,
            usesInheritedDefaultModel: usesInheritedDefault,
            crossRoot: crossRootPlan
        )
    }

    /// Read-only preflight for custom API Providers shared by explicit and
    /// inherited Worktree Fork paths (R17/R19): validates existence, profile
    /// integrity, strict Vault URL normalization, and Vault Helper binary
    /// presence without writing config.toml, exporting catalogs, reading
    /// Keychain secrets, or triggering Touch ID.
    private func validateCustomProviderPreflight(_ providerID: String?) async throws {
        guard let providerID else { return }
        guard await providerOptions().contains(where: { $0.id == providerID }) else {
            throw AgentProviderError("The selected \(distribution.displayName) Provider no longer exists in Settings → Agents → \(distribution.displayName).")
        }
        guard let profile = settings.providers.first(where: { $0.id == providerID }) else { return }
        guard profile.isValid else {
            throw AgentProviderError("The selected \(distribution.displayName) Provider has invalid settings. Edit it in Settings → Agents → \(distribution.displayName) → Providers.")
        }
        #if os(macOS)
            let vaultMeta: VaultProviderMetadata?
            if distribution == .codex {
                do {
                    vaultMeta = try vaultMetadata.metadataThrowing(CodexPluginCore.pluginID, profile.id)
                } catch {
                    throw AgentProviderError("Could not read CtrlXVault metadata index (~/.ctrlx/vault/providers.json): \(error.localizedDescription)")
                }
            } else {
                vaultMeta = nil
            }
            let isVaultBacked = distribution == .codex && (
                profile.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue
                    || vaultMeta != nil
            )
            if isVaultBacked {
                if let meta = vaultMeta,
                   meta.authHeader != .authorizationBearer {
                    throw AgentProviderError(
                        "Codex Provider '\(profile.name)' uses an incompatible Vault auth header (\(meta.authHeader.rawValue)). Re-save it with bearer authentication."
                    )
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
    ) async throws -> (root: String, label: String, usesDefaultRoot: Bool)? {
        guard distribution == .codex, let targetProviderID else { return nil }
        if targetProviderID == CodexSettings.builtInProviderID {
            let defaultRoot = distribution.defaultHome(environment: [:]).resolvingSymlinksInPath().path
            return (defaultRoot, "OpenAI (Default)", true)
        }
        #if os(macOS)
            if case let .managed(shortID) = ManagedSubscriptionProviderID.parse(targetProviderID, pluginID: CodexPluginCore.pluginID) {
                guard let account = accountRegistry.accountByID(CodexPluginCore.pluginID, shortID) else {
                    throw AgentProviderError("The selected Codex subscription account '\(targetProviderID)' no longer exists.")
                }
                let targetHome = URL(fileURLWithPath: account.path).resolvingSymlinksInPath().path
                return (targetHome, "OpenAI · \(account.alias)", false)
            }
        #endif
        return nil
    }

    private static func validateCodexEffort(_ effort: String) throws {
        guard !effort.isEmpty, CodexReasoningEffort(rawValue: effort) != nil else {
            let supported = CodexReasoningEffort.allCases.map(\.rawValue).joined(separator: ", ")
            throw AgentForkError("Unsupported Codex reasoning effort '\(effort)'. Choose one of: \(supported).")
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
    ) throws -> (selection: AgentModelSelection?, usesInheritedDefault: Bool) {
        let sourceModel = invocation?.modelSelection ?? invocation.flatMap { Self.extractStartupModelSelection(from: $0.arguments) }

        switch modelOptions?.policy {
        case .custom:
            guard let selection = modelOptions?.selection, !selection.model.isEmpty else {
                throw AgentForkError("Choose a custom model ID to Fork with custom model settings.")
            }
            try Self.validateForkModelToken(selection.model)
            if let effort = selection.effort, !effort.isEmpty {
                try Self.validateCodexEffort(effort)
            }
            return (selection, false)
        case .targetDefault:
            return (nil, false)
        case .inheritSource:
            if let customEffort = modelOptions?.customEffort {
                try Self.validateCodexEffort(customEffort)
            }
            guard var inherited = sourceModel else {
                throw AgentForkError(
                    "The source session's current model could not be determined. Choose Target Account Default or a custom Model / Reasoning Effort in Fork and retry."
                )
            }
            try Self.validateForkModelToken(inherited.model)
            if let customEffort = modelOptions?.customEffort {
                inherited.effort = customEffort
                return (inherited, false)
            }
            return (inherited, true)
        case nil:
            if let customEffort = modelOptions?.customEffort {
                try Self.validateCodexEffort(customEffort)
                guard var inherited = sourceModel else {
                    throw AgentForkError(
                        "The source session's current model could not be determined for --effort \(customEffort). Specify --model or choose Target Account Default and retry."
                    )
                }
                try Self.validateForkModelToken(inherited.model)
                inherited.effort = customEffort
                return (inherited, false)
            }
            if isCrossRoot, let sourceModel {
                // Legacy Viewer targeting a newer Host across subscriptions inherits
                // the verified source model when available, or falls back cleanly to
                // target defaults when unavailable.
                try Self.validateForkModelToken(sourceModel.model)
                return (sourceModel, true)
            }
            return (nil, false)
        }
    }

    private static func forkModelOverrideArguments(for selection: AgentModelSelection?) -> [String] {
        guard let selection else { return [] }
        var args = ["-c", "model=\(tomlString(selection.model))"]
        if let effort = selection.effort, !effort.isEmpty {
            args += ["-c", "model_reasoning_effort=\(tomlString(effort))"]
        }
        return args
    }

    private static func describeModelSelection(_ selection: AgentModelSelection?) -> String {
        guard let selection else { return "target default" }
        if let effort = selection.effort, !effort.isEmpty {
            return "\(selection.model) / \(effort)"
        }
        return selection.model
    }

    private static func shellSingleQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func crossAccountRecoveryCommand(
        executable: String,
        targetRoot: String,
        sessionID: String,
        projectPath: String
    ) -> String {
        "env -u OPENAI_API_KEY -u OPENAI_BASE_URL -u CODEX_API_KEY CODEX_HOME=\(shellSingleQuoted(targetRoot)) \(shellSingleQuoted(executable)) resume \(sessionID) -C \(shellSingleQuoted(projectPath)) -c \(shellSingleQuoted(#"model_provider="openai""#))"
    }

    /// Extracts a confirmable startup model (and optional reasoning effort) from
    /// Codex CLI launch arguments (`-m`/`--model`/`-m=`/`-m<v>`/`-c`/`--config`
    /// `model=...`, `model_reasoning_effort=...`). Returns `nil` when no explicit
    /// model can be confirmed.
    public static func extractStartupModelSelection(from arguments: [String]) -> AgentModelSelection? {
        var model: String?
        var effort: String?
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--" { break }
            if arg == "-m" || arg == "--model", index + 1 < arguments.count {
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
            if arg.hasPrefix("-m=") {
                let candidate = String(arg.dropFirst("-m=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty { model = candidate }
                index += 1
                continue
            }
            if arg.hasPrefix("-m"), arg.count > 2 {
                let candidate = String(arg.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty { model = candidate }
                index += 1
                continue
            }
            if arg == "-c" || arg == "--config", index + 1 < arguments.count {
                parseConfigAssignment(arguments[index + 1], model: &model, effort: &effort)
                index += 2
                continue
            }
            if arg.hasPrefix("--config=") {
                parseConfigAssignment(String(arg.dropFirst("--config=".count)), model: &model, effort: &effort)
                index += 1
                continue
            }
            if arg.hasPrefix("-c=") {
                parseConfigAssignment(String(arg.dropFirst("-c=".count)), model: &model, effort: &effort)
                index += 1
                continue
            }
            if arg.hasPrefix("-c"), arg.count > 2 {
                parseConfigAssignment(String(arg.dropFirst(2)), model: &model, effort: &effort)
                index += 1
                continue
            }
            index += 1
        }
        guard let model, !model.isEmpty else { return nil }
        return AgentModelSelection(model: model, effort: effort)
    }

    private static func parseConfigAssignment(_ raw: String, model: inout String?, effort: inout String?) {
        guard let eq = raw.firstIndex(of: "=") else { return }
        let key = raw[..<eq].trimmingCharacters(in: .whitespacesAndNewlines)
        let value = unquoteTOMLString(String(raw[raw.index(after: eq)...]))
        guard !value.isEmpty else { return }
        if key == "model" {
            model = value
        } else if key == "model_reasoning_effort" {
            effort = value
        }
    }

    private static func unquoteTOMLString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2,
           (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\""))
           || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'")) {
            return String(trimmed.dropFirst().dropLast())
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        return trimmed
    }

    public func automaticResumeUnavailableReason(_ descriptor: AgentResumeDescriptor, currentVersion: String?) async -> String? {
        guard descriptor.executable != nil else { return "The original process invocation was not recorded. Choose Resume to reopen it explicitly." }
        return distribution.automationVersionPolicy.automaticResumeUnavailableReason(currentVersion)
    }

    public func commandForFork(sessionID: String, projectPath: String, inheriting invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        let descriptor = try await recoveryDescriptor(sessionID: sessionID, projectPath: projectPath, invocation: invocation, preservesSourceOptions: true)
        return try await commandForRestore(descriptor, isFork: true)
    }

    public func recoveryDescriptor(sessionID: String, projectPath: String, invocation: AgentResumeInvocation? = nil) async throws -> AgentResumeDescriptor {
        try await recoveryDescriptor(sessionID: sessionID, projectPath: projectPath, invocation: invocation, preservesSourceOptions: false)
    }

    private func recoveryDescriptor(sessionID: String, projectPath: String, invocation: AgentResumeInvocation?, preservesSourceOptions: Bool) async throws -> AgentResumeDescriptor {
        guard UUID(uuidString: sessionID) != nil else { throw AgentForkError("Invalid Codex conversation ID.") }
        @Dependency(AgentForkHistoryClient.self) var history
        let roots: [String]
        if let invocation {
            roots = [invocation.configurationRoots[distribution.homeVariable] ?? distribution.defaultHome(environment: [:]).path]
        } else {
            roots = codexHomeRoots().map(\.path)
        }
        let root = try await history.root(sessionID, roots, distribution.historyLayout)
        let arguments = try Self.resumeArguments(
            invocation?.arguments ?? [],
            allowsProviderOverrides: invocation?.providerID != nil,
            preservesSourceOptions: preservesSourceOptions, distribution: distribution,
            selection: invocation?.modelSelection
        )
        return AgentResumeDescriptor(
            pluginID: distribution.pluginID,
            sessionID: sessionID,
            projectPath: projectPath,
            configurationRoot: root,
            usesDefaultConfiguration: false,
            executable: invocation?.executable,
            cliVersion: invocation?.version,
            arguments: arguments,
            automaticResumeUnavailableReason: invocation == nil ? "The original process invocation was not recorded." : distribution.automationVersionPolicy.automaticResumeUnavailableReason(invocation?.version),
            providerID: invocation?.providerID
        )
    }

    private static func resumeArguments(
        _ arguments: [String], allowsProviderOverrides: Bool = false, preservesSourceOptions: Bool = false,
        distribution: CodexDistribution = .codex, selection: AgentModelSelection? = nil
    ) throws -> [String] {
        let arguments = allowsProviderOverrides && !preservesSourceOptions ? removingProviderOverrides(arguments) : arguments
        var configOverrides: [String: String] = [:]
        if let selection {
            configOverrides["model"] = tomlString(selection.model)
            if let effort = selection.effort {
                configOverrides["model_reasoning_effort"] = tomlString(effort)
            }
        }
        return try AgentResumeArguments.capture(
            arguments,
            values: distribution.resumeValueOptions,
            flags: ["--oss", "--search", "--no-alt-screen", "--no-daemon", "--strict-config", "--dangerously-bypass-approvals-and-sandbox", "--approve-for-me", bypassHookTrustArgument],
            ignoredValues: selection == nil ? ["--cd", "--image"] : ["--cd", "--image", "--model"],
            ignoredFlags: ["--last", "--all", "--include-non-interactive", "--worktree"],
            aliases: ["-c": "--config", "-m": "--model", "-p": "--profile", "-s": "--sandbox", "-a": "--ask-for-approval", "-C": "--cd", "-i": "--image"],
            configKeys: ["model", "model_provider", "model_reasoning_effort", "model_reasoning_summary", "service_tier", "approval_policy", "sandbox_mode"],
            ignoredConfigPrefixes: allowsProviderOverrides ? ["model_providers.", "model_catalog_json"] : [],
            configOverrides: configOverrides
        )
    }

    public func commandForLogoutAndResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
        guard Self.isOfficialSubscriptionProviderID(descriptor.providerID) else {
            throw AgentProviderError("Log Out and Log In is not supported for custom API Providers. Do not log out. Update the API key in Settings → Agents → \(distribution.displayName) → Providers.")
        }
        let launch = try await commandForResume(descriptor)
        return launch.loggingOutFirst(arguments: ["logout"], executable: CodexNativeChatLaunch.executable(launch.command))
    }

    public func commandForResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
        try await commandForRestore(descriptor, isFork: false)
    }

    public func commandForExitAndResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentRestartLaunch {
        let launch = try await commandForResume(descriptor)
        guard
            distribution == .codex,
            Self.isOfficialSubscriptionProviderID(descriptor.providerID),
            !descriptor.arguments.contains("--oss"),
            // The native CLI accepts --profile for Resume, but rejects it for app-server.
            !descriptor.arguments.contains("--profile") else { return .init(resume: launch) }

        let nativeCommand = CodexNativeChatLaunch.executable(launch.command)
        let providerArguments = zip(launch.command.args, launch.command.args.dropFirst()).flatMap { flag, value in
            (flag == "-c" || flag == "--config") && value.hasPrefix("model_provider=") ? [flag, value] : []
        }
        @Dependency(CodexAccountClient.self) var account
        return AgentRestartLaunch(resume: launch) { environment in
            do {
                let probe = LaunchCommand(command: nativeCommand, args: providerArguments, env: environment)
                try await account.checkResume(probe, descriptor.projectPath)
            } catch CodexAccountError.workspaceRouting {
                throw AgentResumeConfigurationError("Codex could not load ChatGPT workspace routing. The current Agent is still running. Check connectivity and retry Exit and Resume.")
            } catch CodexAccountError.timeout {
                throw AgentResumeConfigurationError("Codex account readiness check timed out. The current Agent is still running. Try Exit and Resume again.")
            }
        }
    }

    private func commandForRestore(_ descriptor: AgentResumeDescriptor, isFork: Bool) async throws -> AgentForkLaunch {
        guard
            descriptor.pluginID == distribution.pluginID, UUID(uuidString: descriptor.sessionID) != nil,
            descriptor.configurationRoot.hasPrefix("/"), descriptor.projectPath.hasPrefix("/") else {
            throw AgentForkError("Invalid Codex recovery identity.")
        }
        @Dependency(AgentForkHistoryClient.self) var history
        // Only the recorded root is eligible. A changed settings list must not
        // silently resume another account's copy of the same conversation.
        let root = try await history.root(descriptor.sessionID, [descriptor.configurationRoot], distribution.historyLayout)
        guard try Self.resumeArguments(descriptor.arguments, allowsProviderOverrides: descriptor.providerID != nil, preservesSourceOptions: isFork, distribution: distribution) == descriptor.arguments else {
            throw AgentForkError("Invalid Codex recovery options.")
        }
        @Dependency(AgentResumeExecutableClient.self) var executables
        let executable = try await executables.resolve(descriptor.executable, settings.commandPath)
        let provider = try await providerConfiguration(
            descriptor.providerID,
            catalogCommand: executable, includesModelDefaults: !isFork, overridingArguments: descriptor.arguments, configurationRoot: root
        )
        var arguments = descriptor.providerID == nil || isFork ? descriptor.arguments : Self.removingProviderOverrides(descriptor.arguments)
        if !arguments.contains(Self.bypassHookTrustArgument) {
            arguments.append(Self.bypassHookTrustArgument)
        }
        // A recovered TUI owns its process lifetime; no shared daemon keeps an
        // interrupted launch running after its pane disappears.
        if !arguments.contains("--no-daemon") {
            arguments.append("--no-daemon")
        }
        var topLevelArguments: [String] = []
        if distribution == .traex {
            let valueOptions = distribution.resumeValueOptions
            var index = 0
            while index < arguments.count {
                let option = arguments[index]
                let count = option == "--config" || valueOptions.contains(option) ? 2 : 1
                if option == "--shell-tool-timeout" {
                    // Traex accepts this option only before its subcommand.
                    topLevelArguments += arguments[index..<(index + count)]
                    arguments.removeSubrange(index..<(index + count))
                } else {
                    index += count
                }
            }
        }
        return try AgentForkLaunch(
            command: terminalCommand(LaunchCommand(
                command: executable,
                args: topLevelArguments + [isFork ? "fork" : "resume", descriptor.sessionID, "-C", descriptor.projectPath] + arguments + provider.arguments + terminalTelemetryArguments(),
                env: provider.environment.merging([distribution.homeVariable: root]) { _, root in root },
                unsetEnvironment: provider.unsetEnvironment
            ), vaultProxy: provider.vaultProxy),
            unsetEnvironment: provider.unsetEnvironment,
            expectedConversationID: descriptor.sessionID
        )
    }

    private func terminalCommand(_ command: LaunchCommand, vaultProxy: CodexVaultProxySpec? = nil) throws -> LaunchCommand {
        // Bare commands must still expand user aliases/functions in the login
        // shell when launched directly. Under CtrlXVault proxy, the outer shell
        // invokes CtrlXVault (bypassing the `codex` shell wrapper), so we wrap
        // the inner command with `native_chat.py` explicitly unless `--remote`
        // is already present.
        let hasRemoteOption = command.args.contains { $0 == "--remote" || $0.hasPrefix("--remote=") }
        let needsNativeChat = distribution == .codex
            && !hasRemoteOption
            && (command.command.hasPrefix("/") || vaultProxy != nil)
        let inner: LaunchCommand = if needsNativeChat {
            try CodexNativeChatLaunch.command(command)
        } else {
            command
        }
        #if os(macOS)
            if let vaultProxy {
                let proxyArgs = VaultLaunchSpec.buildProxyArguments(
                    pluginID: CodexPluginCore.pluginID,
                    providerID: vaultProxy.providerID,
                    expectURL: vaultProxy.expectURL,
                    envKey: vaultProxy.envKey,
                    baseURLEnvKey: nil,
                    unsetKeys: vaultProxy.unsetKeys,
                    targetCommand: inner.command,
                    targetArguments: inner.args
                )
                return LaunchCommand(
                    command: vaultProxy.binaryPath,
                    args: proxyArgs,
                    env: inner.env,
                    unsetEnvironment: inner.unsetEnvironment
                )
            }
        #endif
        return inner
    }

    // MARK: - Provider launch configuration

    private static let officialSubscriptionUnsetKeys = [
        "OPENAI_API_KEY",
        "OPENAI_BASE_URL",
        "CODEX_API_KEY",
    ]

    private func providerConfiguration(
        _ requestedID: String?,
        catalogCommand: String? = nil, includesModelDefaults: Bool = true, overridingArguments: [String] = [], configurationRoot: String? = nil
    ) async throws -> CodexProviderLaunch {
        guard let providerID = requestedID else { return CodexProviderLaunch(arguments: [], environment: [:]) }
        guard await providerOptions().contains(where: { $0.id == providerID }) else {
            throw AgentProviderError("The selected \(distribution.displayName) Provider no longer exists in Settings → Agents → \(distribution.displayName).")
        }
        if providerID == CodexSettings.builtInProviderID {
            let unset = Self.officialSubscriptionUnsetKeys + (configurationRoot == nil ? [distribution.homeVariable] : [])
            return CodexProviderLaunch(
                arguments: ["-c", #"model_provider="openai""#],
                environment: [AgentProviderEnvironment.markerKey: providerID],
                unsetEnvironment: unset
            )
        }
        #if os(macOS)
            if
                distribution == .codex,
                case let .managed(shortID) = ManagedSubscriptionProviderID.parse(providerID, pluginID: CodexPluginCore.pluginID) {
                guard let account = accountRegistry.accountByID(CodexPluginCore.pluginID, shortID) else {
                    throw AgentProviderError("The selected Codex subscription account '\(providerID)' no longer exists.")
                }
                var environment = [AgentProviderEnvironment.markerKey: providerID]
                if configurationRoot == nil {
                    environment[distribution.homeVariable] = account.path
                }
                return CodexProviderLaunch(
                    arguments: ["-c", #"model_provider="openai""#],
                    environment: environment,
                    unsetEnvironment: Self.officialSubscriptionUnsetKeys
                )
            }
        #endif
        guard let profile = settings.providers.first(where: { $0.id == providerID }) else {
            throw AgentProviderError("The selected \(distribution.displayName) Provider no longer exists in Settings → Agents → \(distribution.displayName).")
        }
        guard profile.isValid else {
            throw AgentProviderError("The selected \(distribution.displayName) Provider has invalid settings. Edit it in Settings → Agents → \(distribution.displayName) → Providers.")
        }

        #if os(macOS)
            let vaultMeta: VaultProviderMetadata?
            if distribution == .codex {
                do {
                    vaultMeta = try vaultMetadata.metadataThrowing(CodexPluginCore.pluginID, profile.id)
                } catch {
                    throw AgentProviderError("Could not read CtrlXVault metadata index (~/.ctrlx/vault/providers.json): \(error.localizedDescription)")
                }
            } else {
                vaultMeta = nil
            }
            let isVaultBacked = distribution == .codex && (
                profile.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue
                    || vaultMeta != nil
            )
            if isVaultBacked {
                if let meta = vaultMeta,
                   meta.authHeader != .authorizationBearer {
                    throw AgentProviderError(
                        "Codex Provider '\(profile.name)' uses an incompatible Vault auth header (\(meta.authHeader.rawValue)). Re-save it with bearer authentication."
                    )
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
                let syncRoot: String
                var environment: [String: String] = [AgentProviderEnvironment.markerKey: profile.id]
                if let configurationRoot {
                    // Fork / Resume MUST keep the source CODEX_HOME so Codex finds the rollout.
                    syncRoot = configurationRoot
                } else {
                    let cleanDir = try accountRegistry.ensureCleanCodexAPIDirectory()
                    syncRoot = cleanDir.path
                    environment[distribution.homeVariable] = cleanDir.path
                    await syncCleanAPIRootIfNeeded(restartWatchersIfMissing: true)
                }
                @Dependency(CodexProviderConfigurationClient.self) var configuration
                try await configuration.synchronize(catalogCommand ?? settings.commandPath, [syncRoot], [profile])

                let prefix = "model_providers.\(profile.id)"
                var arguments = [
                    "-c", "model_provider=\(Self.tomlString(profile.id))",
                    "-c", "\(prefix).name=\(Self.tomlString(profile.name))",
                    "-c", "\(prefix).base_url=\(Self.tomlString(VaultLaunchSpec.baseURLPlaceholder))",
                    "-c", "\(prefix).env_key=\(Self.tomlString(profile.environmentKey))",
                    "-c", #"\#(prefix).wire_api="responses""#,
                    "-c", "\(prefix).requires_openai_auth=false",
                ]
                if includesModelDefaults, !Self.hasModelOption("model_reasoning_effort", in: overridingArguments), let reasoningEffort = profile.reasoningEffort {
                    arguments += ["-c", "model_reasoning_effort=\(Self.tomlString(reasoningEffort.rawValue))"]
                }
                if !Self.hasModelOption("model_catalog_json", in: overridingArguments) {
                    let catalogURL = try await providerModelCatalogURL(
                        for: profile,
                        command: catalogCommand ?? settings.commandPath
                    )
                    arguments += ["-c", "model_catalog_json=\(Self.tomlString(catalogURL.path))"]
                }
                if includesModelDefaults, !Self.hasModelOption("model", in: overridingArguments) {
                    arguments += ["--model", profile.model]
                }
                let unset = Array(Set(Self.officialSubscriptionUnsetKeys + [profile.environmentKey])).sorted()
                return CodexProviderLaunch(
                    arguments: arguments,
                    environment: environment,
                    unsetEnvironment: unset,
                    vaultProxy: CodexVaultProxySpec(
                        binaryPath: vaultBinary.path,
                        providerID: profile.id,
                        expectURL: normalizedURL,
                        envKey: profile.environmentKey,
                        unsetKeys: unset
                    )
                )
            }
        #endif

        let account = AgentProviderKeychainAccount.account(pluginID: distribution.pluginID, providerID: profile.id)
        let apiKey: String?
        do {
            apiKey = try await secrets.loadSecret(account)
        } catch {
            throw AgentProviderError("The API key for \(distribution.displayName) Provider '\(profile.name)' could not be read from Keychain.")
        }
        let resolvedKey: String
        if let apiKey, !apiKey.isEmpty {
            resolvedKey = apiKey
        } else if profile.storageMode == "direct_loopback" {
            resolvedKey = "local-loopback"
        } else {
            throw AgentProviderError("Add an API key for \(distribution.displayName) Provider '\(profile.name)' in Settings → Agents → \(distribution.displayName) → Providers.")
        }
        var environment: [String: String] = [
            profile.environmentKey: resolvedKey,
            AgentProviderEnvironment.markerKey: profile.id,
        ]
        if distribution == .codex {
            let syncRoot: String
            #if os(macOS)
                if let configurationRoot {
                    // Fork / Resume MUST keep the source CODEX_HOME so Codex finds the rollout.
                    syncRoot = configurationRoot
                } else {
                    // New custom API sessions (Vault, legacy, and direct loopback) all share
                    // the clean `~/.ctrlx/a/c-api` root so Host and offline CLI match (`R55`).
                    let cleanDir = try accountRegistry.ensureCleanCodexAPIDirectory()
                    syncRoot = cleanDir.path
                    environment[distribution.homeVariable] = cleanDir.path
                    await syncCleanAPIRootIfNeeded(restartWatchersIfMissing: true)
                }
            #else
                syncRoot = configurationRoot ?? distribution.defaultHome().path
            #endif
            @Dependency(CodexProviderConfigurationClient.self) var configuration
            try await configuration.synchronize(catalogCommand ?? settings.commandPath, [syncRoot], [profile])
        }
        let prefix = "model_providers.\(profile.id)"
        var arguments = [
            "-c", "model_provider=\(Self.tomlString(profile.id))",
            "-c", "\(prefix).name=\(Self.tomlString(profile.name))",
            "-c", "\(prefix).base_url=\(Self.tomlString(profile.baseURL))",
            "-c", "\(prefix).env_key=\(Self.tomlString(profile.environmentKey))",
            "-c", #"\#(prefix).wire_api="responses""#,
            "-c", "\(prefix).requires_openai_auth=false",
        ]
        if includesModelDefaults, !Self.hasModelOption("model_reasoning_effort", in: overridingArguments), let reasoningEffort = profile.reasoningEffort {
            arguments += ["-c", "model_reasoning_effort=\(Self.tomlString(reasoningEffort.rawValue))"]
        }
        if !Self.hasModelOption("model_catalog_json", in: overridingArguments) {
            let catalogURL = try await providerModelCatalogURL(
                for: profile,
                command: catalogCommand ?? settings.commandPath
            )
            arguments += ["-c", "model_catalog_json=\(Self.tomlString(catalogURL.path))"]
        }
        if includesModelDefaults, !Self.hasModelOption("model", in: overridingArguments) {
            arguments += ["--model", profile.model]
        }
        return CodexProviderLaunch(
            arguments: arguments,
            environment: environment
        )
    }

    private func providerModelCatalogURL(
        for profile: CodexProviderProfile,
        command: String
    ) async throws -> URL {
        guard let stateDirectory else {
            throw AgentProviderError("The \(distribution.displayName) plugin state directory is unavailable.")
        }
        do {
            return try await CodexProviderModelCatalog.write(
                provider: profile,
                command: command,
                stateDirectory: stateDirectory,
                processRunner: processRunner
            )
        } catch {
            throw AgentProviderError(
                "Could not prepare /model reasoning options for \(distribution.displayName) Provider '\(profile.name)': \(error.localizedDescription)"
            )
        }
    }

    nonisolated static func tomlString(_ value: String) -> String {
        var escaped = ""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: escaped += "\\\""
            case 0x5C: escaped += "\\\\"
            case 0x0A: escaped += "\\n"
            case 0x0D: escaped += "\\r"
            case 0x09: escaped += "\\t"
            case 0x00..<0x20,
                 0x7F: escaped += String(format: "\\u%04X", scalar.value)
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return "\"\(escaped)\""
    }

    private static func removingProviderOverrides(_ arguments: [String]) -> [String] {
        var result: [String] = []
        var index = 0
        while index < arguments.count {
            let value = arguments[index]
            if value == "--model" || value == "-m" {
                index += min(2, arguments.count - index)
                continue
            }
            if value.hasPrefix("--model=") || value.hasPrefix("-m=") {
                index += 1
                continue
            }
            if value == "--config" || value == "-c" {
                guard index + 1 < arguments.count else {
                    result.append(value)
                    index += 1
                    continue
                }
                let override = arguments[index + 1]
                if isProviderOverride(override) {
                    index += 2
                    continue
                }
                result += [value, override]
                index += 2
                continue
            }
            if let override = inlineConfigValue(value), isProviderOverride(override) {
                index += 1
                continue
            }
            result.append(value)
            index += 1
        }
        return result
    }

    private static func hasModelOption(_ name: String, in arguments: [String]) -> Bool {
        #if os(macOS)
            if name == "model" {
                return CodexPassthroughArguments.hasModelOverride(in: arguments)
            }
            return CodexPassthroughArguments.hasConfigOverride(name, in: arguments)
        #else
            var idx = 0
            while idx < arguments.count {
                let arg = arguments[idx]
                if arg == "--" { break }
                if name == "model",
                   arg == "--model" || arg == "-m" || arg.hasPrefix("--model=") || arg.hasPrefix("-m=") || (arg.hasPrefix("-m") && arg.count > 2) {
                    return true
                }
                if arg == "--config" || arg == "-c", idx + 1 < arguments.count {
                    let trimmed = arguments[idx + 1].trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix(name), trimmed.dropFirst(name.count).drop(while: { $0 == " " || $0 == "\t" }).first == "=" {
                        return true
                    }
                    idx += 2
                    continue
                }
                if let inline = inlineConfigValue(arg) ?? ((arg.hasPrefix("-c") && arg.count > 2) ? String(arg.dropFirst(2)) : nil) {
                    let trimmed = inline.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix(name), trimmed.dropFirst(name.count).drop(while: { $0 == " " || $0 == "\t" }).first == "=" {
                        return true
                    }
                }
                idx += 1
            }
            return false
        #endif
    }

    private static func inlineConfigValue(_ value: String) -> String? {
        for prefix in ["--config=", "-c="] where value.hasPrefix(prefix) {
            return String(value.dropFirst(prefix.count))
        }
        return nil
    }

    private static func isProviderOverride(_ value: String) -> Bool {
        value.hasPrefix("model_provider=") || value.hasPrefix("model_providers.")
            || value.hasPrefix("model_catalog_json=")
    }

    /// The shell wrapper applies process-local defaults only to interactive launches and
    /// preserves explicit telemetry options. Auto-run does not govern manual input.
    public func terminalLaunchArguments() -> [String] {
        [Self.bypassHookTrustArgument, "--no-daemon"] + terminalTelemetryArguments()
    }

    public func terminalTelemetryArguments() -> [String] {
        // The current Traex release does not emit Codex's OTLP/JSON events.
        guard distribution == .codex else { return [] }
        // Point Codex's OTLP log export at the Mac-local receiver via `-c`
        // overrides (issue #602). Gated on the per-agent `exportTelemetry`
        // setting; empty (no overrides) when off or when no receiver is running.
        return settings.exportTelemetry
            ? CodexOtelConfig.launchOverrides(otlpEndpoint: otlpReceiverEndpoint)
            : []
    }

    // MARK: - CLI-based plugin install

    public func install(configRoot: String?) async throws -> InstallResult {
        if distribution == .traex {
            return try await traexInstaller().install(configRoot: configRoot)
        }
        return try await cliInstaller().install(configRoot: configRoot)
    }

    public func uninstall(configRoot: String?) async throws {
        if distribution == .traex {
            return try await traexInstaller().uninstall(configRoot: configRoot)
        }
        try await cliInstaller().uninstall(configRoot: configRoot)
    }

    public func installStatus(configRoot: String?) async -> PluginInstallStatus {
        if distribution == .traex {
            return await traexInstaller().installStatus(configRoot: configRoot)
        }
        return await cliInstaller().installStatus(configRoot: configRoot)
    }

    public func bundledPluginVersion() async throws -> String {
        if distribution == .traex {
            return try await traexInstaller().bundledVersion()
        }
        return try await cliInstaller().bundledVersion()
    }

    public func reinstall(configRoot: String?) async throws -> PluginInstallStatus {
        if distribution == .traex {
            return try await traexInstaller().reinstall(configRoot: configRoot)
        }
        return try await cliInstaller().reinstall(configRoot: configRoot)
    }

    // MARK: - Settings

    public func applySettings(_ raw: Data) async -> SettingsResult {
        let decoded: CodexSettings
        do {
            decoded = try distribution.settingsStrict(from: raw)
        } catch {
            return .error(field: "settings", message: "Invalid \(distribution.displayName) settings: \(error.localizedDescription)")
        }
        do {
            try await synchronizeProviders(decoded)
        } catch {
            return .error(field: "providers", message: error.localizedDescription)
        }
        let foldersChanged = decoded.additionalConfigFolders != settings.additionalConfigFolders
        settings = decoded
        settingsLoadError = nil
        command = decoded.commandPath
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

    private func synchronizeProviders(_ settings: CodexSettings) async throws {
        guard distribution == .codex, !settings.providers.isEmpty else { return }
        @Dependency(CodexProviderConfigurationClient.self) var configuration
        try await configuration.synchronize(
            settings.commandPath,
            [distribution.defaultHome().path] + settings.additionalConfigFolders,
            settings.providers
        )
    }

    // MARK: - Private helpers

    private func traexInstaller() -> TraexCLIInstaller {
        TraexCLIInstaller(processRunner: processRunner, command: command, marketplaceSource: marketplaceSource)
    }

    private func cliInstaller() -> CodexCLIInstaller {
        CodexCLIInstaller(
            processRunner: processRunner,
            command: command,
            marketplaceSource: marketplaceSource
        )
    }

    /// Official subscription CODEX_HOME roots used for quota polling:
    /// default root, managed official subscription roots, and additional
    /// configured folders. Explicitly excludes `c-api` so clean pay-as-you-go
    /// API sessions never appear as subscription quota accounts.
    func codexSubscriptionRoots() -> [URL] {
        var candidates: [URL] = [distribution.defaultHome()]
        #if os(macOS)
            if distribution == .codex {
                candidates += accountRegistry.allManagedRoots(CodexPluginCore.pluginID)
            }
        #endif
        candidates += settings.additionalConfigFolders.map {
            URL(fileURLWithPath: $0).standardizedFileURL
        }
        var seen = Set<String>()
        return candidates.map(\.standardizedFileURL).filter { seen.insert($0.path).inserted }
    }

    /// Returns all CODEX_HOME roots to scan/watch/locate rollouts: official
    /// subscription roots plus `~/.ctrlx/a/c-api` when present.
    func codexHomeRoots() -> [URL] {
        var candidates = codexSubscriptionRoots()
        #if os(macOS)
            if distribution == .codex, let cleanAPI = accountRegistry.existingCleanCodexAPIDirectory() {
                candidates.append(cleanAPI)
            }
        #endif
        var seen = Set<String>()
        return candidates.map(\.standardizedFileURL).filter { seen.insert($0.path).inserted }
    }

    // MARK: - Session-end monitor (no Codex `SessionEnd` hook)

    #if os(macOS)
        /// Codex CLI emits no `SessionEnd` event, so the core can't learn from a
        /// hook when a session ends. Instead poll which panes still run a `codex`
        /// process and synthesize a `.sessionEnded` (via `host.emit`) for any
        /// recorded session whose process has exited — reusing the app's existing
        /// yolo-reset + pane-close handling. `host.agentPanesIfAvailable()`
        /// is only called while there are recorded sessions to watch.
        private func startSessionEndMonitor() {
            guard sessionEndMonitor == nil else { return }
            sessionEndMonitor = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(CodexPluginCore.sessionEndPollSeconds))
                    if Task.isCancelled {
                        return
                    }
                    await self?.pollSessionEnds()
                }
            }
        }

        private func stopSessionEndMonitor() {
            sessionEndMonitor?.cancel()
            sessionEndMonitor = nil
        }

        /// One monitor tick. Internal (not `private`) so tests can drive it
        /// deterministically instead of waiting on the timer.
        func pollSessionEnds() async {
            guard let host else { return }
            let records = Dictionary(uniqueKeysWithValues: correlation.allPanes().compactMap { pane in
                correlation.record(forPane: pane).map { (pane, $0) }
            })
            let known = Set(records.keys)
            // Nothing recorded and nothing was live → skip the ps walk entirely.
            guard !known.isEmpty || !previouslyAlivePanes.isEmpty else { return }

            // Failed/unsupported introspection is not a process exit. Preserve
            // both the live baseline and first-successful-tick reconciliation.
            guard let panes = await host.agentPanesIfAvailable() else { return }
            let alive = Set(panes).intersection(known)
            for pane in alive {
                if let origin = await host.eventOrigin(paneID: pane) {
                    sessionEndOrigins[pane] = origin
                }
            }

            // First tick after launch: a recorded pane whose process is already
            // gone is an orphan from a previous run (its session ended while we
            // were down). Drop the stale file silently — a late pane-kill now would
            // be useless and could target an unrelated, reused pane.
            if !didReconcileOrphans {
                didReconcileOrphans = true
                for orphan in known.subtracting(alive) {
                    guard correlation.record(forPane: orphan) == records[orphan] else { continue }
                    // Correlation files only — NOT reviewer snapshots. Orphan
                    // correlations are leftovers from a PREVIOUS app run, and
                    // the in-memory snapshot map starts empty, so there is
                    // nothing of theirs to drop; a snapshot recorded since
                    // launch belongs to a live session (its pane merely has no
                    // codex process yet — e.g. synthetic E2E sessions) and
                    // must survive this reconcile.
                    correlation.remove(pane: orphan)
                }
                previouslyAlivePanes = alive
                return
            }

            let ended = previouslyAlivePanes.subtracting(alive)
            for pane in ended {
                guard let record = records[pane], correlation.record(forPane: pane) == record else { continue }
                removeReviewerSnapshot(pane: pane)
                correlation.remove(pane: pane)
                let currentOrigin = await host.eventOrigin(paneID: pane)
                let origin = currentOrigin ?? sessionEndOrigins.removeValue(forKey: pane)
                sessionEndOrigins.removeValue(forKey: pane)
                await emitSessionEnded(pane: pane, sessionID: origin?.conversationID ?? record.sessionID, origin: origin)
            }
            previouslyAlivePanes = alive
        }

        /// Drops the reviewer snapshot for the session correlated to an ended
        /// pane (the snapshot map is keyed by session id; the poll only knows
        /// panes). Must run before `correlation.remove(pane:)`.
        private func removeReviewerSnapshot(pane: String) {
            guard let sessionID = correlation.record(forPane: pane)?.sessionID else { return }
            notifiedQuestionCalls.removeValue(forKey: sessionID)
            reviewerSnapshots.removeValue(forKey: sessionID)
        }

        /// Synthesize the `.sessionEnded` the missing Codex `SessionEnd` hook would
        /// have produced. `closePaneEligible` folds in the per-agent pref the same
        /// way `CodexTranslator` does for the hook path; we only emit once the
        /// process is actually gone, which is the clean-exit condition.
        private func emitSessionEnded(pane: String, sessionID: String, origin: PluginEventOrigin?) async {
            guard let host else { return }
            await log(.debug, "Codex process exited; synthesizing session end for pane \(pane)")
            await host.emit(PluginEvent(
                pluginID: distribution.pluginID,
                sessionID: sessionID,
                appActions: [.sessionEnded(
                    sessionID: pane,
                    closePaneEligible: settings.closePaneOnSessionEnd
                )],
                tmuxPane: pane
            ), origin: origin)
        }

        private func syncCleanAPIRootIfNeeded(restartWatchersIfMissing: Bool) async {
            guard distribution == .codex,
                  let cleanDir = accountRegistry.existingCleanCodexAPIDirectory() else {
                return
            }
            let normalizedPath = cleanDir.standardizedFileURL.path
            if restartWatchersIfMissing && !watchers.isEmpty && !watchedRootPaths.contains(normalizedPath) {
                stopWatchers()
                startWatchers()
            }
            if marketplaceSource.path != "/" {
                let status = await installStatus(configRoot: normalizedPath)
                if case .notInstalled = status {
                    _ = try? await install(configRoot: normalizedPath)
                }
            }
        }

        private func startWatchers() {
            guard watchers.isEmpty else { return }
            let roots = codexHomeRoots()
            watchedRootPaths = Set(roots.map { $0.standardizedFileURL.path })
            for root in roots {
                let sessionsPath = root.appendingPathComponent(distribution.sessionsDirectory).path
                let watcher = CodexSessionsWatcher(path: sessionsPath) { [weak self] in
                    Task { [weak self] in
                        await self?.refreshProjects()
                    }
                }
                watcher.start()
                watchers.append(watcher)
            }
        }

        private func stopWatchers() {
            for watcher in watchers {
                watcher.stop()
            }
            watchers = []
            watchedRootPaths.removeAll()
        }
    #endif

    private func log(_ level: LogLevel, _ message: String) async {
        // Honor the per-plugin "Log level" setting (Settings → Agents): drop lines
        // below the configured threshold instead of writing every line.
        guard level >= settings.logLevel else { return }
        await host?.log(LogLine(level: level, message: message))
    }
}

private struct CodexVaultProxySpec {
    let binaryPath: String
    let providerID: String
    let expectURL: String
    let envKey: String
    let unsetKeys: [String]
}

private struct CodexProviderLaunch {
    let arguments: [String]
    let environment: [String: String]
    var unsetEnvironment: [String] = []
    var vaultProxy: CodexVaultProxySpec?
}
