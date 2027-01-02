import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
#if os(macOS)
    import CtrlxVaultCore
    import CtrlxVaultProtocol
#endif
import Dependencies
import Foundation
import Logging
import os.lock

/// Errors that can occur when interacting with tmux
package enum TmuxError: Error, LocalizedError {
    case tmuxNotFound
    case invalidPane(target: String)
    case sessionNotFound(name: String)
    case invalidSessionName(reason: String)
    case sessionAlreadyExists(name: String)
    case invalidWindowOrder(reason: String)
    case commandFailed(message: String)

    package var errorDescription: String? {
        switch self {
        case .tmuxNotFound:
            return "tmux is not installed or not in PATH"
        case let .invalidPane(target):
            if target.first == "%", target.count > 1, UInt64(target.dropFirst()) != nil {
                return "Pane '\(target)' not found"
            }
            if target.first == "@", target.count > 1, UInt64(target.dropFirst()) != nil {
                return "Window '\(target)' not found"
            }
            return "Session '\(target)' not found"
        case let .sessionNotFound(name):
            return "Session '\(name)' not found"
        case let .invalidSessionName(reason):
            return "Invalid session name: \(reason)"
        case let .sessionAlreadyExists(name):
            return "A session named '\(name)' already exists"
        case let .invalidWindowOrder(reason):
            return "Invalid window order: \(reason)"
        case let .commandFailed(message):
            return "tmux command failed: \(message)"
        }
    }

    /// Whether this error confirms the inspected tmux pane/window/session disappeared
    /// or changed identity mid-query (distinct from tmux being unavailable or failing).
    package var indicatesMissingOrChangedPane: Bool {
        switch self {
        case .invalidPane,
             .sessionNotFound:
            return true
        case let .commandFailed(message):
            let lower = message.lowercased()
            return lower.contains("can't find pane")
                || lower.contains("can't find window")
                || lower.contains("can't find session")
                || lower.contains("no server running")
                || lower.contains("no sessions")
                || lower.contains("no current target")
                || lower.contains("the terminal changed while resolving")
                || lower.contains("the terminal changed before input arrived")
        case .tmuxNotFound,
             .invalidSessionName,
             .sessionAlreadyExists,
             .invalidWindowOrder:
            return false
        }
    }
}

/// Outcome of a single refresh attempt against tmux. Encapsulates the decision
/// of whether to assign new panes, clear stored state, or preserve the current
/// state — keeping the mutation point in `refreshPanes` to a single switch so
/// `panes` is never written to an intermediate `[]` value mid-refresh.
private enum RefreshOutcome {
    /// list-panes succeeded with parseable output.
    case assign([PaneInfo], layoutPanes: [PaneInfo])
    /// Tmux server confirmed to have no panes/sessions. Clear stored state.
    case empty(reason: String)
    /// Couldn't confidently determine state. Preserve current panes.
    case keep(reason: String, lastError: String?)
}

/// Whether a tmux stderr message definitively indicates no server is running (or no sessions exist).
///
/// This intentionally excludes transient connection errors ("error connecting to",
/// "no such file or directory") which can occur when tmux is busy under load. Those
/// are disambiguated by checking whether the tmux socket file still exists — if
/// the socket is gone, the server genuinely exited (e.g. last session was closed).
private func isNoServerError(_ stderr: String) -> Bool {
    let lower = stderr.lowercased()
    return lower.contains("no server running")
        || lower.contains("no sessions")
        || lower.contains("no current target")
        // "server exited unexpectedly" is tmux's crash message (vs clean shutdown's "no server running")
        || lower.contains("server exited unexpectedly")
}

/// Whether the stderr indicates a connection-level failure (socket gone or unreachable).
/// These errors are ambiguous: they can mean the server genuinely exited (last session closed,
/// socket deleted) or that the server is momentarily unreachable under load.
/// Callers should follow up with a socket-existence check to disambiguate.
private func isConnectionError(_ stderr: String) -> Bool {
    let lower = stderr.lowercased()
    return lower.contains("error connecting to")
        || lower.contains("no such file or directory")
}

/// Retry budget for waiting on a freshly created/split pane to surface via
/// `TmuxService.refreshPanes()`. `refreshPanes()` early-returns the stale cached
/// list while a periodic refresh is already in flight, so a just-created pane
/// can be missing on the first poll (more likely on a slow machine). Shared by
/// AppCoordinator's split-window path and MainView's create-session path so the
/// two retry loops can't drift apart.
package enum PaneSurfaceRetry {
    /// Number of poll attempts before giving up.
    package static let attempts = 20
    /// Delay between attempts.
    package static let delay = Duration.milliseconds(150)

    /// Waits until the local pane cache contains the window owning `paneId`.
    /// A concurrent periodic refresh can make `refreshPanes()` return its old
    /// snapshot, so creation callers must not assume one refresh is sufficient.
    @MainActor
    package static func localWindow(
        containing paneId: String,
        serverID: String? = nil,
        attempts: Int = PaneSurfaceRetry.attempts,
        delay: Duration = PaneSurfaceRetry.delay,
        windows: @escaping @MainActor () -> [LocalTmuxWindow],
        refresh: @escaping @MainActor () async -> Void
    ) async -> LocalTmuxWindow? {
        guard attempts > 0 else { return nil }

        for attempt in 0..<attempts {
            if
                let window = windows().first(where: { window in
                    window.panes.contains(where: { $0.paneId == paneId && (serverID == nil || $0.tmuxServerID == serverID) })
                }) {
                return window
            }
            guard attempt < attempts - 1 else { break }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return nil }
            await refresh()
        }
        return nil
    }

    /// Outcome when polling for a newly created or forked local pane's durable
    /// `WorkspacePaneIdentity` (#16). Distinguishes transient frame-1 `nil` identity
    /// from an explicit session change so callers retry instead of throwing prematurely.
    package enum LocalPaneIdentityOutcome {
        case resolved(window: LocalTmuxWindow, identity: WorkspacePaneIdentity)
        case sessionChanged(window: LocalTmuxWindow)
        case identityMissing(window: LocalTmuxWindow)
        case windowNotFound
    }

    @MainActor
    package static func localPaneIdentity(
        for paneId: String,
        serverID: String? = nil,
        expectedSession: WorkspacePaneIdentity? = nil,
        expectedSessionName: String? = nil,
        excludedPaneID: UUID? = nil,
        attempts: Int = PaneSurfaceRetry.attempts,
        delay: Duration = PaneSurfaceRetry.delay,
        windows: @escaping @MainActor () -> [LocalTmuxWindow],
        paneIdentity: @escaping @MainActor (LocalTmuxWindow, String) -> WorkspacePaneIdentity? = { window, targetPaneID in
            window.panes.first(where: { $0.paneId == targetPaneID })?.workspaceIdentity
        },
        refresh: @escaping @MainActor () async -> Void
    ) async -> LocalPaneIdentityOutcome {
        guard attempts > 0 else { return .windowNotFound }
        var lastWindow: LocalTmuxWindow?

        for attempt in 0..<attempts {
            if
                let window = windows().first(where: { window in
                    (expectedSessionName == nil || window.sessionName == expectedSessionName)
                        && window.panes.contains(where: { $0.paneId == paneId && (serverID == nil || $0.tmuxServerID == serverID) })
                }) {
                lastWindow = window
                let resolvedIdentity = paneIdentity(window, paneId)
                    ?? window.panes.first(where: { $0.paneId == paneId })?.workspaceIdentity
                if let expectedSession {
                    if let resolvedIdentity {
                        if
                            resolvedIdentity.isSameSession(as: expectedSession),
                            excludedPaneID == nil || resolvedIdentity.paneID != excludedPaneID {
                            return .resolved(window: window, identity: resolvedIdentity)
                        }
                        return .sessionChanged(window: window)
                    }
                    if window.panes.compactMap(\.workspaceIdentity).contains(where: { !$0.isSameSession(as: expectedSession) }) {
                        return .sessionChanged(window: window)
                    }
                } else if let resolvedIdentity {
                    if let serverID, resolvedIdentity.serverID != serverID {
                        return .sessionChanged(window: window)
                    }
                    if let excludedPaneID, resolvedIdentity.paneID == excludedPaneID {
                        return .sessionChanged(window: window)
                    }
                    return .resolved(window: window, identity: resolvedIdentity)
                }
            }
            guard attempt < attempts - 1 else { break }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else {
                return lastWindow.map(LocalPaneIdentityOutcome.identityMissing) ?? .windowNotFound
            }
            await refresh()
        }

        if let lastWindow {
            return .identityMissing(window: lastWindow)
        }
        return .windowNotFound
    }
}

/// Service for interacting with tmux via CLI
@Observable
@MainActor
final public class TmuxService {
    @ObservationIgnored private nonisolated let gateStorage = OSAllocatedUnfairLock<AgentWorkflowInputGate?>(initialState: nil)
    package nonisolated var workflowInputGate: AgentWorkflowInputGate? {
        get { gateStorage.withLock { $0 } }
        set { gateStorage.withLock { $0 = newValue } }
    }

    /// Serializes concurrent directory-backed launches per canonical path on this Host
    /// so parallel creates targeting the same Directory reuse a single backing session.
    @ObservationIgnored package let directoryCoordinator = HostDirectoryCoordinator()

    /// Base environment variables set on all sessions/windows/panes created by the app.
    /// Includes Claude Code rendering/accessibility config, color + locale fidelity
    /// hints for the mirror, and oh-my-zsh update suppression.
    ///
    /// Computed (not cached) because the OTEL endpoint reads the port the
    /// receiver ACTUALLY bound, which is only known once its startup bind has
    /// settled — a cached `static let` could freeze a pre-bind snapshot.
    private static var baseEnvironmentVars: [String] {
        var vars = [
            "CLAUDE_CODE_NO_FLICKER=1",
            "DISABLE_AUTO_UPDATE=true",
            "DISABLE_UPDATE_PROMPT=true",
        ]
        // OpenTelemetry export → the Mac-local OTLP receiver (issue #597).
        // Augments the hook channel with per-session token/cost/latency,
        // commit/PR milestones, and permission-mode changes. One-way push;
        // no content gates are enabled (no OTEL_LOG_USER_PROMPTS etc.), so
        // no prompt/tool/body content ever leaves the Claude process. The
        // receiver binds 127.0.0.1 only. `advertisedPort` is the port the
        // receiver actually bound — possibly a fallback candidate when the
        // preferred port was taken; when it never bound at all, skip the OTEL
        // block entirely rather than point agents at a dead (or worse,
        // foreign) endpoint.
        if let otlpPort = OTLPReceiver.advertisedPort {
            vars += [
                "CLAUDE_CODE_ENABLE_TELEMETRY=1",
                "OTEL_METRICS_EXPORTER=otlp",
                "OTEL_LOGS_EXPORTER=otlp",
                "OTEL_EXPORTER_OTLP_PROTOCOL=http/json",
                "OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:\(otlpPort)",
                "OTEL_METRIC_EXPORT_INTERVAL=10000",
            ]
        }
        vars += [
            // Advertise 24-bit color so agents (Claude Code, Codex) and other CLI
            // tools emit RGB sequences instead of downgrading to 256 colors. The
            // matching `RGB` terminal-feature (see applyTerminalFeatureOptions) lets
            // tmux pass that truecolor through to the SwiftTerm mirror.
            "COLORTERM=truecolor",
            // Keep the native terminal cursor visible and disable Claude Code's
            // inverted-text (reverse-video) cursor. A real cursor renders more
            // faithfully in the mirror and is clearer for remote iOS viewers.
            "CLAUDE_CODE_ACCESSIBILITY=1",
        ]
        // Pin a UTF-8 locale so wide characters, box-drawing, and emoji get the
        // correct cell widths in the mirror. Apps launched from Finder/Dock often
        // inherit no LANG at all; fall back to a UTF-8 default in that case, but
        // preserve an already-UTF-8 locale so a non-US user keeps their region.
        let inheritedLang = ProcessInfo.processInfo.environment["LANG"]
        if
            let inheritedLang,
            inheritedLang.uppercased().contains("UTF-8") || inheritedLang.uppercased().contains("UTF8") {
            vars.append("LANG=\(inheritedLang)")
        } else {
            vars.append("LANG=en_US.UTF-8")
        }
        // Pin spawned panes to the app's own TMPDIR so tooling that resolves
        // `$TMPDIR/<file>` sees the same temp dir the app does. In production this
        // equals the value panes already inherit from the app-owned tmux server (a
        // no-op); under the E2E harness the app's TMPDIR is pinned to the test
        // runner's temp dir, so injected `$TMPDIR/<script>` invocations resolve.
        if let tmp = ProcessInfo.processInfo.environment["TMPDIR"], !tmp.isEmpty {
            vars.append("TMPDIR=\(tmp)")
        }
        return vars
    }

    /// Absolute path to the user's login shell. Mirrors tmux's own resolution
    /// chain: `$SHELL` → passwd entry's `pw_shell` → POSIX-guaranteed `/bin/sh`.
    /// Resolved once at first access and baked into `defaultCommandWrapper`
    /// rather than relying on `${SHELL}` indirection inside `/bin/sh -c`, so
    /// the spawned pane runs the exact shell we logged.
    private static let userShellPath = LoginShellPath.resolveUserShell()

    /// Wrapper command installed as tmux's `default-command` so every spawned shell
    /// reports as iTerm. Required for OSC 9;4 progress sequences: Claude Code only
    /// emits them when it believes it's running under iTerm.
    ///
    /// `-e TERM_PROGRAM=iTerm.app` on `new-session` doesn't work — tmux 3.2+
    /// unconditionally overwrites `TERM_PROGRAM=tmux` and
    /// `TERM_PROGRAM_VERSION=<tmux-version>` at shell-spawn time (see tmux's
    /// `spawn.c`), after the session env has been applied. The override happens
    /// before `exec(shell)`, so we re-export here — the prefix runs *after*
    /// tmux's hardcoded set and wins.
    ///
    /// `<userShellPath> -l` mirrors what tmux does when `default-command` is
    /// empty (login shell from `default-shell`). Honors any `$SHELL` that
    /// accepts `-l` as the login-shell flag (zsh/bash/fish/xonsh) — nushell
    /// would error and would need the `exec -a "-name"` argv[0] convention
    /// instead (works because tmux runs `default-command` via `/bin/sh -c`,
    /// which on macOS is bash and supports `exec -a`).
    ///
    /// The leading `printf` emits OSC 10 (default foreground) and OSC 11
    /// (default background) *setter* sequences before the shell starts.
    /// tmux's display parser intercepts them and caches the pane's fg/bg —
    /// so later OSC-10/11 *queries* from inside-pane apps (e.g. Codex CLI's
    /// startup probe) get answered from tmux's cache rather than timing out
    /// against tmux 3.6a's broken outer-terminal forwarding (see tmux/tmux
    /// #4846, openai/codex #22761 / #23489). Without this, Codex falls back
    /// to hardcoded colors — including bold + RGB(0,0,0) for the "● Working"
    /// status, invisible on dark mirror themes.
    ///
    /// The fg/bg values come from the same palette as the renderer, so the
    /// cached value and the rendered background cannot drift when the user
    /// changes themes.
    private var defaultCommandWrapper: String {
        let shell = Self.userShellPath.posixSingleQuoted
        let (fgHex, bgHex) = Self.oscColors(for: themeProvider())
        let oscPreamble = "printf '\\033]10;rgb:\(fgHex)\\007\\033]11;rgb:\(bgHex)\\007'"
        return "\(oscPreamble); TERM_PROGRAM=iTerm.app TERM_PROGRAM_VERSION=3.6.6 exec \(shell) -l"
    }

    /// Returns the `RRRR/GGGG/BBBB` strings tmux expects in an OSC 10/11
    /// setter. The renderer and tmux declaration share the same palette.
    private static func oscColors(for theme: TerminalTheme) -> (fg: String, bg: String) {
        let palette = theme.palette
        return (palette.foreground.oscValue, palette.background.oscValue)
    }

    /// Path to the CtrlX CLI for the `$VISUAL` environment variable.
    /// When set, Ctrl-G in Claude Code opens the in-app prompt editor via `ctrlx edit`.
    public var editorCLIPath: String?

    /// Socket path for the API server. The CLI reads this from `$CTRLX_SOCKET`.
    public var apiSocketPath: String?

    /// Snapshotted only when creating a new shell. Never inject initialization
    /// keystrokes into an existing pane or override the user's dotfiles.
    @ObservationIgnored package var terminalCodexArguments: @MainActor () async -> [String] = { [] }
    @ObservationIgnored package var terminalTraexArguments: @MainActor () async -> [String] = { [] }
    @ObservationIgnored package var terminalAntigravityArguments: @MainActor () async -> [String] = { [] }

    @ObservationIgnored
    @Dependency(TerminalAgentShellFiles.self) private var terminalAgentShellFiles

    private func instrumentedShellCommand() async -> String? {
        guard TerminalAgentShellIntegration.supports(shell: Self.userShellPath) else { return nil }
        let arguments = await terminalCodexArguments()
        let traexArguments = await terminalTraexArguments()
        let antigravityArguments = await terminalAntigravityArguments()
        guard !arguments.isEmpty || !traexArguments.isEmpty || !antigravityArguments.isEmpty else { return nil }
        do {
            let directory = try await terminalAgentShellFiles.prepare(arguments, traexArguments, antigravityArguments)
            return TerminalAgentShellIntegration.launchPrefix(directory: directory) + defaultCommandWrapper
        } catch {
            // Integration is optional; a disk-full or unwritable temp directory
            // must not prevent the user from opening a normal terminal.
            logger.warning("Could not prepare terminal Agent integration: \(error)")
            return nil
        }
    }

    /// When set, spawned shells get `ZDOTDIR=<path>` so zsh reads its startup
    /// files from that directory instead of `$HOME`. Set by the composition
    /// root from the `--zdotdir` launch argument the E2E orchestrator passes:
    /// the shim there sources the user's real dotfiles, then disables history
    /// so test-typed commands never land in the user's `~/.zsh_history`.
    /// Nil (production) leaves the pane environment unchanged.
    public var zdotDirOverride: String?

    /// When true, the user opted into the editor override (issue #591 §5):
    /// `export VISUAL='<editor> edit'` is typed into newly-created shell panes
    /// (and chained onto app-launched agent commands) so CtrlX's in-app
    /// editor wins even when the user's rc files clobber `$VISUAL`. Mirrored from
    /// `AppSettings.editorOverrideMode` by `AppCoordinator`; off by default so
    /// non-consenting users are never typed into.
    public var overrideVisualInShellPanes = false

    /// Pane IDs we've already injected the override into, so a pane is typed into
    /// at most once even across repeated `refreshPanes` calls. Cleared when the
    /// override is turned off so re-enabling re-injects.
    private var injectedOverridePaneIds: Set<String> = []

    /// Guards against overlapping probe runs (startup + a Settings "re-check").
    private var isProbingVisualConflict = false

    /// The user's login shell path — mirrors tmux's resolution chain. Exposed so
    /// the override/probe machinery can pick the right `export` vs `set -gx`
    /// syntax and craft the suggested rc line.
    public var loginShellPath: String {
        Self.userShellPath
    }

    package func agentLaunch(_ preparation: RoomLaunchPreparation) throws -> RoomLaunchPreparation.AgentLaunch? {
        try preparation.agentLaunch(shell: loginShellPath, tmuxExecutable: tmuxPath)
    }

    #if os(macOS)
        /// Shared Host-side Vault preflight + handshake wrapper used by EVERY
        /// tmux launch entry point (new Room, new Window, Workflow, Fork,
        /// Handoff, remote `--host`, and local GUI).
        package struct PreparedVaultLaunch: Sendable {
            package let preparation: RoomLaunchPreparation
            package let agentLaunch: RoomLaunchPreparation.AgentLaunch?
            package let handshake: VaultLaunchHandshake.Handle?

            package func awaitReady() async throws {
                if let handshake {
                    try await VaultLaunchHandshake.waitForResult(handshake)
                }
            }

            package func cleanup() {
                handshake?.cleanup()
            }
        }

        package func prepareVaultLaunch(_ preparation: RoomLaunchPreparation) async throws -> PreparedVaultLaunch {
            var effective = preparation
            var handshake: VaultLaunchHandshake.Handle?
            if let vaultInfo = preparation.vaultProxyLaunchInfo {
                @Dependency(VaultHelperClient.self) var vaultHelper
                try await vaultHelper.preflight(vaultInfo.pluginID, vaultInfo.providerID, vaultInfo.expectURL)
                let handle = try VaultLaunchHandshake.prepare()
                handshake = handle
                effective = preparation.withVaultStatusFile(handle.statusFileURL.path)
            }
            do {
                let launch = try agentLaunch(effective)
                return PreparedVaultLaunch(preparation: effective, agentLaunch: launch, handshake: handshake)
            } catch {
                handshake?.cleanup()
                throw error
            }
        }
    #endif

    package static func recoveryProcess(loginShell: String, invocation: String, prefix: String?, shellCommand: String) -> [String] {
        let line = prefix.map { "\($0); \(invocation)" } ?? invocation
        return [loginShell, "-l", "-i", "-c", line + " && exec /bin/sh -c " + shellCommand.posixSingleQuoted]
    }

    /// The `$VISUAL` value CtrlX wants agents to see: the bundled CLI invoked
    /// with `edit`. Nil when the CLI isn't in the bundle.
    private var ctrlxVisualValue: String? {
        guard let editorCLIPath else { return nil }
        return "\(editorCLIPath) edit"
    }

    /// Full environment variables list including VISUAL when editor CLI is available.
    private var terminalEnvironmentVars: [String] {
        var vars = Self.baseEnvironmentVars
        if let editorCLIPath {
            vars.append("VISUAL=\(editorCLIPath) edit")
        }
        if let apiSocketPath {
            vars.append("CTRLX_SOCKET=\(apiSocketPath)")
        }
        if let zdotDirOverride {
            vars.append("ZDOTDIR=\(zdotDirOverride)")
        }
        return vars
    }

    package func workspaceRecoveryClient() -> WorkspaceTmuxClient {
        @Dependency(WorkspaceRecoverySystem.self) var system
        return WorkspaceTmuxRecovery(
            run: { [self] in try await runTmuxCommand($0) },
            shell: { [self] in await recoveryShell() },
            system: system
        ).client
    }

    private func recoveryShell() async -> (command: String, environment: [String]) {
        let command = await instrumentedShellCommand() ?? defaultCommandWrapper
        return (command, terminalEnvironmentVars)
    }

    package func workspaceAgentPane(_ runtimeID: String) async throws -> WorkspaceRecoveryAgentPane {
        let result = try await runTmuxCommand(["display-message", "-p", "-t", runtimeID, WorkspaceAgentTerminal.inspectionFormat])
        return try WorkspaceAgentTerminal.parse(result)
    }

    package func launchWorkspaceAgent(
        runtimeID: String,
        pane: WorkspaceRecoveryPane,
        record: WorkspaceRecoveryAgentLaunch,
        command: AgentForkLaunch?,
        launchContext: WorkspaceRecoveryAgentLaunchContext? = nil
    ) async throws {
        @Dependency(WorkspaceRecoverySystem.self) var system
        guard system.directoryExists(pane.directory) else { throw WorkspaceRecoveryError("The original working folder is unavailable: \(pane.directory)") }
        let process: [String]
        var launchPayload: String?
        #if os(macOS)
            var vaultLaunch: PreparedVaultLaunch?
        #endif
        if let command {
            let preparation = RoomLaunchPreparation(workingDirectory: pane.directory, fork: command)
            #if os(macOS)
                let preparedVault = try await prepareVaultLaunch(preparation)
                guard let launch = preparedVault.agentLaunch else {
                    preparedVault.cleanup()
                    throw WorkspaceRecoveryError("The Agent did not provide a resume command.")
                }
                vaultLaunch = preparedVault
            #else
                guard let launch = try agentLaunch(preparation) else { throw WorkspaceRecoveryError("The Agent did not provide a resume command.") }
            #endif
            launchPayload = launch.payload
            process = Self.recoveryProcess(
                loginShell: loginShellPath,
                invocation: launch.command,
                prefix: overrideCommandPrefix(),
                shellCommand: await recoveryShell().command
            )
        } else {
            process = ["/bin/sh", "-c", await recoveryShell().command]
        }
        var promptScope: (
            workspace: WorkspacePaneIdentity,
            directory: String,
            claim: AgentWorkflowInputGate.Claim,
            pluginID: String,
            folderTrust: AgentPromptFolderTrust?
        )?
        if
            record.kind == .resume,
            command != nil,
            let launchContext,
            onAgentPromptLaunch != nil,
            let gate = workflowInputGate {
            let descriptor = launchContext.descriptor
            let claim = gate.claim(paneID: runtimeID)
            let folderTrust: AgentPromptFolderTrust?
            if AgentFolderTrustPath.matches(pane.directory, descriptor.projectPath), UUID(uuidString: descriptor.sessionID) != nil {
                let promptContext = AgentPromptLaunchContext(
                    pluginID: descriptor.pluginID,
                    mode: .resume(conversationID: descriptor.sessionID),
                    directory: pane.directory,
                    workspaceRecovery: .init(
                        record: record,
                        descriptor: descriptor,
                        sessionOrbieHostID: launchContext.sessionOrbieHostID
                    )
                )
                folderTrust = await preparePromptFolderTrust?(promptContext, launchContext.workspace, runtimeID)
            } else {
                folderTrust = nil
            }
            promptScope = (launchContext.workspace, pane.directory, claim, descriptor.pluginID, folderTrust)
        }
        let environment = terminalEnvironmentVars
        do {
            try await setLaunchPayload(launchPayload, paneID: runtimeID)
            let arguments = WorkspaceAgentTerminal.launchArguments(runtimeID: runtimeID, pane: pane, record: record, process: process, environment: environment)
            let result = try await runTmuxCommand(arguments)
            try WorkspaceAgentTerminal.verifyLaunch(result, record: record)
            #if os(macOS)
                try await vaultLaunch?.awaitReady()
            #endif
            if let promptScope {
                onAgentPromptLaunch?(
                    promptScope.workspace,
                    promptScope.directory,
                    promptScope.claim,
                    nil,
                    promptScope.pluginID,
                    promptScope.folderTrust
                )
            }
        } catch {
            #if os(macOS)
                vaultLaunch?.cleanup()
            #endif
            await clearLaunchPayload(paneID: runtimeID)
            throw error
        }
    }

    package typealias TmuxArchiveCloseOperation = @MainActor (_ beforePhysicalClose: @escaping @MainActor () throws -> Void) async throws -> Void

    public struct AgentPromptLaunchContext: Sendable {
        package struct WorkspaceRecovery: Sendable {
            package let record: WorkspaceRecoveryAgentLaunch
            package let descriptor: AgentResumeDescriptor
            package let sessionOrbieHostID: UUID?
        }

        public let pluginID: String
        public let mode: AgentFolderTrustLaunchMode
        public let directory: String
        public let trustLease: AgentPromptFolderTrustLease?
        package let workspaceRecovery: WorkspaceRecovery?

        public init(
            pluginID: String,
            mode: AgentFolderTrustLaunchMode = .fresh,
            directory: String,
            trustLease: AgentPromptFolderTrustLease? = nil
        ) {
            self.pluginID = pluginID
            self.mode = mode
            self.directory = directory
            self.trustLease = trustLease
            self.workspaceRecovery = nil
        }

        package init(
            pluginID: String,
            mode: AgentFolderTrustLaunchMode,
            directory: String,
            trustLease: AgentPromptFolderTrustLease? = nil,
            workspaceRecovery: WorkspaceRecovery
        ) {
            self.pluginID = pluginID
            self.mode = mode
            self.directory = directory
            self.trustLease = trustLease
            self.workspaceRecovery = workspaceRecovery
        }
    }

    @ObservationIgnored package var workspaceCloseHandler: WorkspaceRecoveryCloseHandler?
    @ObservationIgnored package var archiveCloseHandler: (@MainActor (TmuxCloseArchiveRequest, @escaping TmuxArchiveCloseOperation) async throws -> Void)?
    @ObservationIgnored package var preparePromptFolderTrust: (@MainActor (AgentPromptLaunchContext, WorkspacePaneIdentity, String) async -> AgentPromptFolderTrust?)?
    @ObservationIgnored package var onAgentPromptLaunch: (@MainActor (WorkspacePaneIdentity, String, AgentWorkflowInputGate.Claim, String?, String?, AgentPromptFolderTrust?) -> Void)?
    @ObservationIgnored private var restartedAgentSessions: [String: AgentSessionIdentity] = [:]

    package func shouldCloseAgentPane(after context: AgentSessionEndContext, eligible: Bool) -> Bool {
        guard
            let restarted = restartedAgentSessions.removeValue(forKey: context.pane.paneId),
            restarted.source.pluginID == context.pluginID,
            restarted.source.sessionID == context.conversationID,
            restarted.runtimeID == context.pane.agentSession?.processRuntimeID,
            restarted.source.workspaceIdentity?.isSamePane(as: context.pane.workspaceIdentity) == true else { return eligible }
        return false
    }

    package func restartAgent(
        _ proof: AgentSessionIdentity, command: AgentRestartLaunch, inputClaim: AgentWorkflowInputGate.Claim? = nil,
        extraEnvironment: [String: String] = [:],
        handleStartupPrompts: (@MainActor @Sendable (AgentWorkflowInputGate.Claim) -> Void)? = nil,
        validate: @escaping @MainActor @Sendable () async throws -> Void
    ) async throws {
        guard let gate = workflowInputGate else { throw AgentRestartError("The terminal input queue is not ready.") }
        let launch = try await prepareAgentRestart(command, source: proof.source, extraEnvironment: extraEnvironment)
        do {
            try await gate.restart(paneID: proof.source.paneID, inputClaim: inputClaim) { @MainActor claim in
                try await self.performAgentRestart(proof, launch: launch, gate: gate, claim: claim, validate: validate)
                if let handleStartupPrompts {
                    handleStartupPrompts(claim)
                } else if inputClaim == nil, let workspace = proof.source.workspaceIdentity {
                    self.onAgentPromptLaunch?(workspace, proof.source.workingDirectory, claim, proof.runtimeID, proof.source.pluginID, nil)
                }
            }
        } catch {
            #if os(macOS)
                await launch.vaultSession?.cancel()
            #endif
            throw error
        }
    }

    private struct PreparedAgentRestart {
        package let process: [String]
        package let environment: [String]
        package let payload: String?
        #if os(macOS)
            package let vaultSession: VaultAuthorizedSession?
        #endif
    }

    private func prepareAgentRestart(
        _ restart: AgentRestartLaunch,
        source: AgentForkSource,
        extraEnvironment: [String: String] = [:]
    ) async throws -> PreparedAgentRestart {
        let shell = await recoveryShell()
        var prefix = overrideCommandPrefix()
        var command = restart.resume
        #if os(macOS)
            var vaultSession: VaultAuthorizedSession?
            if
                let vaultInfo = VaultLaunchSpec.parseProxyLaunchInfo(
                    command: command.command.command,
                    arguments: command.command.args
                ),
                let unwrapped = VaultLaunchSpec.unwrapProxyInvocation(
                    command: command.command.command,
                    arguments: command.command.args
                ) {
                // Step 1: Non-interactive preflight catches locked Mac / missing
                // profile / URL mismatch immediately before prompting.
                @Dependency(VaultHelperClient.self) var vaultHelper
                try await vaultHelper.preflight(vaultInfo.pluginID, vaultInfo.providerID, vaultInfo.expectURL)
                // Step 2: Acquire single Touch ID authorization & ephemeral proxy
                // BEFORE terminating the running Agent so user cancellation or
                // timeout leaves the existing session untouched.
                let session = try await vaultHelper.authorizeSession(
                    vaultInfo.pluginID,
                    vaultInfo.providerID,
                    vaultInfo.expectURL,
                    .seconds(45)
                )
                vaultSession = session

                // Unwrap outer `CtrlXVault proxy` so respawn runs directly against
                // the pre-authorized local proxy without a second Touch ID prompt.
                var env = command.command.env
                for key in vaultInfo.unsetKeys {
                    env.removeValue(forKey: key)
                }
                if !vaultInfo.envKey.isEmpty {
                    env[vaultInfo.envKey] = session.placeholderToken
                }
                if let baseURLEnvKey = vaultInfo.baseURLEnvKey, !baseURLEnvKey.isEmpty {
                    env[baseURLEnvKey] = session.localBaseURL
                }
                if env["CTRLX_AGENT_PROVIDER_ID"] == nil {
                    env["CTRLX_AGENT_PROVIDER_ID"] = vaultInfo.providerID
                }
                let vaultBinaryPath = command.command.command
                let rewrittenArgs = unwrapped.arguments.map { arg in
                    arg.replacingOccurrences(of: VaultLaunchSpec.baseURLPlaceholder, with: session.localBaseURL)
                }
                let combinedUnset = Array(Set(command.command.unsetEnvironment + command.unsetEnvironment + vaultInfo.unsetKeys)).sorted()
                let updatedCmd: LaunchCommand
                if let socketPath = session.sessionSocketPath, !socketPath.isEmpty {
                    // Wrap the respawned Agent in the non-prompting `exec-session`
                    // lifecycle client so `serve-session` tears down immediately
                    // when the Agent exits (while the tmux pane returns to shell).
                    updatedCmd = LaunchCommand(
                        command: vaultBinaryPath,
                        args: ["exec-session", "--socket", socketPath, "--", unwrapped.command] + rewrittenArgs,
                        env: env,
                        unsetEnvironment: combinedUnset
                    )
                } else {
                    updatedCmd = LaunchCommand(
                        command: unwrapped.command,
                        args: rewrittenArgs,
                        env: env,
                        unsetEnvironment: combinedUnset
                    )
                }
                command = AgentForkLaunch(command: updatedCmd, unsetEnvironment: combinedUnset)
            }
        #endif

        do {
            if let checkReadiness = restart.checkReadiness {
                let inherited = try await restartEnvironment(source, overrides: shell.environment)
                let login = try await AgentRestartTerminal.loginEnvironment(
                    shell: loginShellPath, prefix: prefix, directory: source.workingDirectory, environment: inherited, runner: processRunner
                )
                var prepared = login.variables
                for key in command.unsetEnvironment + command.command.unsetEnvironment {
                    prepared.removeValue(forKey: key)
                }
                prepared.merge(command.command.env) { _, scoped in scoped }
                try await checkReadiness(prepared)
                if extraEnvironment[AgentLaunchTokens.autoResumeEnvKey] == nil {
                    prepared.removeValue(forKey: AgentLaunchTokens.autoResumeEnvKey)
                }
                prepared.merge(extraEnvironment) { _, added in added }
                command = AgentForkLaunch(command: LaunchCommand(command: command.command.command, args: command.command.args, env: prepared))
                prefix = "umask \(login.fileCreationMask)"
            } else {
                var env = command.command.env
                var unset = command.command.unsetEnvironment
                if
                    extraEnvironment[AgentLaunchTokens.autoResumeEnvKey] == nil,
                    RoomLaunchPreparation.supportsPayloadShell(loginShellPath),
                    !unset.contains(AgentLaunchTokens.autoResumeEnvKey) {
                    unset.append(AgentLaunchTokens.autoResumeEnvKey)
                }
                env.merge(extraEnvironment) { _, added in added }
                command = AgentForkLaunch(
                    command: LaunchCommand(command: command.command.command, args: command.command.args, env: env, unsetEnvironment: unset),
                    unsetEnvironment: command.unsetEnvironment,
                    expectedConversationID: command.expectedConversationID
                )
            }
            let exactEnvironment = restart.checkReadiness != nil
            let preparation = RoomLaunchPreparation(workingDirectory: source.workingDirectory, fork: command)
            guard let launch = try preparation.agentLaunch(shell: loginShellPath, tmuxExecutable: tmuxPath, exactEnvironment: exactEnvironment) else {
                throw AgentRestartError("The Agent returned no Resume command.")
            }
            let process = AgentRestartTerminal.process(
                loginShell: exactEnvironment ? nil : loginShellPath, invocation: launch.command,
                prefix: prefix, shellCommand: shell.command
            )
            #if os(macOS)
                return PreparedAgentRestart(process: process, environment: shell.environment, payload: launch.payload, vaultSession: vaultSession)
            #else
                return PreparedAgentRestart(process: process, environment: shell.environment, payload: launch.payload)
            #endif
        } catch {
            #if os(macOS)
                await vaultSession?.cancel()
            #endif
            throw error
        }
    }

    private func restartEnvironment(_ source: AgentForkSource, overrides: [String]) async throws -> [String: String] {
        guard let workspace = source.workspaceIdentity else { throw AgentRestartError("The Agent terminal identity is not verified.") }
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("ctrlx-resume-environment-\(UUID().uuidString)")
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        let snapshot = root.appendingPathComponent("environment")
        // run-shell supplies the target session's tmux environment. Redirect
        // it privately so neither stdout nor an error reaches the source pane.
        let path = snapshot.path.replacingOccurrences(of: "#", with: "##").posixSingleQuoted
        let capture = "umask 077; (/usr/bin/env -0 > \(path)) 2>/dev/null; true"
        _ = try await runWorkspaceCommand([["run-shell", "-t", source.paneID, capture]], target: source.paneID, identity: workspace)
        var environment = try AgentRestartTerminal.environment(from: Data(contentsOf: snapshot))
        environment["TMUX_PANE"] = source.paneID
        for variable in overrides {
            let parts = variable.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 {
                environment[String(parts[0])] = String(parts[1])
            }
        }
        return environment
    }

    /// Read-only preflight; Resume repeats this check inside its input queue.
    package func stoppedRoleSnapshot(_ pane: PaneInfo) async throws -> AgentRestartTerminal.Snapshot {
        guard let identity = pane.workspaceIdentity else { throw AgentRoleNotLaunchedError(reason: "The terminal identity is unavailable.") }
        let result = try await runWorkspaceCommand([
            ["display-message", "-p", "-t", pane.paneId, AgentRestartTerminal.format],
            ["show-options", "-p", "-q", "-t", pane.paneId, "remain-on-exit"],
        ], target: pane.paneId, identity: identity)
        let snapshot = try AgentRestartTerminal.Snapshot(output: result.stdoutString)
        let occupants = try await processRunner.run(executable: "/bin/ps", arguments: ["-t", snapshot.tty, "-o", "pid="], environment: nil, timeout: 5)
        try AgentRestartTerminal.validateStopped(snapshot, occupants: occupants)
        return snapshot
    }

    /// Called after explicit confirmation to replace a stopped Agent's shell.
    /// Uses the same identity guard, launch payload and input queue as Exit and Resume.
    package func resumeStoppedRole(
        _ pane: PaneInfo, directory: String, command: AgentForkLaunch, intentID: UUID,
        promptLaunch: AgentPromptLaunchContext? = nil
    ) async throws {
        guard let identity = pane.workspaceIdentity, let gate = workflowInputGate else {
            throw AgentRoleNotLaunchedError(reason: "The terminal identity or input queue is unavailable.")
        }
        try await gate.human(paneID: pane.paneId) { @MainActor in
            let arguments: [String]
            let resolvedDirectory: String
            var folderTrust: AgentPromptFolderTrust?
            #if os(macOS)
                var vaultLaunch: PreparedVaultLaunch?
            #endif
            do {
                @Dependency(RoomDirectoryClient.self) var directories
                resolvedDirectory = try await directories.resolve(directory)
                let preparation = RoomLaunchPreparation(workingDirectory: resolvedDirectory, fork: command)
                #if os(macOS)
                    let preparedVault = try await self.prepareVaultLaunch(preparation)
                    guard let launch = preparedVault.agentLaunch else {
                        preparedVault.cleanup()
                        throw AgentRestartError("The Agent returned no Resume command.")
                    }
                    vaultLaunch = preparedVault
                #else
                    guard let launch = try self.agentLaunch(preparation) else {
                        throw AgentRestartError("The Agent returned no Resume command.")
                    }
                #endif
                let shell = await self.recoveryShell()
                let snapshot = try await self.stoppedRoleSnapshot(pane)
                let process = AgentRestartTerminal.process(loginShell: self.loginShellPath, invocation: launch.command, prefix: self.overrideCommandPrefix(), shellCommand: shell.command)
                let commands = try AgentRestartTerminal.launchCommands(paneID: pane.paneId, original: snapshot, ready: snapshot, directory: resolvedDirectory, process: process, environment: shell.environment, payload: launch.payload, roleResumeID: intentID)
                arguments = try WorkspaceTerminalInputGuard.arguments(target: pane.paneId, identity: identity, commands: commands)
                if let promptLaunch {
                    let context = AgentPromptLaunchContext(
                        pluginID: promptLaunch.pluginID,
                        mode: promptLaunch.mode,
                        directory: resolvedDirectory,
                        trustLease: promptLaunch.trustLease
                    )
                    folderTrust = await self.preparePromptFolderTrust?(context, identity, pane.paneId)
                }
            } catch {
                #if os(macOS)
                    vaultLaunch?.cleanup()
                #endif
                throw AgentRoleNotLaunchedError(reason: error.localizedDescription)
            }
            var input = ["source-file", "-"]
            if let socketPath = self.socketPath {
                input = ["-S", socketPath] + input
            }
            let script = arguments.map(\.posixSingleQuoted).joined(separator: " ") + "\n"
            do {
                let claim = gate.claim(paneID: pane.paneId)
                let result = try await self.processRunner.runWithInput(executable: self.tmuxPath, arguments: input, environment: ["TMUX": "", "TMUX_PANE": ""], timeout: nil, input: Data(script.utf8))
                let output = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                if result.isSuccess, [AgentRestartTerminal.rejection, WorkspaceTerminalInputGuard.rejection].contains(output) {
                    throw AgentRoleNotLaunchedError(reason: "The terminal changed before Resume could start. Check its tab and try again.")
                }
                guard result.isSuccess, output == AgentRestartTerminal.success else {
                    throw AgentRestartError("Resume was not confirmed. Check the original tab before retrying. \(result.stderrString)")
                }
                #if os(macOS)
                    try await vaultLaunch?.awaitReady()
                #endif
                if let promptLaunch {
                    self.onAgentPromptLaunch?(identity, resolvedDirectory, claim, nil, promptLaunch.pluginID, folderTrust)
                }
            } catch {
                #if os(macOS)
                    vaultLaunch?.cleanup()
                #endif
                throw error
            }
        }
    }

    private func restartTerminal(_ source: AgentForkSource) async throws -> AgentRestartTerminal.Snapshot {
        let result = try await runWorkspaceCommand([
            ["display-message", "-p", "-t", source.paneID, AgentRestartTerminal.format],
            AgentRestartTerminal.readExitSetting(paneID: source.paneID),
        ], target: source.paneID, identity: source.workspaceIdentity)
        guard let output = AgentRestartTerminal.reply(result) else {
            throw AgentRestartError("The Agent terminal could not be inspected.")
        }
        return try AgentRestartTerminal.Snapshot(output: output)
    }

    private func performAgentRestart(
        _ proof: AgentSessionIdentity, launch: PreparedAgentRestart,
        gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim, validate: @MainActor @Sendable () async throws -> Void
    ) async throws {
        let source = proof.source
        let paneID = source.paneID
        guard let workspace = source.workspaceIdentity else { throw AgentRestartError("The Agent terminal identity is not verified.") }
        let original = try await restartTerminal(source)
        guard !original.isDead else {
            throw AgentRestartError("The Agent exited before restart. Resume was not sent.")
        }
        let retain = AgentRestartTerminal.guardedCommands(paneID: paneID, snapshot: original, commands: [
            ["set-option", "-p", "-t", paneID, "remain-on-exit", "on"],
            AgentRestartTerminal.readExitSetting(paneID: paneID),
        ])
        let retained = try await runWorkspaceCommand(retain, target: paneID, identity: workspace)
        if AgentRestartTerminal.reply(retained) == AgentRestartTerminal.rejection {
            throw AgentRestartError("The terminal process changed before restart.")
        }
        @Dependency(AgentRestartProcessClient.self) var processes
        var stage = "retain"
        var exitDeadline: ContinuousClock.Instant?
        do {
            guard AgentRestartTerminal.reply(retained) == "remain-on-exit on" else {
                throw AgentRestartError("Could not confirm terminal retention. The Agent was kept running.")
            }
            stage = "exit"
            try await validate()
            try Task.checkCancellation()
            guard workflowInputGate === gate else { throw AgentRestartError("The terminal input queue changed before restart.") }
            try gate.perform(claim, beginsAgentExit: true) { try processes.terminate(proof.processID, proof.runtimeID) }
            // No suspension between SIGTERM and recording its owner. Keep this
            // through timeouts/launch failures until that process's end is handled.
            restartedAgentSessions[paneID] = proof
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            exitDeadline = deadline
            logger.info("Agent restart \(paneID): sent SIGTERM")
            var attempts = 0
            while ContinuousClock.now < deadline {
                stage = "wait"
                let ready = try await waitForRestartTerminal(proof, original: original, gate: gate, claim: claim, deadline: deadline)
                stage = "resume"
                let commands = try AgentRestartTerminal.launchCommands(paneID: paneID, original: original, ready: ready, directory: source.workingDirectory, process: launch.process, environment: launch.environment, payload: launch.payload)
                let guarded = try WorkspaceTerminalInputGuard.arguments(target: paneID, identity: workspace, commands: commands)
                var arguments = ["source-file", "-"]
                if let socketPath {
                    arguments = ["-S", socketPath] + arguments
                }
                // Provider secrets stay on stdin, never in tmux client arguments or logs.
                let script = guarded.map(\.posixSingleQuoted).joined(separator: " ") + "\n"
                try validateResumeInput(gate, claim: claim)
                guard ContinuousClock.now < deadline else { break }
                attempts += 1
                let result = try await processRunner.runWithInput(executable: tmuxPath, arguments: arguments, environment: ["TMUX": "", "TMUX_PANE": ""], timeout: nil, input: Data(script.utf8))
                let reply = AgentRestartTerminal.reply(result)
                // Only the inner guard proves no payload was installed and no
                // respawn ran. Revalidate from scratch without signalling again.
                if reply == AgentRestartTerminal.rejection {
                    logger.info("Agent restart \(paneID): target changed before launch, rechecking (attempt \(attempts))")
                    continue
                }
                if reply == WorkspaceTerminalInputGuard.rejection {
                    logger.warning("Agent restart \(paneID): workspace changed before launch")
                    throw AgentRestartError("The workspace terminal changed. Resume was not sent.")
                }
                guard let reply, AgentRestartTerminal.confirmed(reply, original: original, marker: AgentRestartTerminal.success) else {
                    if reply?.split(separator: "\n").last == Substring(AgentRestartTerminal.success) {
                        stage = "verify exit setting"
                        throw AgentRestartError("Resume started, but the terminal exit setting was not restored. Check the original tab.")
                    }
                    logger.warning("Agent restart \(paneID): unconfirmed launch (status \(result.exitCode))")
                    throw AgentRestartError("Resume could not be confirmed. Check the original tab before retrying.")
                }
                logger.info("Agent restart \(paneID): confirmed launch and exit setting (attempt \(attempts))")
                #if os(macOS)
                    if let vaultSession = launch.vaultSession {
                        do {
                            try await vaultSession.awaitAttach()
                        } catch {
                            await vaultSession.cancel()
                            throw AgentRestartError("Resume started, but CtrlXVault proxy could not bind to the Agent: \(error.localizedDescription)")
                        }
                    }
                #endif
                return
            }
            throw AgentRestartError("The terminal did not settle in time. Check the original tab before resuming manually.")
        } catch {
            logger.warning("Agent restart \(paneID): stopped at \(stage)")
            // Keep rejecting input during shutdown even if the caller cancelled.
            await Task {
                if let exitDeadline {
                    @Dependency(AgentSessionIdentityClient.self) var identities
                    while ContinuousClock.now < exitDeadline, identities.runtimeID(proof.processID) == proof.runtimeID {
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    // A signalled pane root can still exit after the deadline.
                    // Only a surviving wrapper can safely return to its old setting.
                    if original.processID == proof.processID {
                        return
                    }
                }
                await restoreRestartSetting(paneID: paneID, workspace: workspace, original: original)
            }.value
            throw error
        }
    }

    private func restoreRestartSetting(paneID: String, workspace: WorkspacePaneIdentity, original: AgentRestartTerminal.Snapshot) async {
        do {
            let restore = AgentRestartTerminal.guardedRestore(paneID: paneID, original: original)
            let result = try await runWorkspaceCommand(restore, target: paneID, identity: workspace)
            let reply = AgentRestartTerminal.reply(result)
            if reply == AgentRestartTerminal.rejection {
                logger.info("Agent restart \(paneID): left dead or changed terminal untouched")
            } else if let reply, AgentRestartTerminal.confirmed(reply, original: original, marker: AgentRestartTerminal.restored) {
                logger.info("Agent restart \(paneID): restored exit setting")
            } else {
                logger.warning("Agent restart \(paneID): exit setting restoration not confirmed")
            }
        } catch { logger.warning("Agent restart \(paneID): could not verify exit setting cleanup") }
    }

    private func validateResumeInput(_ gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim) throws {
        try Task.checkCancellation()
        guard workflowInputGate === gate, (try? gate.validate(claim)) != nil else {
            throw AgentRestartError("Terminal input changed during restart. Neither the input nor Resume was sent. Check the original tab before trying again.")
        }
    }

    private func waitForRestartTerminal(
        _ proof: AgentSessionIdentity, original: AgentRestartTerminal.Snapshot,
        gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim, deadline: ContinuousClock.Instant
    ) async throws -> AgentRestartTerminal.Snapshot {
        @Dependency(AgentSessionIdentityClient.self) var identities
        var previous: AgentRestartTerminal.Snapshot?
        while ContinuousClock.now < deadline {
            try validateResumeInput(gate, claim: claim)
            let current = try await restartTerminal(proof.source)
            guard current.canFollow(original), current.remainOnExit == "on" else {
                throw AgentRestartError("The terminal process or exit setting changed during restart. Its current process was kept.")
            }
            var idle = false
            if identities.runtimeID(proof.processID) != proof.runtimeID {
                let occupants = try await processRunner.run(executable: "/bin/ps", arguments: ["-t", current.tty, "-o", "pid="], environment: nil, timeout: 5)
                idle = try AgentRestartTerminal.isFree(current, occupants: occupants)
            }
            // A wrapper can briefly be the only process before exec'ing the
            // login shell. Require two matching idle samples for a live shell.
            if idle, current.isDead || previous == current {
                return current
            }
            previous = idle ? current : nil
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AgentRestartError("The Agent terminal did not become idle. Check it before resuming manually.")
    }

    @ObservationIgnored private nonisolated let processDependencies = TmuxProcessDependencies()
    private nonisolated var processRunner: ProcessRunner {
        processDependencies.runner
    }

    private let logger = Logger(label: "com.jicezeng.ctrlx.tmuxservice")
    @ObservationIgnored private nonisolated let commandConfiguration = OSAllocatedUnfairLock(initialState: (path: "/opt/homebrew/bin/tmux", socket: String?.none))
    private nonisolated var tmuxPath: String {
        commandConfiguration.withLock { $0.path }
    }

    private nonisolated var socketPath: String? {
        commandConfiguration.withLock { $0.socket }
    }

    /// Current list of available panes (updated by refreshPanes)
    public private(set) var panes: [PaneInfo] = [] {
        didSet {
            cachedWindows = nil
            cachedRooms = nil
        }
    }

    /// Window links retain one route per session, while pane state uses one route per physical pane.
    @ObservationIgnored package private(set) var layoutPanes: [PaneInfo] = []

    @ObservationIgnored private var cachedWindows: [LocalTmuxWindow]?
    @ObservationIgnored private var cachedRooms: [LocalRoom]?

    // Host-wide deduplication: local and remote Macs share the same opener.
    @ObservationIgnored package var codexQuestionStates: [String: CodexQuestionExpansionState] = [:]
    @ObservationIgnored package var codexQuestionIDs: [String: String] = [:]
    @ObservationIgnored package var codexQuestionChecks: Set<String> = []

    /// Panes grouped by tmux window (derived from panes)
    public var windows: [LocalTmuxWindow] {
        let panes = panes
        if let cachedWindows {
            return cachedWindows
        }
        let sample = HostPerformanceMetrics.shared.begin()
        defer { HostPerformanceMetrics.shared.record(.windowGrouping, since: sample) }
        let result = LocalTmuxWindow.groupPanes(panes)
        cachedWindows = result
        return result
    }

    /// Windows grouped by tmux session (derived from windows)
    public var resourceRooms: [ResourceRoom] = [] {
        didSet {
            if oldValue != resourceRooms {
                cachedRooms = nil
            }
        }
    }

    public var sessions: [LocalRoom] {
        // Cache hits must retain observation of both source collections.
        _ = panes
        let resources = resourceRooms
        if let cachedRooms {
            return cachedRooms
        }
        let windows = windows
        let sample = HostPerformanceMetrics.shared.begin()
        defer { HostPerformanceMetrics.shared.record(.sessionGrouping, since: sample) }
        let result = LocalRoom.groupWindows(windows, resources: resources)
        cachedRooms = result
        return result
    }

    package func room(named name: String) -> LocalRoom? {
        let panes = panes
        let resources = resourceRooms
        if let cachedRooms {
            return cachedRooms.first { $0.sessionName == name }
        }
        let selected = panes.filter { $0.sessionName == name }
        return LocalRoom.groupWindows(
            LocalTmuxWindow.groupPanes(selected), resources: resources.filter { $0.name == name }
        ).first
    }

    /// Selection-only lookups do not need to construct every window and session.
    package func containsSession(named name: String) -> Bool {
        let panes = panes
        let resources = resourceRooms
        if let cachedRooms {
            return cachedRooms.contains { $0.sessionName == name }
        }
        return panes.contains { $0.sessionName == name } || resources.contains { $0.name == name }
    }

    /// Handler called when the pane list changes (after refreshPanes detects a change)
    private var onPanesChanged: (@Sendable () async -> Void)?

    /// Error from the last refresh attempt, if any
    public private(set) var lastError: String?

    /// Whether the initial pane discovery is in progress. Permanent background
    /// polling is deliberately kept out of the SwiftUI observation graph.
    public private(set) var isRefreshing = false

    /// Serializes refreshes without publishing every background poll into the
    /// SwiftUI observation graph. `isRefreshing` is UI state; this is I/O state.
    @ObservationIgnored private var refreshInFlight = false
    @ObservationIgnored private var paneRefreshWaiters: [CheckedContinuation<Void, Never>] = []

    /// A reorder spans several tmux subprocesses and therefore several actor
    /// suspension points. Reject a second transaction for the same session
    /// instead of interleaving two otherwise-valid swap plans.
    @ObservationIgnored private var windowReordersInFlight: Set<String> = []

    /// The loading indicator is only for the first snapshot after configuration,
    /// not for the permanent discovery poll (including a legitimately empty tmux).
    @ObservationIgnored private var hasCompletedInitialRefresh = false
    public private(set) var hasAuthoritativePaneSnapshot = false
    /// Monotonic timestamp captured right before querying tmux in `refreshPanes()`.
    @ObservationIgnored public private(set) var lastRefreshStartedAt: ContinuousClock.Instant?

    /// Both the app-wide reconciler and agent plugins inspect the same process
    /// tree. Share one short-lived snapshot so coincident 5s/10s polls do not
    /// launch duplicate `tmux list-panes` and `ps` processes.
    @ObservationIgnored private var cachedAgentProcessSnapshot: AgentProcessSnapshot?
    @ObservationIgnored private var agentProcessSnapshotTask: Task<AgentProcessSnapshot?, Error>?
    @ObservationIgnored private var agentProcessSnapshotGeneration: UInt64 = 0

    /// Sessions that currently have terminal clients attached (resize is controlled by the client)
    public private(set) var attachedSessionNames: Set<String> = []

    /// Closure that returns the user's currently-selected mirror theme.
    /// Read each time `defaultCommandWrapper` is evaluated so the OSC 10/11
    /// setters baked into newly-spawned shells reflect the live preference.
    /// Defaults to dark; `AppCoordinator` overrides this with a real
    /// settings-backed closure during construction.
    private var themeProvider: @MainActor () -> TerminalTheme = { .defaultDark }

    public init(tmuxPath: String = "/opt/homebrew/bin/tmux", socketPath: String? = nil) {
        commandConfiguration.withLock { $0 = (tmuxPath, socketPath) }
    }

    /// Wire up the source of truth for the mirror theme. The closure is
    /// invoked each time a new tmux session is created, so theme changes
    /// the user makes in Settings take effect for the next-spawned shell
    /// without needing to restart the app.
    public func setThemeProvider(_ provider: @escaping @MainActor () -> TerminalTheme) {
        themeProvider = provider
    }

    /// Updates the tmux configuration
    public func configure(tmuxPath: String, socketPath: String?) {
        commandConfiguration.withLock { $0 = (tmuxPath, socketPath?.isEmpty == true ? nil : socketPath) }
        hasCompletedInitialRefresh = false
        hasAuthoritativePaneSnapshot = false
        lastRefreshStartedAt = nil
        cachedAgentProcessSnapshot = nil
        agentProcessSnapshotTask?.cancel()
        agentProcessSnapshotTask = nil
        agentProcessSnapshotGeneration &+= 1
    }

    /// Sets a handler to be called when the pane list changes.
    /// This is useful for pushing updates to remote clients (e.g., iOS).
    public func setPanesChangedHandler(_ handler: @escaping @Sendable () async -> Void) {
        onPanesChanged = handler
    }

    /// Whether the tmux server socket file is missing from disk.
    /// When the last session is closed, tmux removes the socket. A missing socket
    /// definitively means no server is running, disambiguating connection errors
    /// from transient failures (where the socket still exists).
    private var isServerSocketMissing: Bool {
        let path: String
        if let socket = socketPath {
            path = socket
        } else {
            // tmux default: $TMUX_TMPDIR/tmux-<uid>/default or /tmp/tmux-<uid>/default
            let tmpDir = ProcessInfo.processInfo.environment["TMUX_TMPDIR"] ?? "/tmp"
            path = "\(tmpDir)/tmux-\(getuid())/default"
        }
        return !FileManager.default.fileExists(atPath: path)
    }

    package func confirmedNoServer(_ result: ProcessResult) -> Bool {
        !result.isSuccess && (isNoServerError(result.stderrString) || (isConnectionError(result.stderrString) && isServerSocketMissing))
    }

    // MARK: - tmux Commands

    /// Refreshes the list of available panes across all sessions.
    ///
    /// Internally delegates the "what state is tmux in?" decision to
    /// `queryRefreshOutcome`, which folds every observable signal (process
    /// errors, stderr classification, socket presence, list-sessions
    /// confirmation) into one of three outcomes: assign new panes, clear
    /// stored state, or preserve current state. This function only chooses
    /// what to write — and writes `panes` exactly once — so observers never
    /// see an intermediate empty-list value mid-refresh.
    /// - Returns: The refreshed list of panes.
    @discardableResult
    public func refreshPanes() async -> [PaneInfo] {
        guard !refreshInFlight else { return panes }

        refreshInFlight = true
        let reportsInitialLoading = !hasCompletedInitialRefresh
        if reportsInitialLoading {
            isRefreshing = true
        }
        let oldPanes = panes
        let oldLayoutPanes = layoutPanes
        let hadAuthoritativeSnapshot = hasAuthoritativePaneSnapshot
        let questionIDsAtRefreshStart = codexQuestionIDs
        let refreshStartedAt = ContinuousClock.now

        defer {
            refreshInFlight = false
            let waiters = paneRefreshWaiters
            paneRefreshWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            hasCompletedInitialRefresh = true
            if reportsInitialLoading {
                isRefreshing = false
            }

            // The first confirmed empty catalog must reach Viewers too.
            let structureChanged = Set(panes) != Set(oldPanes) || layoutPanes != oldLayoutPanes || hasAuthoritativePaneSnapshot != hadAuthoritativeSnapshot
            if structureChanged, let handler = onPanesChanged {
                Task {
                    await handler()
                }
            }
        }

        guard FileManager.default.isExecutableFile(atPath: tmuxPath) else {
            hasAuthoritativePaneSnapshot = false
            if lastError != nil {
                lastError = nil
            }
            if !oldPanes.isEmpty {
                logger.warning("tmux refresh: clearing panes", metadata: [
                    "reason": "tmux binary not found at \(tmuxPath)",
                    "oldPaneCount": "\(oldPanes.count)",
                ])
            }
            layoutPanes = []
            lastRefreshStartedAt = refreshStartedAt
            publishPanesIfChanged([], questionIDsAtRefreshStart: questionIDsAtRefreshStart)
            return panes
        }

        // Get sessions with attached clients to prefer them during deduplication
        let attachedSessions = await getAttachedSessionNames()
        if attachedSessionNames != attachedSessions {
            attachedSessionNames = attachedSessions
        }

        switch await queryRefreshOutcome(attachedSessions: attachedSessions) {
        case let .assign(newPanes, routes):
            hasAuthoritativePaneSnapshot = true
            lastRefreshStartedAt = refreshStartedAt
            if lastError != nil {
                lastError = nil
            }
            if Set(layoutPanes) != Set(routes) {
                layoutPanes = routes
            }
            publishPanesIfChanged(newPanes, questionIDsAtRefreshStart: questionIDsAtRefreshStart)
            // When the override is active, type `export VISUAL=…` into any new
            // shell pane (issue #591 §5). Fired detached so it never blocks the
            // refresh; the per-pane dedup set keeps it idempotent.
            if overrideVisualInShellPanes {
                Task { await injectOverrideIntoEligibleShellPanes() }
            }
        case let .empty(reason):
            hasAuthoritativePaneSnapshot = true
            lastRefreshStartedAt = refreshStartedAt
            if lastError != nil {
                lastError = nil
            }
            if !oldPanes.isEmpty {
                logger.warning("tmux refresh: clearing panes", metadata: [
                    "reason": "\(reason)",
                    "oldPaneCount": "\(oldPanes.count)",
                ])
            }
            layoutPanes = []
            publishPanesIfChanged([], questionIDsAtRefreshStart: questionIDsAtRefreshStart)
        case let .keep(reason, err):
            if !oldPanes.isEmpty {
                logger.warning("tmux refresh: keeping old panes", metadata: [
                    "reason": "\(reason)",
                    "oldPaneCount": "\(oldPanes.count)",
                ])
            }
            if lastError != err {
                lastError = err
            }
            // panes intentionally untouched — observers see no change
        }

        return panes
    }

    /// A refresh which began before the move may still publish the old routes.
    @discardableResult
    package func refreshAfterTabMove() async -> [PaneInfo] {
        while refreshInFlight {
            await withCheckedContinuation { paneRefreshWaiters.append($0) }
        }
        return await refreshPanes()
    }

    /// Placement needs all session routes from a successful read, not the UI's
    /// cached and physically deduplicated presentation.
    package func readWorkspacePanes() async throws -> [PaneInfo] {
        while refreshInFlight {
            await withCheckedContinuation { paneRefreshWaiters.append($0) }
        }
        try Task.checkCancellation()
        guard FileManager.default.isExecutableFile(atPath: tmuxPath) else { throw TmuxError.commandFailed(message: "The tmux executable is unavailable.") }
        switch await queryRefreshOutcome(attachedSessions: []) {
        case let .assign(_, routes):
            guard routes.allSatisfy({ $0.workspaceIdentity != nil }) else { throw TmuxError.commandFailed(message: "Terminal identities could not be confirmed. Retry grouping.") }
            return routes
        case .empty: return []
        case let .keep(reason, error):
            throw TmuxError.commandFailed(message: error ?? reason)
        }
    }

    /// Observation emits on assignment, not semantic change. tmux output order
    /// is not UI state, so compare as sets and preserve the current ordering when
    /// the snapshot contains the same pane metadata.
    private func publishPanesIfChanged(_ newPanes: [PaneInfo], questionIDsAtRefreshStart: [String: String]) {
        // Hooks can arrive while tmux is awaited. An older snapshot cannot
        // discard a newer question or its already-handled count.
        let newerQuestionPaneIDs = codexQuestionIDs.compactMap { paneID, questionID in
            questionIDsAtRefreshStart[paneID] != questionID ? paneID : nil
        }
        let retainedPaneIDs = Set(newPanes.map(\.paneId)).union(newerQuestionPaneIDs)
        codexQuestionStates = codexQuestionStates.filter { retainedPaneIDs.contains($0.key) }
        codexQuestionIDs = codexQuestionIDs.filter { retainedPaneIDs.contains($0.key) }
        restartedAgentSessions = restartedAgentSessions.filter { retainedPaneIDs.contains($0.key) }
        // Even an unchanged snapshot can now confirm closure of a pane whose
        // question was protected during the preceding refresh.
        guard Set(panes) != Set(newPanes) else { return }
        panes = newPanes
    }

    public nonisolated static let manualTitleOptionKey = "@ctrlx-manual-title"
    public nonisolated static let autoTitleOptionKey = "@ctrlx-auto-title"

    package static var paneListFormat: String {
        // Keep live routing and UI parsing on the same field contract.
        let sep = String(PaneInfo.fieldSeparator)
        return "#{pane_id}\(sep)#{session_name}\(sep)#{window_index}\(sep)#{pane_index}\(sep)#{pane_current_command}\(sep)\(WorkspaceTmuxRecovery.paneDirectoryFormat)\(sep)#{pane_width}\(sep)#{pane_height}\(sep)#{pane_active}\(sep)#{pane_title}\(sep)#{window_layout}\(sep)#{window_name}\(sep)#{window_active}\(sep)#{\(Self.colorOptionKey)}\(sep)#{\(Self.emojiOptionKey)}\(sep)#{\(Self.descriptionOptionKey)}\(sep)#{window_id}\(sep)#{pid}:#{start_time}\(sep)#{\(WorkspaceTmuxRecovery.sessionKey)}\(sep)#{\(WorkspaceTmuxRecovery.windowKey)}\(sep)#{\(WorkspaceTmuxRecovery.paneKey)}\(sep)#{session_id}\(sep)#{\(WorkspaceTmuxRecovery.orbieHostKey)}\(sep)#{\(Self.pinnedOptionKey)}\(sep)#{\(Self.manualTitleOptionKey)}\(sep)#{\(Self.autoTitleOptionKey)}\(sep)#{\(HostDirectoryPath.sessionOptionName)}"
    }

    /// Queries tmux and folds every signal into a single `RefreshOutcome`.
    ///
    /// Decision flow:
    /// 1. Run `list-panes -a`. If it parses to a non-empty list → `.assign`.
    /// 2. Process-level throw or non-success exit:
    ///    - `isNoServerError` stderr → `.empty` (tmux explicitly says so).
    ///    - `isConnectionError` stderr + socket missing → `.empty`.
    ///    - Process throw + socket missing → `.empty`.
    ///    - Anything else → `.keep` (transient — preserve panes).
    /// 3. Success but parsed empty → ask tmux directly via `list-sessions`:
    ///    - Success + zero rows → `.empty` (server confirms no sessions).
    ///    - Anything else → `.keep` (tmux glitched on list-panes; sessions
    ///      always have at least one pane, so non-empty list-sessions means
    ///      list-panes lied).
    private func queryRefreshOutcome(attachedSessions: Set<String>, assignIdentities: Bool = true) async -> RefreshOutcome {
        // Fields are joined with ASCII Unit Separator (U+001F) — see
        // `PaneInfo.fieldSeparator`. Using `|` here used to break parsing as
        // soon as `pane_title` contained a `|` (Codex CLI does this when it
        // surfaces "Action Required | <session>" titles).
        let result: ProcessResult
        do {
            result = try await runTmuxCommand(["list-panes", "-a", "-F", Self.paneListFormat])
        } catch {
            if isServerSocketMissing {
                return .empty(reason: "list-panes threw + socket missing (\(error.localizedDescription))")
            }
            return .keep(
                reason: "list-panes threw + socket present (\(error.localizedDescription))",
                lastError: error.localizedDescription
            )
        }

        if !result.isSuccess {
            let stderr = result.stderrString
            if isNoServerError(stderr) {
                return .empty(reason: "list-panes: no-server (stderr=\(stderr) exit=\(result.exitCode))")
            }
            if isConnectionError(stderr) && isServerSocketMissing {
                return .empty(reason: "list-panes: connection error + socket missing (stderr=\(stderr))")
            }
            return .keep(
                reason: "list-panes failed (stderr=\(stderr) exit=\(result.exitCode))",
                lastError: stderr
            )
        }

        // Success — parse, sort by attached-first, deduplicate by pane id.
        let lines = result.stdoutString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n")
            .map(String.init)
        // Drop the detached `$VISUAL`-conflict probe session (issue #591 §1) so
        // it never appears in the sidebar / iOS session lists. It's short-lived
        // (created, queried, killed within ~10s) but a concurrent refresh could
        // otherwise surface it.
        let parsed = lines
            .compactMap { PaneInfo(fromTmuxOutput: $0) }
            .filter { !$0.sessionName.hasPrefix(EditorOverride.probeSessionPrefix) }
        if assignIdentities {
            do {
                if try await assignWorkspaceIdentities(parsed) {
                    // Publish the metadata actually stored by tmux, including
                    // UUIDs a concurrent recovery capture may have assigned.
                    return await queryRefreshOutcome(attachedSessions: attachedSessions, assignIdentities: false)
                }
            } catch {
                return .keep(reason: "Cannot assign terminal identities", lastError: error.localizedDescription)
            }
        }
        let sorted = parsed.sorted { pane1, pane2 in
            let pane1Attached = attachedSessions.contains(pane1.sessionName)
            let pane2Attached = attachedSessions.contains(pane2.sessionName)
            if pane1Attached != pane2Attached {
                return pane1Attached
            }
            return false
        }
        var seen = Set<String>()
        let deduped = sorted.filter { pane in
            if seen.contains(pane.paneId) {
                return false
            }
            seen.insert(pane.paneId)
            return true
        }

        if !deduped.isEmpty {
            return .assign(deduped, layoutPanes: parsed)
        }

        // list-panes returned success with empty/unparseable stdout. Confirm
        // against list-sessions — every session has at least one pane, so
        // sessions-exist + zero panes is definitionally a tmux glitch.
        let sessionCheck = try? await runTmuxCommand(["list-sessions", "-F", "#{session_id}"])
        let sessionLines = sessionCheck?.stdoutString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n") ?? []
        let listSessionsSucceeded = sessionCheck?.isSuccess == true

        if listSessionsSucceeded && sessionLines.isEmpty {
            return .empty(reason: "list-panes empty + list-sessions confirms no sessions (rawLines=\(lines.count) parsed=\(parsed.count))")
        }
        // Use `.debugDescription` so any ANSI/control bytes in the glitched
        // stdout are escaped (e.g. `\u{1B}`) instead of leaking into the
        // structured log line raw.
        let stdoutPrefix = String(result.stdoutString.prefix(200)).debugDescription
        return .keep(
            reason: "list-panes empty + list-sessions inconclusive (sessionCount=\(sessionLines.count) sessionsSucceeded=\(listSessionsSucceeded) rawLines=\(lines.count) parsed=\(parsed.count) stdoutPrefix=\(stdoutPrefix))",
            lastError: nil
        )
    }

    private func assignWorkspaceIdentities(_ panes: [PaneInfo]) async throws -> Bool {
        var assigned: Set<String> = []
        var assignments: [[String]] = []
        // Include linked sessions before deduplicating physical panes.
        for pane in panes where pane.workspaceIdentity == nil {
            guard let server = pane.tmuxServerID, let session = pane.tmuxSessionID, let window = pane.tmuxWindowId else { continue }
            for (target, scope, key) in [
                (session, [String](), WorkspaceTmuxRecovery.sessionKey),
                (window, ["-w"], WorkspaceTmuxRecovery.windowKey),
                (pane.paneId, ["-p"], WorkspaceTmuxRecovery.paneKey),
            ] where assigned.insert(target).inserted {
                assignments.append(WorkspaceTmuxRecovery.identityAssignment(serverID: server, target: target, scope: scope, key: key))
            }
        }
        guard !assignments.isEmpty else { return false }
        for batch in WorkspaceTmuxRecovery.identityAssignmentBatches(assignments) {
            try Task.checkCancellation()
            let result = try await runTmuxCommand(batch)
            guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
        }
        return true
    }

    /// Captures workspace metadata and stable identities for all requested panes in
    /// one `list-panes -a` subprocess instead of N serial `display-message` calls.
    /// Malformed lines from unrelated panes are skipped; any missing or malformed
    /// target pane is absent from the returned map so callers preserve verified
    /// `observedByPane` entries and retry safely.
    package func captureWorkspacePanes(
        targets: Set<String>,
        preferredSessionNames: [String: String] = [:]
    ) async throws -> [String: (info: PaneInfo, identity: WorkspacePaneIdentity)] {
        guard !targets.isEmpty else { return [:] }
        func readAll() async throws -> [String: [PaneInfo]] {
            let result = try await runTmuxCommand(["list-panes", "-a", "-F", Self.paneListFormat])
            guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
            let trimmed = result.stdoutString.trimmingCharacters(in: .newlines)
            guard !trimmed.isEmpty else { return [:] }
            var grouped: [String: [PaneInfo]] = [:]
            for rawLine in trimmed.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = String(rawLine)
                guard !line.isEmpty, let pane = PaneInfo(fromTmuxOutput: line) else { continue }
                grouped[pane.paneId, default: []].append(pane)
            }
            return grouped
        }

        func pickPane(for paneID: String, in grouped: [String: [PaneInfo]]) -> PaneInfo? {
            guard let candidates = grouped[paneID], !candidates.isEmpty else { return nil }
            if let preferred = preferredSessionNames[paneID], let match = candidates.first(where: { $0.sessionName == preferred }) {
                return match
            }
            return candidates.first
        }

        let initial = try await readAll()
        var selected: [String: PaneInfo] = [:]
        var missingIdentities: [PaneInfo] = []
        for target in targets {
            guard let pane = pickPane(for: target, in: initial) else { continue }
            selected[target] = pane
            if pane.workspaceIdentity == nil {
                missingIdentities.append(pane)
            }
        }
        if !missingIdentities.isEmpty {
            _ = try await assignWorkspaceIdentities(missingIdentities)
            let refreshed = try await readAll()
            for original in missingIdentities {
                guard
                    let current = pickPane(for: original.paneId, in: refreshed),
                    current.tmuxServerID == original.tmuxServerID,
                    current.tmuxSessionID == original.tmuxSessionID,
                    current.tmuxWindowId == original.tmuxWindowId,
                    current.workspaceIdentity != nil else {
                    selected.removeValue(forKey: original.paneId)
                    continue
                }
                selected[original.paneId] = current
            }
        }
        var resolved: [String: (info: PaneInfo, identity: WorkspacePaneIdentity)] = [:]
        resolved.reserveCapacity(selected.count)
        for (paneID, pane) in selected {
            guard let identity = pane.workspaceIdentity else { continue }
            resolved[paneID] = (pane, identity)
        }
        return resolved
    }

    /// Single-pane targeted agent detection + workspace identity capture.
    /// Runs ONE targeted `display-message` query and an in-process process tree
    /// walk for that pane instead of a full-server `list-clients` + `list-panes -a`
    /// scan, returning `nil` if the targeted output cannot be parsed (e.g. legacy
    /// test stubs) so callers can fall back to the full scan path cleanly.
    package func detectSingleAgentPane(
        target: String,
        processNamesByPlugin: [String: [String]],
        expectedServerID: String? = nil
    ) async throws -> (detected: DetectedAgentPane, info: PaneInfo, identity: WorkspacePaneIdentity)? {
        guard !processNamesByPlugin.isEmpty else { return nil }
        var pluginByProcessName: [String: String] = [:]
        for (pluginID, names) in processNamesByPlugin.sorted(by: { $0.key < $1.key }) {
            for name in names where pluginByProcessName[name] == nil {
                pluginByProcessName[name] = pluginID
            }
        }
        guard !pluginByProcessName.isEmpty else { return nil }

        let sep = String(PaneInfo.fieldSeparator)
        let format = "\(Self.paneListFormat)\(sep)#{pane_pid}\(sep)#{pane_dead}"
        let result = try await runTmuxCommand(["display-message", "-p", "-t", target, format])
        guard result.isSuccess else {
            throw TmuxError.commandFailed(message: result.stderrString)
        }
        let line = result.stdoutString.trimmingCharacters(in: .newlines)
        let baseFieldCount = Self.paneListFormat.split(separator: PaneInfo.fieldSeparator, omittingEmptySubsequences: false).count
        let fields = line.split(separator: PaneInfo.fieldSeparator, omittingEmptySubsequences: false)
        guard fields.count == baseFieldCount + 2 else { return nil }
        let paneOutput = fields.prefix(baseFieldCount).joined(separator: sep)
        let panePID = String(fields[baseFieldCount])
        let isDead = fields[baseFieldCount + 1] == "1"
        guard !isDead, !panePID.isEmpty, let info = PaneInfo(fromTmuxOutput: paneOutput) else {
            throw TmuxError.invalidPane(target: target)
        }
        guard expectedServerID == nil || info.tmuxServerID == expectedServerID else {
            throw TmuxError.commandFailed(message: "The terminal changed while resolving the command. Try again.")
        }
        let resolvedInfo: PaneInfo
        let identity: WorkspacePaneIdentity
        if let existingIdentity = info.workspaceIdentity {
            resolvedInfo = info
            identity = existingIdentity
        } else {
            let captured = try await captureWorkspacePane(target: target, expectedServerID: expectedServerID)
            resolvedInfo = captured.info
            identity = captured.identity
        }
        guard let tree = try await processTree(panePIDs: [panePID]) else {
            throw TmuxError.commandFailed(message: "Could not inspect pane processes.")
        }
        let processIDs = [panePID] + tree.descendants(of: panePID)
        var matches: [String: String] = [:]
        for pid in processIDs {
            guard let name = tree.processName(for: pid) else { continue }
            if let pluginID = pluginByProcessName[name] {
                matches[pid] = pluginID
            }
        }
        let roots = tree.outermostProcesses(in: Set(matches.keys), from: panePID)
        guard let winner = roots.compactMap({ matches[$0] }).min() else {
            throw AgentRestartError("The Agent process exited or changed before Fork.")
        }
        let serverProcessID = ClosedPanePruneTarget.parseServerProcessID(resolvedInfo.tmuxServerID)
            ?? tree.tmuxServerProcessID(for: panePID)
        let detected = DetectedAgentPane(
            path: resolvedInfo.currentPath,
            pluginID: winner,
            processIDs: Set(roots.filter { matches[$0] == winner }),
            serverID: resolvedInfo.tmuxServerID,
            serverProcessID: serverProcessID
        )
        return (detected, resolvedInfo, identity)
    }

    /// Resolve a CLI operation once; subsequent awaits must retain this identity.
    package func captureWorkspacePane(target: String, expectedServerID: String? = nil) async throws -> (info: PaneInfo, identity: WorkspacePaneIdentity) {
        func read(_ target: String) async throws -> PaneInfo {
            let result = try await runTmuxCommand(["display-message", "-p", "-t", target, Self.paneListFormat])
            guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
            guard let pane = PaneInfo(fromTmuxOutput: result.stdoutString.trimmingCharacters(in: .newlines)) else {
                throw TmuxError.invalidPane(target: target)
            }
            return pane
        }
        let original = try await read(target)
        guard expectedServerID == nil || original.tmuxServerID == expectedServerID else {
            throw TmuxError.commandFailed(message: "The terminal changed while resolving the command. Try again.")
        }
        if let identity = original.workspaceIdentity {
            return (original, identity)
        }
        _ = try await assignWorkspaceIdentities([original])
        let current = try await read(original.paneId)
        guard
            current.tmuxServerID == original.tmuxServerID,
            current.tmuxSessionID == original.tmuxSessionID,
            current.tmuxWindowId == original.tmuxWindowId,
            let identity = current.workspaceIdentity
        else {
            throw TmuxError.commandFailed(message: "The terminal changed while resolving the command. Try again.")
        }
        return (current, identity)
    }

    /// Reads the live pane UUIDs currently belonging to `target` directly from tmux,
    /// bypassing `refreshInFlight` caching so overlapping refreshes never supply stale membership.
    package func liveWindowPaneIDs(
        target: String,
        expectedWindowID: UUID,
        expectedServerID: String?
    ) async throws -> Set<UUID> {
        let result = try await runTmuxCommand(["list-panes", "-t", target, "-F", Self.paneListFormat])
        guard result.isSuccess else {
            throw TmuxError.commandFailed(message: result.stderrString)
        }
        return Set(
            result.stdoutString
                .split(separator: "\n")
                .compactMap { PaneInfo(fromTmuxOutput: String($0))?.workspaceIdentity }
                .filter { identity in
                    identity.windowID == expectedWindowID
                        && (expectedServerID == nil || identity.serverID == expectedServerID)
                }
                .map(\.paneID)
        )
    }

    /// Detects tmux panes that have a running coding-agent process as a descendant.
    ///
    /// Metadata for an agent process detected in a pane.
    public struct DetectedAgentPane: Sendable {
        public let path: String
        /// Id of the plugin whose `process_names` matched (spec §6).
        public let pluginID: String
        /// Outermost matching processes; nested Agent helpers are not new sessions.
        public let processIDs: Set<String>
        /// Tmux server identity (`#{pid}:#{start_time}`) from the same snapshot, when available.
        public let serverID: String?
        /// Leading tmux server PID derived from `serverID` or `ps` ancestry, when available.
        public let serverProcessID: Int32?

        public init(
            path: String,
            pluginID: String,
            processIDs: Set<String>,
            serverID: String? = nil,
            serverProcessID: Int32? = nil
        ) {
            self.path = path
            self.pluginID = pluginID
            self.processIDs = processIDs
            self.serverID = serverID
            self.serverProcessID = serverProcessID ?? ClosedPanePruneTarget.parseServerProcessID(serverID)
        }

        public func matchesWorkspaceServer(_ workspace: WorkspacePaneIdentity?) -> Bool {
            TmuxService.matchesWorkspaceServer(workspace, serverID: serverID, serverProcessID: serverProcessID)
        }
    }

    /// Per-pane foreground liveness captured in the same tmux snapshot as
    /// process detection, used as positive evidence when retiring crashed
    /// hook-owned Agent sessions.
    public struct PaneProcessLiveness: Sendable, Equatable {
        public let shellPID: String
        public let foregroundCommand: String
        public let isDead: Bool
        public let serverID: String?
        public let serverProcessID: Int32?

        public init(
            shellPID: String,
            foregroundCommand: String,
            isDead: Bool,
            serverID: String? = nil,
            serverProcessID: Int32? = nil
        ) {
            self.shellPID = shellPID
            self.foregroundCommand = foregroundCommand
            self.isDead = isDead
            self.serverID = serverID
            self.serverProcessID = serverProcessID ?? ClosedPanePruneTarget.parseServerProcessID(serverID)
        }

        public func matchesWorkspaceServer(_ workspace: WorkspacePaneIdentity?) -> Bool {
            TmuxService.matchesWorkspaceServer(workspace, serverID: serverID, serverProcessID: serverProcessID)
        }
    }

    /// Verifies that a process-scan observation belongs to the same tmux server
    /// generation as `workspace`. Absent server identity preserves compatibility
    /// with tests or minimal fixtures that omit tmux server fields.
    package nonisolated static func matchesWorkspaceServer(
        _ workspace: WorkspacePaneIdentity?,
        serverID: String?,
        serverProcessID: Int32?
    ) -> Bool {
        guard let workspace else { return true }
        if let serverID, !serverID.isEmpty {
            return serverID == workspace.serverID
        }
        if
            let serverProcessID,
            let workspaceServerPID = ClosedPanePruneTarget.parseServerProcessID(workspace.serverID) {
            return serverProcessID == workspaceServerPID
        }
        return true
    }

    public struct AgentProcessScanResult: Sendable {
        public let detected: [String: DetectedAgentPane]
        public let paneLiveness: [String: PaneProcessLiveness]
        public let capturedAt: ContinuousClock.Instant
    }

    private struct AgentProcessSnapshot: Sendable {
        package let capturedAt: ContinuousClock.Instant
        package let paneInfo: [String: (pid: String, command: String?, isDead: Bool, serverID: String?, path: String)]
        package let processTree: ProcessTree?
    }

    private static let agentProcessSnapshotLifetime = Duration.seconds(1)

    /// Gets each pane's shell PID and current path via tmux, then walks the process tree
    /// from `ps` output to find any descendant process whose name is one of an enabled
    /// plugin's manifest `process_names`. This handles cases where the agent CLI is
    /// launched through shell wrappers or scripts (not a direct child of the pane shell).
    ///
    /// - Parameter processNamesByPlugin: Map of pluginID → its manifest
    ///   `process_names` (from `PluginRegistry.processNamesByPlugin`). Pane
    ///   detection is purely manifest-driven and agent-blind (spec §6).
    /// - Returns: A mapping of pane ID (e.g., `%0`) to the detected plugin and the
    ///   pane's current working directory.
    public func detectAgentPanes(
        processNamesByPlugin: [String: [String]]
    ) async -> [String: DetectedAgentPane] {
        await detectAgentPanesIfAvailable(processNamesByPlugin: processNamesByPlugin) ?? [:]
    }

    /// Reliable variant used by periodic reconciliation. `nil` means tmux or
    /// `ps` could not produce a trustworthy snapshot, which must not be treated
    /// as proof that every previously detected agent exited.
    package func detectAgentPanesIfAvailable(
        processNamesByPlugin: [String: [String]],
        refreshSnapshot: Bool = false,
        onlyPaneID: String? = nil
    ) async -> [String: DetectedAgentPane]? {
        await detectAgentProcessScanIfAvailable(
            processNamesByPlugin: processNamesByPlugin,
            refreshSnapshot: refreshSnapshot,
            onlyPaneID: onlyPaneID
        )?.detected
    }

    package func detectAgentProcessScanIfAvailable(
        processNamesByPlugin: [String: [String]],
        refreshSnapshot: Bool = false,
        onlyPaneID: String? = nil
    ) async -> AgentProcessScanResult? {
        guard !processNamesByPlugin.isEmpty else {
            return AgentProcessScanResult(detected: [:], paneLiveness: [:], capturedAt: .now)
        }

        // Invert to processName → pluginID for O(1) lookup while walking the tree.
        // When two plugins claim the same process name, the lexicographically
        // smaller pluginID wins so detection is deterministic.
        var pluginByProcessName: [String: String] = [:]
        for (pluginID, names) in processNamesByPlugin.sorted(by: { $0.key < $1.key }) {
            for name in names where pluginByProcessName[name] == nil {
                pluginByProcessName[name] = pluginID
            }
        }
        guard !pluginByProcessName.isEmpty else {
            return AgentProcessScanResult(detected: [:], paneLiveness: [:], capturedAt: .now)
        }

        do {
            let generation = agentProcessSnapshotGeneration
            let captured = try await (refreshSnapshot ? captureAgentProcessSnapshot() : agentProcessSnapshot())
            guard
                generation == agentProcessSnapshotGeneration, !Task.isCancelled,
                let snapshot = cacheLatestAgentProcessSnapshot(captured)
            else { return nil }
            let paneInfo = snapshot.paneInfo
            guard !paneInfo.isEmpty else {
                return AgentProcessScanResult(detected: [:], paneLiveness: [:], capturedAt: snapshot.capturedAt)
            }
            guard let tree = snapshot.processTree else { return nil }

            // Find outermost Agents across all plugins before choosing a plugin.
            // A tool's CLI probe must not replace the Agent which launched it.
            // Independent peers retain deterministic plugin attribution.
            var detected: [String: DetectedAgentPane] = [:]
            var paneLiveness: [String: PaneProcessLiveness] = [:]
            // Scope the tree walk, never the shared snapshot used by reconciliation.
            for (paneId, info) in paneInfo where onlyPaneID == nil || onlyPaneID == paneId {
                let serverProcessID = ClosedPanePruneTarget.parseServerProcessID(info.serverID)
                    ?? tree.tmuxServerProcessID(for: info.pid)
                if let command = info.command {
                    paneLiveness[paneId] = PaneProcessLiveness(
                        shellPID: info.pid,
                        foregroundCommand: command,
                        isDead: info.isDead,
                        serverID: info.serverID,
                        serverProcessID: serverProcessID
                    )
                }
                // An `exec codex resume` can replace the pane shell itself.
                let processIDs = [info.pid] + tree.descendants(of: info.pid)
                var matches: [String: String] = [:]
                for pid in processIDs {
                    guard let name = tree.processName(for: pid) else { continue }
                    if let pluginID = pluginByProcessName[name] {
                        matches[pid] = pluginID
                    }
                }
                let roots = tree.outermostProcesses(in: Set(matches.keys), from: info.pid)
                if let winner = roots.compactMap({ matches[$0] }).min() {
                    detected[paneId] = DetectedAgentPane(
                        path: info.path,
                        pluginID: winner,
                        processIDs: Set(roots.filter { matches[$0] == winner }),
                        serverID: info.serverID,
                        serverProcessID: serverProcessID
                    )
                }
            }

            return AgentProcessScanResult(
                detected: detected,
                paneLiveness: paneLiveness,
                capturedAt: snapshot.capturedAt
            )
        } catch is CancellationError {
            return nil
        } catch {
            logger.warning("detectAgentPanes failed: \(error)")
            return nil
        }
    }

    private func agentProcessSnapshot() async throws -> AgentProcessSnapshot? {
        if
            let cachedAgentProcessSnapshot,
            ContinuousClock.now - cachedAgentProcessSnapshot.capturedAt < Self.agentProcessSnapshotLifetime {
            return cachedAgentProcessSnapshot
        }
        if let agentProcessSnapshotTask {
            let generation = agentProcessSnapshotGeneration
            let snapshot = try await agentProcessSnapshotTask.value
            guard generation == agentProcessSnapshotGeneration else { throw CancellationError() }
            return cacheLatestAgentProcessSnapshot(snapshot)
        }

        let generation = agentProcessSnapshotGeneration
        let task = Task { @MainActor [weak self] () throws -> AgentProcessSnapshot? in
            try await self?.captureAgentProcessSnapshot()
        }
        agentProcessSnapshotTask = task
        do {
            let snapshot = try await task.value
            guard agentProcessSnapshotGeneration == generation else {
                throw CancellationError()
            }
            agentProcessSnapshotTask = nil
            return cacheLatestAgentProcessSnapshot(snapshot)
        } catch {
            if agentProcessSnapshotGeneration == generation {
                agentProcessSnapshotTask = nil
            }
            throw error
        }
    }

    /// Returns the most recently observed shell PIDs for the specified pane IDs,
    /// used by `CLICallerAuthorizer` to reject privilege escalation from inside
    /// managed Agent panes without spawning a blocking subprocess.
    package func cachedAgentPaneShellPIDs(for paneIDs: Set<String>) -> Set<Int32>? {
        guard !paneIDs.isEmpty, let snapshot = cachedAgentProcessSnapshot else { return nil }
        var result: Set<Int32> = []
        for paneID in paneIDs {
            if let pidString = snapshot.paneInfo[paneID]?.pid, let pid = Int32(pidString) {
                result.insert(pid)
            }
        }
        return result
    }

    private func cacheLatestAgentProcessSnapshot(_ snapshot: AgentProcessSnapshot?) -> AgentProcessSnapshot? {
        guard let snapshot else { return nil }
        // A slow background scan must not replace a newer on-demand result.
        if let cachedAgentProcessSnapshot, cachedAgentProcessSnapshot.capturedAt > snapshot.capturedAt {
            return cachedAgentProcessSnapshot
        }
        cachedAgentProcessSnapshot = snapshot
        return snapshot
    }

    private func captureAgentProcessSnapshot() async throws -> AgentProcessSnapshot? {
        let capturedAt = ContinuousClock.now
        // Get pane IDs, shell PIDs, tmux server identity, and current paths in
        // one tmux call. Joined with U+001F so a `|` in a path cannot shift fields.
        let sep = String(PaneInfo.fieldSeparator)
        let format = [
            "#{pane_id}",
            "#{pane_pid}",
            "#{pane_current_command}",
            "#{pane_dead}",
            "#{pid}:#{start_time}",
            "#{pane_current_path}",
        ].joined(separator: sep)
        let result = try await runTmuxCommand([
            "list-panes", "-a", "-F", format,
        ])
        guard result.isSuccess else { return nil }

        var paneInfo: [String: (pid: String, command: String?, isDead: Bool, serverID: String?, path: String)] = [:]
        for line in result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n") {
            let parts = line.split(separator: PaneInfo.fieldSeparator, maxSplits: 5, omittingEmptySubsequences: false)
            if parts.count == 6 {
                let serverID = String(parts[4])
                paneInfo[String(parts[0])] = (
                    pid: String(parts[1]),
                    command: String(parts[2]),
                    isDead: parts[3] == "1",
                    serverID: serverID.isEmpty ? nil : serverID,
                    path: String(parts[5])
                )
            } else if parts.count == 5 {
                paneInfo[String(parts[0])] = (
                    pid: String(parts[1]),
                    command: String(parts[2]),
                    isDead: parts[3] == "1",
                    serverID: nil,
                    path: String(parts[4])
                )
            } else if parts.count == 3 {
                paneInfo[String(parts[0])] = (
                    pid: String(parts[1]),
                    command: nil,
                    isDead: false,
                    serverID: nil,
                    path: String(parts[2])
                )
            }
        }

        let tree = paneInfo.isEmpty ? nil : try await processTree(panePIDs: Set(paneInfo.values.map(\.pid)))
        guard paneInfo.isEmpty || tree != nil else { return nil }
        return AgentProcessSnapshot(
            capturedAt: capturedAt,
            paneInfo: paneInfo,
            processTree: tree
        )
    }

    package func browserSourcePane(sessionName: String, paneID: String) async throws -> PaneInfo {
        let result = try await runTmuxCommand(["list-panes", "-a", "-F", Self.paneListFormat])
        guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
        let matches = result.stdoutString.split(separator: "\n")
            .compactMap { PaneInfo(fromTmuxOutput: String($0)) }
            .filter { $0.paneId == paneID }
        guard matches.count == 1, let pane = matches.first, pane.sessionName == sessionName else {
            throw TmuxError.commandFailed(message: "The source pane is missing, moved, or linked to multiple sessions.")
        }
        return pane
    }

    /// Resolve the actual calling Codex, not TMUX_PANE inherited by a child or
    /// the focused terminal. A fresh snapshot handles new/split/moved panes.
    package func agentBrowserPane(processID: Int32, ancestorPIDs: Set<Int32>? = nil) async throws -> PaneInfo {
        try await agentPaneRoute(processID: processID, ancestorPIDs: ancestorPIDs).pane
    }

    package func agentPaneRoute(processID: Int32, ancestorPIDs: Set<Int32>? = nil) async throws -> AgentPaneRoute {
        // UI refreshes coalesce and deduplicate linked panes. Neither behavior
        // is valid for routing authority: an in-flight refresh can return stale
        // (initially empty) state, and deduplication hides ambiguous sessions.
        // Read routing fields together. Titles and annotations can contain
        // newlines and must not become records in this authority snapshot.
        let sep = String(PaneInfo.fieldSeparator)
        let format = [
            "#{pane_pid}", "#{pane_id}", "#{session_name}", "#{window_index}", "#{pane_index}",
            "#{pane_current_command}", WorkspaceTmuxRecovery.paneDirectoryFormat, "#{pane_width}", "#{pane_height}",
            "#{pane_active}", "#{window_id}", "#{pid}:#{start_time}",
            "#{\(WorkspaceTmuxRecovery.sessionKey)}", "#{\(WorkspaceTmuxRecovery.windowKey)}", "#{\(WorkspaceTmuxRecovery.paneKey)}",
            "#{pane_dead}",
        ].joined(separator: sep)
        let result = try await runTmuxCommand([
            "list-panes", "-a", "-F", format,
        ])
        guard result.isSuccess else {
            throw TmuxError.commandFailed(message: result.stderrString)
        }
        var current: [(pane: PaneInfo, shellPID: Int32?)] = []
        for line in result.stdoutString.split(separator: "\n") {
            let fields = line.split(separator: PaneInfo.fieldSeparator, omittingEmptySubsequences: false)
            let isDead = fields.last == "1"
            let shellPID = Int32(fields.first ?? "")
            guard
                fields.count == 16, isDead || (fields[15] == "0" && shellPID != nil),
                let windowIndex = Int(fields[3]), let paneIndex = Int(fields[4]),
                let width = Int(fields[7]), let height = Int(fields[8]) else {
                throw TmuxError.commandFailed(message: "Invalid pane metadata while locating Agent Browser source.")
            }
            let session = String(fields[2])
            let identity: WorkspacePaneIdentity?
            if
                let sessionID = UUID(uuidString: String(fields[12])),
                let windowID = UUID(uuidString: String(fields[13])), let paneID = UUID(uuidString: String(fields[14])) {
                identity = .init(serverID: String(fields[11]), sessionID: sessionID, windowID: windowID, paneID: paneID)
            } else {
                identity = nil
            }
            let pane = PaneInfo(
                paneId: String(fields[1]), target: "\(session):\(windowIndex).\(paneIndex)",
                sessionName: session, windowIndex: windowIndex,
                tmuxWindowId: fields[10].isEmpty ? nil : String(fields[10]), paneIndex: paneIndex,
                command: String(fields[5]), currentPath: String(fields[6]), width: width, height: height,
                isActive: fields[9] == "1", workspaceIdentity: identity
            )
            // Lifecycle consumers need stopped panes in the full snapshot, but
            // their missing (3.8) or stale (older tmux) PIDs cannot route callers.
            current.append((pane, isDead ? nil : shellPID))
        }
        let ids: Set<String>
        if let ancestorPIDs {
            guard ancestorPIDs.contains(processID) else { throw AgentBrowserRoutingError.processNotInPane }
            ids = Set(current.compactMap { info in
                guard let shellPID = info.shellPID, ancestorPIDs.contains(shellPID) else { return nil }
                return info.pane.paneId
            })
        } else {
            guard let tree = try await processTree() else {
                throw AgentBrowserRoutingError.processNotInPane
            }
            let pid = String(processID)
            ids = Set(current.compactMap { info in
                guard let shellPID = info.shellPID else { return nil }
                return shellPID == processID || tree.descendants(of: String(shellPID)).contains(pid) ? info.pane.paneId : nil
            })
        }
        let panes = current.map(\.pane)
        return try AgentPaneRoute(pane: AgentBrowserRouting.resolve(panes: panes, matchingPaneIDs: ids), panes: panes)
    }

    /// Gets the names of sessions that have real terminal clients attached (excludes control-mode clients used by this app)
    private func getAttachedSessionNames() async -> Set<String> {
        // Joined with U+001F so a `|` in a tmux session name can't shift
        // fields — see `PaneInfo.fieldSeparator`.
        let sep = String(PaneInfo.fieldSeparator)
        guard
            let result = try? await runTmuxCommand(["list-clients", "-F", "#{client_control_mode}\(sep)#{session_name}"]),
            result.isSuccess
        else {
            return []
        }

        // Filter out control-mode clients (created by this app for mirroring) — only real terminal clients constrain pane size
        let sessions = result.stdoutString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n")
            .compactMap { line -> String? in
                let parts = line.split(separator: PaneInfo.fieldSeparator, maxSplits: 1)
                guard parts.count == 2, parts[0] == "0" else { return nil }
                return String(parts[1])
            }

        return Set(sessions)
    }

    /// Validates that a pane target exists
    public func validatePane(_ target: String) async throws -> Bool {
        let result = try await runTmuxCommand([
            "display-message",
            "-t", target,
            "-p", "#{pane_id}",
        ])

        return result.isSuccess && !result.stdoutString.isEmpty
    }

    /// Resolves stable pane IDs without treating them as control-connection keys.
    package nonisolated func getPaneSessionName(_ paneId: String) async throws -> String {
        let result = try await runTmuxCommand([
            "display-message", "-t", paneId, "-p", "#{session_name}",
        ])
        let name = result.stdoutString.trimmingCharacters(in: .newlines)
        guard result.isSuccess, !name.isEmpty else {
            throw TmuxError.invalidPane(target: paneId)
        }
        return name
    }

    /// Gets the dimensions of a pane
    public nonisolated func getPaneDimensions(_ target: String) async throws -> (width: Int, height: Int) {
        let result = try await runTmuxCommand([
            "display-message",
            "-t", target,
            "-p", "#{pane_width} #{pane_height}",
        ])

        guard result.isSuccess else {
            throw TmuxError.invalidPane(target: target)
        }

        let parts = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard
            parts.count == 2,
            let width = Int(parts[0]),
            let height = Int(parts[1])
        else {
            throw TmuxError.invalidPane(target: target)
        }

        return (width, height)
    }

    /// The mouse tracking mode active in a tmux pane.
    public enum PaneMouseMode {
        case off
        case standard
        case button
        case any
    }

    /// Queries the mouse tracking mode of a tmux pane.
    public nonisolated func getPaneMouseMode(_ target: String) async throws -> PaneMouseMode {
        let result = try await runTmuxCommand([
            "display-message",
            "-t", target,
            "-p", "#{mouse_any_flag} #{mouse_button_flag} #{mouse_standard_flag}",
        ])

        guard result.isSuccess else {
            throw TmuxError.invalidPane(target: target)
        }

        let parts = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard parts.count == 3 else { return .off }

        if parts[0] == "1" {
            return .any
        }
        if parts[1] == "1" {
            return .button
        }
        if parts[2] == "1" {
            return .standard
        }
        return .off
    }

    /// Captures the current pane content with escape sequences
    /// - Parameters:
    ///   - target: The pane target
    ///   - scrollback: Whether to include scrollback history
    /// - Returns: The captured content as raw data with ANSI escape sequences
    public func capturePane(_ target: String, scrollback: Bool = true) async throws -> Data {
        var args = ["capture-pane", "-t", target, "-p", "-e"]

        if scrollback {
            args.append("-S")
            args.append("-") // From start of scrollback
        }

        let result = try await runTmuxCommand(args)

        guard result.isSuccess else {
            throw TmuxError.invalidPane(target: target)
        }

        return result.stdout
    }

    private nonisolated static let streamingScreenStateFormat = "#{cursor_x},#{cursor_y},#{cursor_flag},#{alternate_on},#{alternate_saved_x},#{alternate_saved_y}"

    /// Captures pane content with scrollback via subprocess.
    /// Kept for standalone capture tests and fallback scenarios. Streaming must
    /// use `capturePaneViaControlMode` so snapshots and live output are ordered.
    /// - Parameters:
    ///   - target: The pane target
    ///   - scrollbackLineLimit: Maximum retained history lines to capture
    /// - Returns: Terminal data that will populate both scrollback and visible area
    public func capturePaneWithScrollbackForStreaming(
        _ target: String,
        scrollbackLineLimit: Int = TerminalScrollbackPolicy.defaultLineLimit
    ) async throws -> Data {
        let (width, height) = try await getPaneDimensions(target)
        let scrollbackLines = TerminalScrollbackPolicy.normalizedLineLimit(scrollbackLineLimit)

        // `-N` preserves trailing spaces at each line's end (without `-J`'s
        // wrapped-line joining) on BOTH captures. Without it tmux trims trailing
        // cells — which makes a multi-row background band that *continues* (a
        // Codex composer box) indistinguishable from a single-row band followed
        // by blank rows, dropping the band's background on its continuation rows
        // when rebuilt. The visible area needed this for #578; the scrollback
        // capture gets it too (#580) so a band that has scrolled into history
        // keeps its background. `processCapturePaneForStreaming` then trims the
        // now-preserved *default*-bg trailing spaces back off plain scrollback
        // rows so static history can't reflow into permanent blank rows on a
        // narrower resize (#429 class).
        let scrollbackResult = if scrollbackLines > 0 {
            try await runTmuxCommand(
                ["capture-pane", "-t", target, "-p", "-e", "-N", "-S", "-\(scrollbackLines)", "-E", "-1"]
            )
        } else {
            ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        let savedScreenResult = try await runTmuxCommand(
            ["capture-pane", "-t", target, "-p", "-e", "-N", "-a", "-q"]
        )
        let visibleResult = try await runTmuxCommand(
            ["capture-pane", "-t", target, "-p", "-e", "-N"]
        )
        let cursorResult = try await runTmuxCommand(
            ["display-message", "-t", target, "-p", Self.streamingScreenStateFormat]
        )
        guard visibleResult.isSuccess, savedScreenResult.isSuccess, cursorResult.isSuccess else {
            throw TmuxError.invalidPane(target: target)
        }

        return processCapturePaneForStreaming(
            scrollbackOutput: scrollbackResult.isSuccess ? scrollbackResult.stdoutString : nil,
            visibleOutput: visibleResult.stdoutString,
            cursorOutput: cursorResult.stdoutString,
            width: width,
            height: height,
            savedScreenOutput: savedScreenResult.stdoutString
        )
    }

    package struct TerminalInteractionRoom: Equatable, Sendable {
        package let sessionName: String
        package let sessionID: UUID?
        package let orbieHostID: UUID?
        package let paneID: String?
        package let paneUUID: UUID?

        package init(
            sessionName: String,
            sessionID: UUID?,
            orbieHostID: UUID?,
            paneID: String? = nil,
            paneUUID: UUID? = nil
        ) {
            self.sessionName = sessionName
            self.sessionID = sessionID
            self.orbieHostID = orbieHostID
            self.paneID = paneID
            self.paneUUID = paneUUID
        }
    }

    package nonisolated func paneStreamTarget(_ paneID: String) async throws -> (sessionName: String, serverID: String, persistentPaneID: UUID?) {
        let format = "#{session_name}\u{1F}#{pid}:#{start_time}\u{1F}#{\(WorkspaceTmuxRecovery.paneKey)}"
        let result = try await runTmuxCommand(["display-message", "-p", "-t", paneID, format])
        let fields = result.stdoutString.trimmingCharacters(in: .newlines).components(separatedBy: "\u{1F}")
        guard result.isSuccess, fields.count == 3, !fields[0].isEmpty, !fields[1].isEmpty else {
            throw TmuxError.invalidPane(target: paneID)
        }
        return (fields[0], fields[1], UUID(uuidString: fields[2]))
    }

    /// Queries tmux directly for the room currently owning `target`, verifying
    /// `expectedWorkspacePane` atomically when present so interaction recency
    /// stays accurate even before `refreshPanes()` observes a `move-window`.
    package nonisolated func terminalInteractionRoom(
        target: String,
        expectedWorkspacePane: WorkspacePaneIdentity?,
        scope: WorkspaceTerminalInputGuard.Scope
    ) async -> TerminalInteractionRoom? {
        guard !target.isEmpty else { return nil }
        let format = "#{session_name}\u{1F}#{\(WorkspaceTmuxRecovery.sessionKey)}\u{1F}#{\(WorkspaceTmuxRecovery.orbieHostKey)}\u{1F}#{pane_id}\u{1F}#{\(WorkspaceTmuxRecovery.paneKey)}"
        guard
            let result = try? await runWorkspaceCommand(
                [["display-message", "-p", "-t", target, format]],
                target: target,
                identity: expectedWorkspacePane,
                scope: scope
            ) else {
            return nil
        }
        let fields = result.stdoutString
            .trimmingCharacters(in: .newlines)
            .components(separatedBy: "\u{1F}")
        guard fields.count >= 3, !fields[0].isEmpty else {
            return nil
        }
        let paneID = fields.count > 3 && !fields[3].isEmpty ? fields[3] : nil
        let paneUUID = fields.count > 4 ? UUID(uuidString: fields[4]) : nil
        return TerminalInteractionRoom(
            sessionName: fields[0],
            sessionID: UUID(uuidString: fields[1]),
            orbieHostID: UUID(uuidString: fields[2]),
            paneID: paneID,
            paneUUID: paneUUID
        )
    }

    /// Captures pane content for streaming using control mode commands.
    ///
    /// Unlike `capturePaneWithScrollbackForStreaming` (which uses subprocesses), this sends
    /// capture commands in one `sendCommandList()` transaction. History, screen and
    /// cursor describe the same tmux state; the last response is ordered against
    /// `%output` on the pane reader's owning session connection.
    ///
    /// - Parameters:
    ///   - paneId: The stable tmux pane id (e.g. `%3`)
    ///   - height: Known pane height (from previous query)
    ///   - controlClientManager: The manager to send commands through
    ///   - sessionName: The session name for the control client
    ///   - scrollbackLineLimit: Maximum retained history lines to capture
    /// - Returns: Terminal data for scrollback + visible area
    public nonisolated func capturePaneViaControlMode(
        paneId: String,
        width: Int,
        height: Int,
        controlClientManager: TmuxControlClientManager,
        sessionName: String,
        scrollbackLineLimit: Int = TerminalScrollbackPolicy.defaultLineLimit,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        expectedServerID: String? = nil,
        onSnapshotBoundary: (@TerminalIOActor @Sendable () -> Void)? = nil
    ) async throws -> Data {
        // Address the pane by its stable tmux pane ID rather than a
        // session:window.pane target string. With `renumber-windows on`,
        // window indices are reassigned synchronously when sibling windows
        // are killed, which invalidates a stale target captured before the
        // kill — leading to `%error` from `capture-pane` and a blank mirror
        // until the user navigates away and back.
        let scrollbackLines = TerminalScrollbackPolicy.normalizedLineLimit(scrollbackLineLimit)

        // `-N` preserves trailing spaces (see the matching note in
        // `capturePaneWithScrollbackForStreaming`) so multi-row background
        // bands survive the rebuild — on the scrollback capture too (#580), so
        // a band that scrolled into history keeps its background. Issue #578.
        var commands: [String] = []
        if scrollbackLines > 0 {
            commands.append("capture-pane -t '\(paneId)' -p -e -N -S -\(scrollbackLines) -E -1")
        }
        commands.append("capture-pane -t '\(paneId)' -p -e -N -a -q")
        commands.append("capture-pane -t '\(paneId)' -p -e -N")
        commands.append("display-message -t '\(paneId)' -p '\(Self.streamingScreenStateFormat)'")

        if expectedWorkspacePane != nil {
            commands.append("display-message -t '\(paneId)' -p '#{pid}:#{start_time}|#{\(WorkspaceTmuxRecovery.paneKey)}'")
        }

        // History, visible cells and cursor must be from ONE tmux event-loop
        // turn. Separate awaited commands can combine an old cursor/history
        // with a new screen, corrupting subsequent relative cursor movement.
        var responses = try await controlClientManager.sendCommandList(
            commands,
            sessionName: sessionName,
            expectedServerID: expectedServerID ?? expectedWorkspacePane?.serverID,
            onResponse: { response in
                guard !response.isError else { return }
                onSnapshotBoundary?()
            }
        )

        guard responses.count == commands.count, !responses.contains(where: \.isError) else {
            throw TmuxError.invalidPane(target: paneId)
        }

        if let expectedWorkspacePane {
            let actual = responses.removeLast().output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard actual == "\(expectedWorkspacePane.serverID)|\(expectedWorkspacePane.paneID.uuidString)" else {
                throw TmuxError.commandFailed(message: "The terminal changed before streaming began. Select the restored terminal and try again.")
            }
        }

        return processCapturePaneForStreaming(
            scrollbackOutput: scrollbackLines > 0 ? responses[0].output : nil,
            visibleOutput: responses[responses.count - 2].output,
            cursorOutput: responses[responses.count - 1].output,
            width: width,
            height: height,
            savedScreenOutput: responses[responses.count - 3].output
        )
    }

    /// Processes raw capture results into streaming terminal data.
    ///
    /// Shared processing logic used by both subprocess-based and control-mode-based
    /// capture paths. Scrollback lines have escape codes filtered to SGR only,
    /// while the visible area uses filtered ANSI codes with cursor positioning.
    /// Internal for testing.
    package nonisolated func processCapturePaneForStreaming(
        scrollbackOutput: String?,
        visibleOutput: String,
        cursorOutput: String,
        width: Int,
        height: Int,
        savedScreenOutput: String = ""
    ) -> Data {
        let fields = cursorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count == 6 else {
            return renderCapturedScreen(scrollbackOutput: scrollbackOutput, visibleOutput: visibleOutput, cursorOutput: cursorOutput, width: width, height: height)
        }

        // A late subscriber never saw the app enter its alternate screen.
        // Rebuild the saved normal screen first so the eventual exit restores it.
        let alternate = fields[3] == "1"
        var output = Data("\u{1b}[?1049l".utf8)
        if alternate {
            // Modes 47/1047 do not save a cursor; tmux reports UINT_MAX.
            // In that case retain the current cursor rather than rendering it
            // as a row/column in the saved normal screen.
            let savedX = Int(fields[4]).flatMap { (0..<max(0, width)).contains($0) ? $0 : nil }
            let savedY = Int(fields[5]).flatMap { (0..<max(0, height)).contains($0) ? $0 : nil }
            output.append(renderCapturedScreen(
                scrollbackOutput: scrollbackOutput, visibleOutput: savedScreenOutput,
                cursorOutput: "\(savedX.map(String.init) ?? String(fields[0])),\(savedY.map(String.init) ?? String(fields[1])),1", width: width, height: height
            ))
            output.append(Data("\u{1b}[?1049h".utf8))
        }
        output.append(renderCapturedScreen(
            scrollbackOutput: alternate ? nil : scrollbackOutput,
            visibleOutput: visibleOutput, cursorOutput: cursorOutput, width: width, height: height
        ))
        return output
    }

    private nonisolated func renderCapturedScreen(
        scrollbackOutput: String?, visibleOutput: String, cursorOutput: String,
        width: Int, height: Int
    ) -> Data {
        guard width > 0, height > 0 else { return Data() }
        // Parse cursor position and visibility flag
        // Format: "x,y,flag" where flag is 1 (visible) or 0 (hidden via DECTCEM)
        let cursorPos = cursorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        let cursorParts = cursorPos.split(separator: ",")
        let cursorX = min(max(Int(cursorParts.first ?? "0") ?? 0, 0), width - 1)
        let cursorY = min(max(cursorParts.count >= 2 ? (Int(cursorParts[1]) ?? 0) : 0, 0), height - 1)
        let cursorVisible = cursorParts.count >= 3 ? (Int(cursorParts[2]) ?? 1) != 0 : true

        var output = ""

        // Parse visible lines early — needed by both Part 1 (to exclude visible area
        // from scrollback) and Part 2 (to render the visible area).
        var visibleContent = visibleOutput
        if visibleContent.hasSuffix("\n") {
            visibleContent.removeLast()
        }
        let visibleLines = visibleContent
            .split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(height)
            .map(String.init)

        // Part 1: Output scrollback with filtered escape codes (keep only SGR/colors)
        // The scrollback capture (`-S -N -E -1`) contains only scrollback lines
        // (lines above the visible area). We output them here; they get pushed
        // into SwiftTerm's scrollback buffer when Part 2 writes the visible area.
        //
        // Scrollback is suppressed when the visible area is mostly empty —
        // that's the right-after-clear state where the scrollback is stale
        // pre-clear history that would pollute the mirror.
        let nonEmptyVisibleCount = visibleLines.count { line in
            !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let screenWasCleared = nonEmptyVisibleCount < max(1, height / 4)

        var hasScrollback = false
        if !screenWasCleared, let scrollbackContent = scrollbackOutput {
            var trimmed = scrollbackContent
            if trimmed.hasSuffix("\n") {
                trimmed.removeLast()
            }
            let scrollbackLinesList = trimmed.split(separator: "\n", omittingEmptySubsequences: false)

            // Once we have any scrollback at all, push it through. Earlier
            // versions skipped scrollback when its line count was below the
            // pane height, on the assumption that "real" scrollback is always
            // larger than one screen — but small genuine output (e.g.
            // `seq 1 100` in a 61-row mirror, ~39 history lines) was being
            // dropped. Match tmux's own scrollback behavior instead: anything
            // tmux retains, the mirror retains.
            if !scrollbackLinesList.isEmpty {
                hasScrollback = true
                // Carry the SGR state across scrollback rows exactly as Part 2
                // does for the visible area. With `-N` a multi-row background
                // band's continuation rows arrive as real trailing spaces but
                // bear the band's bg setter only on its first row, so the
                // carried state must be restored on each row or the band loses
                // its background in history (#580 — the scrollback analogue of
                // #578). `carriedSGRs` is local to this loop; Part 2 keeps its
                // own.
                var carriedSGRs: [String] = []
                for line in scrollbackLinesList {
                    // Strip any trailing CR (tmux may output \r\n line endings)
                    var lineStr = String(line)
                    if lineStr.hasSuffix("\r") {
                        lineStr.removeLast()
                    }
                    let filtered = filterToColorCodesOnly(lineStr)
                    // Drop the trailing spaces that carry the *default*
                    // background so a plain full-width row stays short: scrollback
                    // is static history and is never redrawn, so a preserved
                    // full-width default row would wrap into permanent blank
                    // continuation rows on a narrower resize (#429 class). A
                    // band's trailing spaces carry a non-default bg and are kept,
                    // so the band survives with its background. SGR sequences are
                    // never dropped, so the carry below is unaffected.
                    let drawn = trimTrailingDefaultBackgroundSpaces(filtered, carriedSGRs: carriedSGRs)
                    if countVisibleColumns(drawn) > 0 {
                        // Restore the carried state (default for a plain row, the
                        // band's bg for a continuation row), then draw the row's
                        // real content and any band spaces. A genuinely-blank row
                        // (`drawn` empty) skips the restore so a carried band bg
                        // can't bleed onto it — the #411 guard, same as Part 2.
                        output += carriedSGRs.joined()
                        output += drawn
                    }
                    // Use `filtered`, not `drawn` — SGR sequences are identical
                    // in both (trimming only removes trailing default-bg spaces),
                    // so the accumulated state matches either way.
                    accumulateSGRState(&carriedSGRs, from: filtered)
                    // BCE-clear the rest of the row. After a plain row the bg is
                    // default, so this writes a NULL tail (reflow-safe); after a
                    // band row `-N` already supplied the real cells to the edge,
                    // so it is a no-op. The `\e[0m` then resets before the newline
                    // so a band's bg can't bleed into the LF-push scroll (Part 2)
                    // — the carried state is re-applied on the next row.
                    output += "\u{1b}[K"
                    output += "\u{1b}[0m\r\n"
                }
            }
        }

        // Part 2: Render visible area from the top of the screen.

        // When scrollback was output (Part 1), push it into the terminal's
        // scrollback buffer using line feeds. Each LF at the bottom of the
        // screen triggers natural scrolling that moves the top visible line
        // into the scrollback buffer. We use `height - 1` LFs to push all
        // content rows without pushing the trailing blank line (from Part 1's
        // last \r\n) into scrollback.
        //
        // Note: SU (CSI n S) cannot be used here — SwiftTerm's cmdScrollUp
        // deletes lines via splice instead of pushing them to scrollback,
        // which destroys Part 1 content and creates a gap when scrolling up.
        if hasScrollback {
            // When height == 1, count is 0 — intentional no-op since a
            // single-row pane has no scrollback worth preserving.
            output += String(repeating: "\n", count: height - 1)
        }

        // Determine how many lines to output. We must output at least:
        // - cursorY + 1: so the cursor can be positioned on the correct row
        // - visibleLines.count: to render all captured visible content
        // - height (when scrollback exists): to fully cover the visible area,
        //   clearing any stale content from previous captures.
        let minForScrollback = hasScrollback ? height : 0
        let linesToOutput = max(cursorY + 1, visibleLines.count, minForScrollback)

        // Always position cursor at the top for Part 2. After the LF scroll
        // above (when scrollback exists), the visible area is clear and ready
        // for the visible content to be drawn from the top.
        output += "\u{1b}[H" // Cursor to home (row 1, col 1)

        // Output visible lines sequentially. Filter each line to keep only color
        // codes (remove cursor positioning that could interfere).
        //
        // Cross-line SGR state carry (issue #578):
        //
        //   `tmux capture-pane -e` emits an SGR setter only when an attribute
        //   *changes* and lets that state carry across line boundaries — it
        //   never re-emits the setter at the start of each row. A multi-row
        //   background band (e.g. a Codex composer box) therefore bears its
        //   `\e[48;5;…m` setter only on its *first* row; every continuation
        //   row carries the bg purely via that persisted state. With `-N` the
        //   continuation rows now arrive with their real (preserved) trailing
        //   spaces, but still no setter — so we must restore the carried SGR
        //   state at the start of each rendered row, or those rows render with
        //   the default (black) background.
        //
        //   We restore the carried state only on rows that actually render a
        //   cell (`visibleColumns > 0`). A genuinely blank row arrives empty
        //   from `-N` (its cells were never written, so tmux emits nothing for
        //   it); restoring a carried bg there and letting `\e[K` BCE-fill it
        //   would resurrect the #411 leak. `-N` makes this distinction
        //   reliable: a band's continuation row carries explicit spaces (it is
        //   non-empty), whereas a truly default row is captured empty.
        //
        //   Trailing cells: `\e[K` (EL) is BCE — it paints from the cursor to
        //   the right margin with the *current* bg. After a band's content it
        //   extends the band's bg to the edge; after a partial band tmux has
        //   already emitted `\e[49m`, so `\e[K` clears with the default bg;
        //   after ordinary content the bg is default and `\e[K` simply clears
        //   any stale cells from a previous rebuild. The `\e[0m` after it
        //   resets so the SGR can't leak into the next row's BCE. Because the
        //   real trailing spaces now come from `-N`, the old conditional
        //   padding (PR #353/#413, issue #429) is no longer needed and is
        //   gone — only genuine band rows carry full-width cells, so reflow
        //   no longer manufactures blank continuation rows for plain content.
        //
        //   The SGR-leak fix from #352 (resetting SGR before extractActiveSGR
        //   and skipping extraction on empty cursor lines) is unchanged and
        //   still prevents the underline-state leak into live-streamed data.
        var carriedSGRs: [String] = []
        for index in 0..<linesToOutput {
            if index < visibleLines.count {
                let filtered = filterToColorCodesOnly(visibleLines[index])
                if countVisibleColumns(filtered) > 0 {
                    // Restore the SGR state carried into this row (default for
                    // the first band row, the band's bg for continuation rows),
                    // then draw the row's real content and trailing spaces.
                    output += carriedSGRs.joined()
                    output += filtered
                }
                // Track state even for rows we don't render, so a band's bg
                // carries to its continuation rows exactly as tmux intends.
                accumulateSGRState(&carriedSGRs, from: filtered)
            }
            output += "\u{1b}[K" // BCE-clear trailing cells (extends the row's active bg band; default after a band's `\e[49m`)
            output += "\u{1b}[0m" // Reset before newline so SGR can't leak forward
            if index < linesToOutput - 1 {
                output += "\r\n"
            }
        }

        // Clear any remaining lines below the visible content
        // (in case terminal has more rows than visible lines). SGR was reset
        // after the final line above, so ED clears with default attributes.
        output += "\u{1b}[J"

        // Position cursor using relative movement from the last drawn line.
        // After drawing `linesToOutput` lines, the cursor is on the last line.
        // We need to move UP by (linesToOutput - 1 - cursorY) lines, then to
        // the correct column. Using relative movement instead of absolute
        // positioning ensures correctness even when the mirror terminal has
        // fewer rows than tmux — absolute \e[Y;XH would reference tmux row
        // numbers that don't exist in a smaller mirror.
        let effectiveCursorY = min(cursorY, linesToOutput - 1)
        let linesUp = linesToOutput - 1 - effectiveCursorY
        if linesUp > 0 {
            output += "\u{1b}[\(linesUp)A" // Move cursor up
        }
        output += "\u{1b}[\(cursorX + 1)G" // Move to column (absolute column positioning)

        // Reset SGR to a known default, then restore the active SGR state at
        // the cursor position so live-stream data inherits the correct colors.
        // The explicit reset is load-bearing: mid-capture rendering can leave
        // SwiftTerm in a non-default SGR state when tmux's `capture-pane -p`
        // emits a lone `\e[4m` (or similar set-code) on a row whose trailing
        // cells were trimmed. Without the reset, that state would persist past
        // the capture and bleed into live-streamed writes (issue #352).
        output += "\u{1b}[0m"
        let activeSGR = extractActiveSGR(from: visibleLines, cursorX: cursorX, cursorY: effectiveCursorY)
        if !activeSGR.isEmpty {
            output += activeSGR
        }

        // Apply cursor visibility state (DECTCEM). When the remote pane has hidden
        // the cursor (e.g., Claude Code, vim), emit ?25l so the mirror hides it too.
        if !cursorVisible {
            output += "\u{1b}[?25l"
        }

        return Data(output.utf8)
    }

    /// Counts visible (cursor-advancing) columns in a `filterToColorCodesOnly`
    /// result, skipping CSI/OSC escape sequences. Each grapheme is measured
    /// via `displayWidth(of:)` so wide characters (CJK, emoji) count as 2 and
    /// combining marks count as 0 — matching SwiftTerm's column accounting.
    ///
    /// Used by `processCapturePaneForStreaming` to tell a row that renders a
    /// cell (`> 0`) from a genuinely blank one: only the former gets the
    /// carried SGR state restored, so a multi-row background band's
    /// continuation rows keep their bg while truly default rows stay default.
    package nonisolated func countVisibleColumns(_ filtered: String) -> Int {
        var count = 0
        var i = filtered.startIndex
        while i < filtered.endIndex {
            let char = filtered[i]
            if char == "\u{1b}", filtered.index(after: i) < filtered.endIndex {
                let next = filtered.index(after: i)
                if filtered[next] == "[" {
                    // CSI: ESC [ ... <terminator @–~>
                    var end = filtered.index(after: next)
                    while end < filtered.endIndex {
                        let c = filtered[end]
                        if c >= "@" && c <= "~" {
                            i = filtered.index(after: end)
                            break
                        }
                        end = filtered.index(after: end)
                    }
                    if end >= filtered.endIndex {
                        i = filtered.endIndex
                    }
                } else if filtered[next] == "]" {
                    // OSC: ESC ] ... BEL or ESC \
                    var end = filtered.index(after: next)
                    while end < filtered.endIndex {
                        if filtered[end] == "\u{07}" {
                            i = filtered.index(after: end)
                            break
                        }
                        if filtered[end] == "\u{1b}" {
                            let after = filtered.index(after: end)
                            if after < filtered.endIndex, filtered[after] == "\\" {
                                i = filtered.index(after: after)
                                break
                            }
                        }
                        end = filtered.index(after: end)
                    }
                    if end >= filtered.endIndex {
                        i = filtered.endIndex
                    }
                } else {
                    // 2-byte non-CSI escape (rare here — filterToColorCodesOnly
                    // mostly strips these, but stay defensive)
                    i = filtered.index(after: next)
                }
            } else {
                count += Self.displayWidth(of: char)
                i = filtered.index(after: i)
            }
        }
        return count
    }

    /// Filters ANSI escape codes, keeping only SGR (color/style) codes.
    /// Removes cursor positioning, screen clearing, and other control sequences.
    ///
    /// Also translates DEC Special Graphics characters to their UTF-8 equivalents.
    /// `tmux capture-pane -e` uses SO (0x0E) / SI (0x0F) to wrap characters that
    /// were originally drawn using the DEC line drawing charset. Since the charset
    /// designation sequences (e.g. `ESC ) 0`) are stripped by this filter, we must
    /// convert those characters here — otherwise SwiftTerm would render them as
    /// plain ASCII (e.g. 'q' instead of '─').
    ///
    /// Internal for testing
    package nonisolated func filterToColorCodesOnly(_ input: String) -> String {
        var result = ""
        var i = input.startIndex
        // Resets per call — callers must invoke per-line (as processCapturePaneForStreaming does)
        var inACS = false // Tracking SO/SI (Alternate Character Set) state

        while i < input.endIndex {
            let char = input[i]

            if char == "\u{0e}" {
                // SO (Shift Out): activate G1 charset (DEC Special Graphics in capture-pane output)
                inACS = true
                i = input.index(after: i)
            } else if char == "\u{0f}" {
                // SI (Shift In): activate G0 charset (standard ASCII)
                inACS = false
                i = input.index(after: i)
            } else if char == "\u{1b}", input.index(after: i) < input.endIndex {
                let nextIndex = input.index(after: i)
                if input[nextIndex] == "[" {
                    // CSI sequence - find the end
                    var endIndex = input.index(after: nextIndex)
                    while endIndex < input.endIndex {
                        let csiChar = input[endIndex]
                        if csiChar >= "@" && csiChar <= "~" {
                            // Found terminating character
                            let sequence = String(input[i...endIndex])
                            // Keep only SGR sequences (ending with 'm')
                            if csiChar == "m" {
                                result += sequence
                            }
                            // Skip other sequences (cursor positioning, etc.)
                            i = input.index(after: endIndex)
                            break
                        }
                        endIndex = input.index(after: endIndex)
                    }
                    if endIndex >= input.endIndex {
                        // Incomplete sequence, skip the escape
                        i = input.index(after: i)
                    }
                } else if input[nextIndex] == "]" {
                    // OSC sequence: ESC ] ... BEL or ESC ] ... ESC backslash (ST)
                    // Find the terminator first, then decide whether to keep the sequence
                    var oscIndex = input.index(after: nextIndex)
                    var terminatorEnd: String.Index?
                    while oscIndex < input.endIndex {
                        if input[oscIndex] == "\u{07}" {
                            // BEL terminator
                            terminatorEnd = input.index(after: oscIndex)
                            break
                        } else if input[oscIndex] == "\u{1b}" {
                            // Check for ST (ESC \)
                            let afterEsc = input.index(after: oscIndex)
                            if afterEsc < input.endIndex, input[afterEsc] == "\\" {
                                terminatorEnd = input.index(after: afterEsc)
                                break
                            }
                        }
                        oscIndex = input.index(after: oscIndex)
                    }
                    if let terminatorEnd {
                        // Check if this is OSC 8 (hyperlink) — preserve it
                        let oscContent = input[input.index(after: nextIndex)..<oscIndex]
                        if oscContent.hasPrefix("8;") {
                            result += String(input[i..<terminatorEnd])
                        }
                        i = terminatorEnd
                    } else {
                        // Unterminated OSC, skip past it all
                        i = input.endIndex
                    }
                } else if input[nextIndex] == "(" || input[nextIndex] == ")" || input[nextIndex] == "*" || input[nextIndex] == "+" {
                    // Charset selection: ESC + designator + charset = 3 bytes total
                    let charsetIndex = input.index(after: nextIndex)
                    if charsetIndex < input.endIndex {
                        i = input.index(after: charsetIndex)
                    } else {
                        // Incomplete sequence, skip what we have
                        i = input.endIndex
                    }
                } else {
                    // Standard 2-byte non-CSI escape (ESC + type byte)
                    i = input.index(after: nextIndex)
                }
            } else if inACS {
                // Translate DEC Special Graphics character to UTF-8 equivalent
                result.append(Self.translateDECGraphics(char))
                i = input.index(after: i)
            } else {
                result.append(char)
                i = input.index(after: i)
            }
        }

        return result
    }

    /// DEC Special Graphics character mapping.
    /// Maps ASCII characters to their UTF-8 box-drawing equivalents when the terminal
    /// is in the DEC Special Graphics charset (activated via SO after `ESC ) 0`).
    /// Reference: VT100 User Guide, Table 5-13
    private nonisolated static func translateDECGraphics(_ char: Character) -> Character {
        switch char {
        case "`": return "\u{25c6}" // ◆
        case "a": return "\u{2592}" // ▒
        case "b": return "\u{2409}" // ␉ (HT symbol)
        case "c": return "\u{240c}" // ␌ (FF symbol)
        case "d": return "\u{240d}" // ␍ (CR symbol)
        case "e": return "\u{240a}" // ␊ (LF symbol)
        case "f": return "\u{00b0}" // °
        case "g": return "\u{00b1}" // ±
        case "h": return "\u{2424}" // ␤ (NL symbol)
        case "i": return "\u{240b}" // ␋ (VT symbol)
        case "j": return "\u{2518}" // ┘
        case "k": return "\u{2510}" // ┐
        case "l": return "\u{250c}" // ┌
        case "m": return "\u{2514}" // └
        case "n": return "\u{253c}" // ┼
        case "o": return "\u{23ba}" // ⎺
        case "p": return "\u{23bb}" // ⎻
        case "q": return "\u{2500}" // ─
        case "r": return "\u{23bc}" // ⎼
        case "s": return "\u{23bd}" // ⎽
        case "t": return "\u{251c}" // ├
        case "u": return "\u{2524}" // ┤
        case "v": return "\u{2534}" // ┴
        case "w": return "\u{252c}" // ┬
        case "x": return "\u{2502}" // │
        case "y": return "\u{2264}" // ≤
        case "z": return "\u{2265}" // ≥
        case "{": return "\u{03c0}" // π
        case "|": return "\u{2260}" // ≠
        case "}": return "\u{00a3}" // £
        case "~": return "\u{00b7}" // ·
        default: return char
        }
    }

    /// Updates a running list of active SGR sequences by processing every SGR
    /// code in `filtered` (a single `filterToColorCodesOnly` result). A full
    /// reset (`\e[0m` / `\e[m`) clears the list; any other SGR sequence is
    /// appended. Replaying the joined list reproduces the SGR state that
    /// `tmux capture-pane -e` carries across line boundaries — used by
    /// `processCapturePaneForStreaming` to restore a multi-row band's
    /// background on its continuation rows (issue #578).
    ///
    /// Mirrors the SGR-tracking half of `extractActiveSGR`, but walks the whole
    /// line (no cursor-column stop) and accumulates into caller-owned state so
    /// it can be threaded across every rendered row.
    ///
    /// Partial resets (`\e[49m` default-bg, `\e[39m` default-fg, `\e[22m`–`29`
    /// style-off) are appended like any other setter rather than pruning the
    /// attribute they cancel. This keeps the accumulator a dumb, allocation-light
    /// string list and stays correct because the list is replayed *in order*:
    /// a later `\e[49m` always wins over an earlier `\e[48;5;Nm`, reproducing the
    /// exact state tmux carried (this is what the `\e[K` note in
    /// `processCapturePaneForStreaming` relies on). Growth is bounded per call —
    /// the list lives only for one rebuild (≤ height rows) and is reset on every
    /// full `\e[0m`, which `tmux capture-pane -e` emits at each band boundary —
    /// so the joined prefix re-emitted per row stays small in practice.
    ///
    /// Internal for testing
    package nonisolated func accumulateSGRState(_ activeSGRs: inout [String], from filtered: String) {
        var i = filtered.startIndex
        while i < filtered.endIndex {
            if
                filtered[i] == "\u{1b}",
                filtered.index(after: i) < filtered.endIndex,
                filtered[filtered.index(after: i)] == "[" {
                var endIdx = filtered.index(i, offsetBy: 2)
                while endIdx < filtered.endIndex {
                    let ch = filtered[endIdx]
                    if ch >= "@", ch <= "~" {
                        if ch == "m" {
                            let sgr = String(filtered[i...endIdx])
                            if sgr == "\u{1b}[0m" || sgr == "\u{1b}[m" {
                                activeSGRs.removeAll()
                            } else {
                                activeSGRs.append(sgr)
                            }
                        }
                        i = filtered.index(after: endIdx)
                        break
                    }
                    endIdx = filtered.index(after: endIdx)
                }
                if endIdx >= filtered.endIndex {
                    i = filtered.endIndex
                }
            } else {
                i = filtered.index(after: i)
            }
        }
    }

    /// Returns `filtered` with a trailing run of spaces removed when those spaces
    /// carry the *default* background, while preserving spaces that carry a
    /// non-default background (a multi-row band's continuation cells).
    ///
    /// `tmux capture-pane -N` preserves every row's trailing spaces as real
    /// cells. In the *visible* area that is what lets a band's continuation rows
    /// survive (#578) — the running TUI redraws them on the resize SIGWINCH.
    /// Scrollback is static history that is never redrawn, so a preserved
    /// full-width row of *default*-bg spaces would wrap into permanent blank
    /// continuation rows on a narrower resize (#429 class). Dropping those spaces
    /// keeps a plain row short so SwiftTerm's reflow trims its NULL tail, while a
    /// band's non-default-bg spaces are kept so the band survives in history with
    /// its background (#580).
    ///
    /// Only trailing space *characters* are removed — every SGR sequence is kept
    /// in place. That keeps the bg state carried to the next row (via
    /// `accumulateSGRState`, which reads the untrimmed line) correct, and
    /// preserves a closing `\e[49m`/`\e[0m` after the content so the caller's
    /// `\e[K` BCE clears the tail with the right (default) background.
    ///
    /// Internal for testing
    package nonisolated func trimTrailingDefaultBackgroundSpaces(_ filtered: String, carriedSGRs: [String]) -> String {
        // Background carried into this row from earlier rows. Replayed in order
        // so a later partial reset wins, matching tmux's cross-line SGR state.
        // (An order-insensitive `contains` would be wrong: a trailing `\e[49m`
        // must override an earlier `\e[48;5;Nm`.)
        var bgActive = false
        for sgr in carriedSGRs {
            if let change = sgrBackgroundChange(sgr) {
                bgActive = change
            }
        }
        // Find the index just past the last "meaningful" character: a non-space,
        // or a space drawn over a non-default background. Everything after it is
        // default-bg padding to drop. SGR sequences never bound the trim but do
        // update the running bg state.
        var i = filtered.startIndex
        var keepEnd = filtered.startIndex
        while i < filtered.endIndex {
            let ch = filtered[i]
            if ch == "\u{1b}", filtered.index(after: i) < filtered.endIndex, filtered[filtered.index(after: i)] == "[" {
                var end = filtered.index(i, offsetBy: 2)
                while end < filtered.endIndex {
                    let c = filtered[end]
                    if c >= "@", c <= "~" {
                        if c == "m", let change = sgrBackgroundChange(String(filtered[i...end])) {
                            bgActive = change
                        }
                        end = filtered.index(after: end)
                        break
                    }
                    end = filtered.index(after: end)
                }
                i = end
            } else {
                if ch != " " || bgActive {
                    keepEnd = filtered.index(after: i)
                }
                i = filtered.index(after: i)
            }
        }
        if keepEnd == filtered.endIndex {
            return filtered
        }
        // Rebuild: keep everything up to keepEnd verbatim, then keep only CSI
        // sequences (dropping the trailing default-bg spaces) so a closing
        // `\e[49m`/`\e[0m` still reaches the caller. The input is
        // `filterToColorCodesOnly` output, so the only CSI sequences present are
        // SGR (`m`); no extra `c == "m"` guard is needed.
        var result = String(filtered[..<keepEnd])
        var j = keepEnd
        while j < filtered.endIndex {
            let ch = filtered[j]
            if ch == "\u{1b}", filtered.index(after: j) < filtered.endIndex, filtered[filtered.index(after: j)] == "[" {
                var end = filtered.index(j, offsetBy: 2)
                while end < filtered.endIndex {
                    let c = filtered[end]
                    if c >= "@", c <= "~" {
                        end = filtered.index(after: end)
                        break
                    }
                    end = filtered.index(after: end)
                }
                result += filtered[j..<end]
                j = end
            } else {
                j = filtered.index(after: j)
            }
        }
        return result
    }

    /// Classifies how a single SGR sequence changes the background: `true` if it
    /// selects a non-default background, `false` if it resets the background to
    /// default (`\e[0m`, `\e[m`, `\e[49m`), or `nil` if it leaves the background
    /// untouched (a foreground/style-only setter). Used by
    /// `trimTrailingDefaultBackgroundSpaces` to tell a band's trailing spaces
    /// (keep) from default-bg padding (drop) in scrollback (#580).
    ///
    /// Internal for testing
    package nonisolated func sgrBackgroundChange(_ sgr: String) -> Bool? {
        guard sgr.hasPrefix("\u{1b}["), sgr.hasSuffix("m") else { return nil }
        let body = sgr.dropFirst(2).dropLast()
        // `\e[m` (empty params) is an implicit full reset.
        let params = body.isEmpty
            ? [0]
            : body.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        var result: Bool?
        var idx = 0
        while idx < params.count {
            switch params[idx] {
            case 0,
                 49:
                result = false // full reset or explicit default background
            case 40...47,
                 100...107:
                result = true // 16-color / bright background
            case 38,
                 48,
                 58:
                // Extended fg (38) / bg (48) / underline (58) color. Skip the
                // following `5;N` or `2;R;G;B` args so a color index that happens
                // to land in a bg range isn't misread as a background setter.
                if params[idx] == 48 {
                    result = true
                }
                if idx + 1 < params.count {
                    if params[idx + 1] == 5 {
                        idx += 2
                    } else if params[idx + 1] == 2 {
                        idx += 4
                    }
                }
            default:
                break // foreground / style params don't affect the background
            }
            idx += 1
        }
        return result
    }

    /// Extracts the active SGR (color/style) escape sequences at the given cursor position
    /// by walking through visible lines and tracking SGR state changes.
    /// Returns accumulated non-reset SGR codes, or empty string if the state is default.
    ///
    /// SGR attributes are cumulative in terminals — `\e[1m` (bold) followed by `\e[31m` (red)
    /// means "bold red". This function accumulates all active SGR sequences so that the full
    /// styling state is restored. A reset (`\e[0m` or `\e[m`) clears all accumulated state.
    ///
    /// Limitations:
    /// - Only recognizes CSI (`ESC [`) sequences; 8-bit C1 codes and non-CSI escapes are not parsed.
    /// - Column counting treats every character as single-width; CJK/emoji (2-column) characters
    ///   may cause the cursor column check to be off, since tmux reports `cursor_x` in column units.
    ///
    /// Internal for testing
    package nonisolated func extractActiveSGR(from lines: [String], cursorX: Int, cursorY: Int) -> String {
        var activeSGRs: [String] = []

        for lineIndex in 0...min(cursorY, lines.count - 1) {
            let line = lines[lineIndex]

            // If the cursor line is completely empty in the capture, the cell
            // at the cursor was never written (tmux emits nothing for a row
            // with no content transitions from its left margin). Its attributes
            // are the pane default — ignore any SGR state accumulated from
            // earlier rows that the capture failed to pair with an explicit
            // reset (e.g. a row of fully-underlined spaces that `capture-pane
            // -p` trimmed, leaving just `\e[4m` with no matching `\e[0m` when
            // every row below is also empty). Without this guard the accumulated
            // `\e[4m` would be emitted and the mirror's SwiftTerm would stay
            // stuck in underline mode, causing subsequent live-streamed writes
            // to render underlined even though the real pane has default
            // attributes at the cursor cell. See issue #352.
            if lineIndex == cursorY, line.isEmpty {
                return ""
            }

            var i = line.startIndex
            var col = 0

            while i < line.endIndex {
                // On the cursor line, stop before processing escapes at/beyond cursor column.
                // Escape sequences after the cursor position (like tmux's trailing \e[0m)
                // are not part of the active SGR state at the cursor.
                if lineIndex == cursorY, col >= cursorX {
                    return activeSGRs.joined()
                }

                if line[i] == "\u{1b}", line.index(after: i) < line.endIndex, line[line.index(after: i)] == "[" {
                    // Parse CSI sequence
                    var endIdx = line.index(line.index(after: i), offsetBy: 1)
                    while endIdx < line.endIndex {
                        let ch = line[endIdx]
                        if ch >= "@", ch <= "~" {
                            if ch == "m" {
                                let sgr = String(line[i...endIdx])
                                if sgr == "\u{1b}[0m" || sgr == "\u{1b}[m" {
                                    activeSGRs.removeAll()
                                } else {
                                    activeSGRs.append(sgr)
                                }
                            }
                            i = line.index(after: endIdx)
                            break
                        }
                        endIdx = line.index(after: endIdx)
                    }
                    if endIdx >= line.endIndex {
                        i = line.endIndex
                    }
                } else {
                    // Visible character — count display columns toward cursor position.
                    // Wide characters (CJK, emoji) occupy 2 terminal columns.
                    if lineIndex == cursorY {
                        col += Self.displayWidth(of: line[i])
                    }
                    i = line.index(after: i)
                }
            }
        }

        return activeSGRs.joined()
    }

    /// Returns the terminal display width of a character (1 or 2 columns).
    ///
    /// This must match SwiftTerm's `UnicodeUtil.columnWidth(rune:)` so that
    /// our cursor-position tracking agrees with the actual rendered output.
    /// The width table is derived from SwiftTerm's `UnicodeWidthData.eastAsianWide`.
    ///
    /// For multi-scalar characters (ZWJ sequences, flags), only the first
    /// scalar is inspected — terminals render them as 2 columns regardless.
    package nonisolated static func displayWidth(of char: Character) -> Int {
        guard let scalar = char.unicodeScalars.first else { return 1 }
        let value = scalar.value

        // ASCII fast path
        if value < 0x7F {
            return value < 0x20 ? 0 : 1
        }

        // Zero-width categories (must match SwiftTerm's checks)
        let props = scalar.properties
        switch props.generalCategory {
        case .nonspacingMark,
             .spacingMark,
             .enclosingMark:
            return 0
        case .format:
            return value == 0x00AD ? 1 : 0
        default:
            break
        }

        // East Asian Wide — matches SwiftTerm's UnicodeWidthData.eastAsianWide
        if Self.isEastAsianWide(value) {
            return 2
        }

        return 1
    }

    /// Matches SwiftTerm's `UnicodeWidthData.eastAsianWide` table exactly.
    /// Characters in this table are always rendered as 2 columns wide.
    /// Characters that only become wide with VS16 (U+FE0F) are NOT included.
    private nonisolated static func isEastAsianWide(_ value: UInt32) -> Bool {
        // Below 0x1100 nothing is wide
        guard value >= 0x1100 else { return false }

        switch value {
        // Hangul Jamo
        case 0x1100...0x115F: return true
        // Horologicals
        case 0x231A...0x231B: return true
        // Angle brackets
        case 0x2329...0x232A: return true
        // Media controls
        case 0x23E9...0x23EC: return true
        case 0x23F0: return true
        case 0x23F3: return true
        // Geometric shapes
        case 0x25FD...0x25FE: return true
        // Misc Symbols — only specific emoji
        case 0x2614...0x2615: return true
        case 0x2630...0x2637: return true
        case 0x2648...0x2653: return true
        case 0x267F: return true
        case 0x268A...0x268F: return true
        case 0x2693: return true
        case 0x26A1: return true
        case 0x26AA...0x26AB: return true
        case 0x26BD...0x26BE: return true
        case 0x26C4...0x26C5: return true
        case 0x26CE: return true
        case 0x26D4: return true
        case 0x26EA: return true
        case 0x26F2...0x26F3: return true
        case 0x26F5: return true
        case 0x26FA: return true
        case 0x26FD: return true
        // Dingbats — only specific emoji
        case 0x2705: return true
        case 0x270A...0x270B: return true
        case 0x2728: return true
        case 0x274C: return true
        case 0x274E: return true
        case 0x2753...0x2755: return true
        case 0x2757: return true
        case 0x2795...0x2797: return true
        case 0x27B0: return true
        case 0x27BF: return true
        // Arrows + geometric shapes
        case 0x2B1B...0x2B1C: return true
        case 0x2B50: return true
        case 0x2B55: return true
        // CJK Radicals, Ideographs, Kana, etc.
        case 0x2E80...0x2E99: return true
        case 0x2E9B...0x2EF3: return true
        case 0x2F00...0x2FD5: return true
        case 0x2FF0...0x303E: return true
        case 0x3041...0x3096: return true
        case 0x3099...0x30FF: return true
        case 0x3105...0x312F: return true
        case 0x3131...0x318E: return true
        case 0x3190...0x31E5: return true
        case 0x31EF...0x321E: return true
        case 0x3220...0x3247: return true
        case 0x3250...0xA48C: return true
        case 0xA490...0xA4C6: return true
        case 0xA960...0xA97C: return true
        case 0xAC00...0xD7A3: return true
        case 0xF900...0xFAFF: return true
        case 0xFE10...0xFE19: return true
        case 0xFE30...0xFE52: return true
        case 0xFE54...0xFE66: return true
        case 0xFE68...0xFE6B: return true
        case 0xFF01...0xFF60: return true
        case 0xFFE0...0xFFE6: return true
        // Supplementary planes
        case 0x16FE0...0x16FE4: return true
        case 0x16FF0...0x16FF6: return true
        case 0x17000...0x18CD5: return true
        case 0x18CFF...0x18D1E: return true
        case 0x18D80...0x18DF2: return true
        case 0x1AFF0...0x1AFF3: return true
        case 0x1AFF5...0x1AFFB: return true
        case 0x1AFFD...0x1AFFE: return true
        case 0x1B000...0x1B122: return true
        case 0x1B132: return true
        case 0x1B150...0x1B152: return true
        case 0x1B155: return true
        case 0x1B164...0x1B167: return true
        case 0x1B170...0x1B2FB: return true
        case 0x1D300...0x1D356: return true
        case 0x1D360...0x1D376: return true
        // Emoji (U+1F000+)
        case 0x1F004: return true
        case 0x1F0CF: return true
        case 0x1F18E: return true
        case 0x1F191...0x1F19A: return true
        case 0x1F200...0x1F202: return true
        case 0x1F210...0x1F23B: return true
        case 0x1F240...0x1F248: return true
        case 0x1F250...0x1F251: return true
        case 0x1F260...0x1F265: return true
        case 0x1F300...0x1F320: return true
        case 0x1F32D...0x1F335: return true
        case 0x1F337...0x1F37C: return true
        case 0x1F37E...0x1F393: return true
        case 0x1F3A0...0x1F3CA: return true
        case 0x1F3CF...0x1F3D3: return true
        case 0x1F3E0...0x1F3F0: return true
        case 0x1F3F4: return true
        case 0x1F3F8...0x1F43E: return true
        case 0x1F440: return true
        case 0x1F442...0x1F4FC: return true
        case 0x1F4FF...0x1F53D: return true
        case 0x1F54B...0x1F54E: return true
        case 0x1F550...0x1F567: return true
        case 0x1F57A: return true
        case 0x1F595...0x1F596: return true
        case 0x1F5A4: return true
        case 0x1F5FB...0x1F64F: return true
        case 0x1F680...0x1F6C5: return true
        case 0x1F6CC: return true
        case 0x1F6D0...0x1F6D2: return true
        case 0x1F6D5...0x1F6D8: return true
        case 0x1F6DC...0x1F6DF: return true
        case 0x1F6EB...0x1F6EC: return true
        case 0x1F6F4...0x1F6FC: return true
        case 0x1F7E0...0x1F7EB: return true
        case 0x1F7F0: return true
        case 0x1F90C...0x1F93A: return true
        case 0x1F93C...0x1F945: return true
        case 0x1F947...0x1F9FF: return true
        case 0x1FA70...0x1FA7C: return true
        case 0x1FA80...0x1FA8A: return true
        case 0x1FA8E...0x1FAC6: return true
        case 0x1FAC8: return true
        case 0x1FACD...0x1FADC: return true
        case 0x1FADF...0x1FAEA: return true
        case 0x1FAEF...0x1FAF8: return true
        case 0x20000...0x2FFFD: return true
        case 0x30000...0x3FFFD: return true
        default: return false
        }
    }

    /// Forces a pane to redraw by sending Ctrl+L
    public nonisolated func forceRedraw(_ target: String) async throws {
        _ = try await runTmuxCommand([
            "send-keys",
            "-t", target,
            "C-l",
        ])
    }

    /// Sends raw bytes to a pane using hex encoding.
    ///
    /// Used for escape sequences (e.g., mouse events) that can't be represented
    /// as TmuxKey values and must be forwarded to the terminal application as-is.
    public nonisolated func sendRawBytes(_ target: String, data: Data, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        var args = ["send-keys", "-t", target, "-H"]
        args.append(contentsOf: data.map { String(format: "%02x", $0) })
        if let expectedWorkspacePane {
            return try await sendWorkspaceInput([args], target: target, identity: expectedWorkspacePane, editsInput: AgentWorkflowInputGate.editsInput(data))
        }
        let result = try await runHumanTmuxInput(args, target: target, editsInput: AgentWorkflowInputGate.editsInput(data))
        guard result.isSuccess else {
            throw TmuxError.commandFailed(message: result.stderrString)
        }
    }

    /// Sends keys to a pane
    /// - Parameters:
    ///   - target: The pane target
    ///   - keys: The keys to send (can be literal text or tmux key names like "Enter", "C-c")
    ///   - literal: If true, sends keys literally without interpreting special names
    public nonisolated func sendKeys(_ target: String, keys: String, literal: Bool = false, expectedWorkspacePane: WorkspacePaneIdentity? = nil, launch: (@MainActor @Sendable (@Sendable () throws -> Void) throws -> Void)? = nil) async throws {
        var args = ["send-keys", "-t", target]
        if literal {
            args.append("-l") // Disable key name lookup
            // Literal input may itself begin with "-" (for example a pasted
            // shell argument such as "--set"). Without an option terminator,
            // tmux parses that user text as another send-keys flag and drops
            // this and every later input batch after returning an error.
            args.append("--")
        }
        if let expectedWorkspacePane {
            return try await sendWorkspaceInput([args + [keys]], target: target, identity: expectedWorkspacePane, launch: launch)
        }
        args.append(escapeTmuxSemicolon(keys))

        let result = try await runHumanTmuxInput(args, target: target, launch: launch)
        guard result.isSuccess else {
            throw TmuxError.commandFailed(message: result.stderrString)
        }
    }

    /// Sends multiple non-literal key names to a pane in a single tmux command.
    ///
    /// This batches keys like `Enter`, `Up`, `C-c` into one `send-keys` invocation
    /// instead of spawning a separate process per keystroke.
    /// - Parameters:
    ///   - target: The pane target
    ///   - keys: Array of tmux key names (e.g., ["Enter", "Up", "C-c"])
    public nonisolated func sendBatchKeys(_ target: String, keys: [String], expectedWorkspacePane: WorkspacePaneIdentity? = nil, launch: (@MainActor @Sendable (@Sendable () throws -> Void) throws -> Void)? = nil) async throws {
        guard !keys.isEmpty else { return }
        var args = ["send-keys", "-t", target]
        if let expectedWorkspacePane {
            return try await sendWorkspaceInput([args + keys], target: target, identity: expectedWorkspacePane, launch: launch)
        }
        for key in keys {
            args.append(escapeTmuxSemicolon(key))
        }
        let result = try await runHumanTmuxInput(args, target: target, launch: launch)
        guard result.isSuccess else {
            throw TmuxError.commandFailed(message: result.stderrString)
        }
    }

    /// Sends a `TmuxKey` sequence to a pane, batching consecutive keys by
    /// literal mode to minimize tmux subprocess spawns: literal text is
    /// concatenated into a single `send-keys -l`, runs of named keys go through
    /// `sendBatchKeys`, and a `.delay` flushes the current batch then sleeps.
    /// Shared by the keystroke-command path and the plugin `sendKeys` sink.
    public nonisolated func sendKeystrokes(_ target: String, keys: [TmuxKey], expectedWorkspacePane: WorkspacePaneIdentity? = nil, launch: (@MainActor @Sendable (@Sendable () throws -> Void) throws -> Void)? = nil) async throws {
        var batch: [TmuxKey] = []
        var batchIsLiteral = false

        for key in keys {
            if case let .delay(milliseconds) = key {
                try await flushKeystrokeBatch(target, keys: &batch, literal: batchIsLiteral, expectedWorkspacePane: expectedWorkspacePane, launch: launch)
                batchIsLiteral = false
                try await Task.sleep(for: .milliseconds(milliseconds))
                continue
            }

            let isLiteral = key.requiresLiteralMode
            if !batch.isEmpty, isLiteral != batchIsLiteral {
                try await flushKeystrokeBatch(target, keys: &batch, literal: batchIsLiteral, expectedWorkspacePane: expectedWorkspacePane, launch: launch)
            }
            batchIsLiteral = isLiteral
            batch.append(key)
        }

        try await flushKeystrokeBatch(target, keys: &batch, literal: batchIsLiteral, expectedWorkspacePane: expectedWorkspacePane, launch: launch)
    }

    private nonisolated func flushKeystrokeBatch(_ target: String, keys: inout [TmuxKey], literal: Bool, expectedWorkspacePane: WorkspacePaneIdentity?, launch: (@MainActor @Sendable (@Sendable () throws -> Void) throws -> Void)? = nil) async throws {
        guard !keys.isEmpty else { return }
        if literal {
            try await sendKeys(target, keys: keys.map(\.tmuxKeyName).joined(), literal: true, expectedWorkspacePane: expectedWorkspacePane, launch: launch)
        } else {
            try await sendBatchKeys(target, keys: keys.map(\.tmuxKeyName), expectedWorkspacePane: expectedWorkspacePane, launch: launch)
        }
        keys.removeAll()
    }

    /// Tmux strips a trailing ";" from the last argv entry, treating it
    /// as a command separator. Escaping it as "\;" prevents this.
    /// This affects standalone ";" and any string ending in ";" (e.g. ";;;;;").
    private nonisolated func escapeTmuxSemicolon(_ key: String) -> String {
        key.hasSuffix(";") ? String(key.dropLast()) + "\\;" : key
    }

    /// Loads `content` into a named tmux buffer and pastes it into `target`,
    /// preserving bracketed-paste markers so apps that have enabled DEC mode
    /// 2004 see it as a single paste event. Clipboard callers preserve LF bytes;
    /// file drops retain tmux's normal newline conversion.
    ///
    /// `bufferName` is unique per-call so concurrent pastes don't trample tmux's
    /// global anonymous buffer. `paste-buffer -d` deletes the named buffer
    /// after pasting so it doesn't accumulate across drops.
    public nonisolated func loadAndPasteBuffer(
        target: String,
        content: String,
        bufferName: String,
        preserveLineFeeds: Bool = false,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil
    ) async throws {
        // Tmux's `-` form reads from stdin, but our ProcessRunner doesn't
        // expose stdin — write to a tmp file and pass the path instead.
        // Use a `ctrlx-drop-buf-` prefix so this scratch file shares the
        // top-level `ctrlx-drop-` namespace AppCoordinator's startup sweep
        // already cleans, but stays distinguishable from the per-drop landing
        // directories created by `handleSendDroppedFiles`.
        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ctrlx-drop-buf-\(UUID().uuidString)")
        try Data(content.utf8).write(to: tmpURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let loadArguments = [
            "load-buffer",
            "-b", bufferName,
            tmpURL.path,
        ]

        var pasteArguments = [
            "paste-buffer",
            "-p", // honor bracketed-paste mode
            "-d", // delete the named buffer afterwards
            "-b", bufferName,
            "-t", target,
        ]
        if preserveLineFeeds {
            pasteArguments.append("-r")
        }
        if let expectedWorkspacePane {
            return try await sendWorkspaceInput([loadArguments, pasteArguments], target: target, identity: expectedWorkspacePane)
        }
        let paste = try await runHumanTmuxInput(loadArguments + [";"] + pasteArguments, target: target)
        guard paste.isSuccess else {
            throw TmuxError.commandFailed(message: paste.stderrString)
        }
    }

    /// Resizes a tmux pane to the specified dimensions
    /// - Parameters:
    ///   - target: The pane target (e.g., "%5" or "session:0.1")
    ///   - width: New width in columns
    ///   - height: New height in rows
    public func resizePane(_ target: String, width: Int, height: Int) async throws {
        // Use resize-window instead of resize-pane: pane resize is constrained by the window
        // dimensions, and control-mode clients (used by this app) set the window size.
        // resize-window changes the window itself, and the pane follows.
        let result = try await runTmuxCommand([
            "resize-window",
            "-t", target,
            "-x", String(width),
            "-y", String(height),
        ])

        guard result.isSuccess else {
            throw TmuxError.commandFailed(message: result.stderrString)
        }

        // Publish the authoritative dimensions immediately. This drives both
        // the Host UI and SessionState broadcast after a remote Viewer requests
        // a fit, instead of waiting for the next periodic pane refresh.
        await refreshPanes()
    }

    /// Local and Viewer Fit keep the current split tree and relative sizes.
    public func fitWindow(_ target: String, width: Int, height: Int, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        let result = try await commitWindowFit(target, width: width, height: height, expectedWorkspacePane: expectedWorkspacePane)
        if result.changed {
            await refreshPanes()
        }
    }

    package nonisolated func commitWindowFit(_ target: String, width: Int, height: Int, expectedWorkspacePane: WorkspacePaneIdentity?) async throws -> CommittedTerminalFit {
        let snapshot = try await runWorkspaceCommand([[
            "display-message", "-p", "-t", target, "#{window_id}\t#{window_layout}",
        ]], target: target, identity: expectedWorkspacePane, scope: .window)
        let fields = snapshot.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        guard fields.count == 2, let layout = TmuxLayoutParser.parse(fields[1]) else {
            throw TmuxError.commandFailed(message: "Cannot read the current tmux window layout. The layout format may be unsupported.")
        }
        guard let fitted = TmuxWindowFitLayout.layoutString(layout, width: width, height: height) else {
            throw TmuxError.commandFailed(message: "Terminal size cannot fit the current pane layout")
        }
        var commands: [[String]] = []
        let changed = layout.width != width || layout.height != height
        if changed {
            commands += [
                ["resize-window", "-t", fields[0], "-x", String(width), "-y", String(height)],
                ["select-layout", "-t", fields[0], fitted],
            ]
        }
        // Read every split's committed geometry in the same guarded tmux queue.
        commands.append(["list-panes", "-t", fields[0], "-F", "#{pid}:#{start_time}\t#{pane_id}\t#{pane_width}\t#{pane_height}"])
        let result = try await runWorkspaceCommand(commands, target: fields[0], identity: expectedWorkspacePane, scope: .window)
        let panes = try result.stdoutString.split(separator: "\n").map { try FittedTerminalPane(line: String($0)) }
        guard !panes.isEmpty else { throw TmuxError.commandFailed(message: "Terminal resized but its dimensions could not be verified. Check the tab before retrying.") }
        return CommittedTerminalFit(panes: panes, changed: changed)
    }

    /// Splits a tmux pane in the given direction
    /// - Parameters:
    ///   - target: The pane target to split (e.g., "%5")
    ///   - horizontal: If true, splits left-right (-h); if false, splits top-bottom (-v)
    ///   - workingDirectory: Starting directory for the new pane. When omitted, the new pane
    ///     inherits the target pane's current directory.
    /// - Returns: The pane ID of the newly created pane
    public func splitPane(
        _ target: String,
        horizontal: Bool,
        sizeFraction: Double? = nil,
        workingDirectory: String? = nil,
        shellCommand: String? = nil,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil
    ) async throws -> String {
        if let sizeFraction, !sizeFraction.isFinite || sizeFraction <= 0 || sizeFraction >= 1 {
            throw TmuxError.commandFailed(message: "The new pane's size fraction must be between 0 and 1.")
        }
        let flag = horizontal ? "-h" : "-v"
        var args = [
            "split-window",
            flag,
            "-t", target,
            "-P", "-F", "#{pane_id}", // Print new pane ID
        ] + terminalEnvironmentVars.flatMap { ["-e", $0] }
        if let sizeFraction {
            let dimension = horizontal ? "pane_width" : "pane_height"
            args.append(contentsOf: ["-l", "#{e|*|f|0:#{e|-|:#{\(dimension)},1},\(sizeFraction)}"])
        }

        let startDirectory = if let workingDirectory, !workingDirectory.isEmpty {
            workingDirectory
        } else {
            "#{pane_current_path}"
        }
        args.append(contentsOf: ["-c", startDirectory])

        // Trailing positional becomes the new pane's command (tmux runs it
        // instead of the user's default-shell). Pass the shell here so the
        // pane comes up running it directly — no transient default-shell
        // window flash, no follow-up `exec` round trip.
        if let shellCommand, !shellCommand.isEmpty {
            args.append(shellCommand)
        } else if let command = await instrumentedShellCommand() {
            args.append(command)
        }

        // Clear legacy NO_COLOR only after validating the original target too.
        let result = try await runWorkspaceCommand([
            ["set-environment", "-u", "-t", target, "NO_COLOR"], args,
        ], target: target, identity: expectedWorkspacePane)

        return result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Selects (focuses) a tmux pane
    /// - Parameters:
    ///   - target: The pane target to select (e.g., "%5")
    ///   - expectedWorkspacePane: Optional workspace identity guard
    ///   - refresh: Whether to synchronously refresh the cached pane list after selection
    public nonisolated func selectPane(
        _ target: String,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        refresh: Bool = true
    ) async throws {
        _ = try await runWorkspaceCommand([[
            "select-pane",
            "-t", target,
        ]], target: target, identity: expectedWorkspacePane)

        if refresh {
            // Sync the local cache so `pane_active` reflects the change before the
            // 5-second polling timer next fires. Without this, switching sessions
            // and returning to a multi-pane window can render with the previous
            // `activePane`, which echoes a stale `select-pane` back through the
            // auto-focus path.
            await refreshPanes()
        }
    }

    /// Selects (switches to) a tmux window
    /// - Parameter target: The window target to select (e.g., "session:0")
    public nonisolated func selectWindow(_ target: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        _ = try await runWorkspaceCommand([[
            "select-window",
            "-t", target,
        ]], target: target, identity: expectedWorkspacePane, scope: .window)
    }

    package func selectSession(_ name: String, expectedWorkspacePane: WorkspacePaneIdentity?) async throws {
        let target = Self.sessionTarget(name)
        _ = try await runWorkspaceCommand([["select-window", "-t", target]], target: target, identity: expectedWorkspacePane, scope: .session)
    }

    package func checkWorkspaceSession(_ name: String, identity: WorkspacePaneIdentity?) async throws {
        let target = Self.sessionTarget(name)
        _ = try await runWorkspaceCommand([["display-message", "-p", ""]], target: target, identity: identity, scope: .session)
    }

    /// Creates a new tmux window in an existing session
    /// - Parameters:
    ///   - sessionName: The session to create the window in
    ///   - workingDirectory: Optional working directory for the new window
    ///   - launchPayload: Base64 Agent script delivered through tmux stdin and
    ///     consumed by the target pane before the Agent starts.
    ///   - forceLoginShell: Use the Host login shell even if the session has custom shell defaults.
    /// - Returns: The pane ID of the new window's first pane
    public func newWindow(
        sessionName: String,
        workingDirectory: String? = nil,
        windowName: String? = nil,
        titleOrigin: TmuxWindowTitleOrigin = .automaticDefault,
        windowIndex: Int? = nil,
        runCommand: String? = nil,
        extraEnvironment: [String] = [],
        launchPayload: String? = nil,
        forceLoginShell: Bool = false,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        expectedSourcePaneID: String? = nil,
        expectedSourceIdentity: WorkspacePaneIdentity? = nil,
        resourceSessionID: UUID? = nil,
        creationID: UUID? = nil,
        promptLaunch: AgentPromptLaunchContext? = nil,
        beforeCreate: (@Sendable () async throws -> Void)? = nil
    ) async throws -> String {
        let identity = expectedWorkspacePane ?? panes.first { $0.sessionName == sessionName }?.workspaceIdentity
        if let resourceSessionID {
            guard
                let resource = resourceRooms.first(where: { $0.id == resourceSessionID && $0.name == sessionName }),
                identity == nil || identity?.sessionID == resourceSessionID else {
                throw TmuxError.commandFailed(message: "The room changed. Select it again.")
            }
            if identity == nil {
                let created = try await createSession(
                    baseName: resource.name,
                    width: 120,
                    height: 40,
                    workingDirectory: workingDirectory ?? resource.directory,
                    runCommand: runCommand,
                    extraEnvironment: extraEnvironment,
                    launchPayload: launchPayload,
                    firstWindowName: windowName ?? "terminal 1",
                    firstWindowTitleOrigin: titleOrigin,
                    resourceSessionID: resource.id,
                    creationID: creationID,
                    promptLaunch: promptLaunch,
                    beforeCreate: beforeCreate
                )
                return created.paneId
            }
        }
        // Trailing colon tells tmux "target session with window unspecified" so it auto-picks
        // the next free index. Without it, tmux fills the target from the best-attached
        // client's current window and new-window then tries that exact index — which fails
        // with "index N in use" whenever a control-mode client is focused on an existing
        // window (i.e. always, for us). When `windowIndex` is supplied (e.g. by
        // `ctrlx apply` honoring sparse `window_index:` entries) we want
        // exactly that index, so target it directly.
        let target: String
        if let windowIndex {
            target = Self.windowTarget(in: sessionName, windowIndex: "\(windowIndex)")
        } else {
            target = Self.sessionTarget(sessionName)
        }
        var args = [
            "new-window",
            "-t", target,
            "-P", "-F", TmuxCreatedPane.format,
        ] + (terminalEnvironmentVars + extraEnvironment).flatMap { ["-e", $0] }

        if let workingDirectory {
            args += ["-c", workingDirectory]
        }

        if let windowName, !windowName.isEmpty {
            // Set the name at creation so the tab label is correct from the
            // first frame, before any `rename-window` round trip.
            // tmux expands `#` formats in `-n`, so escape literal `#` once.
            args += ["-n", Self.literalWindowName(windowName)]
        }

        let command = await instrumentedShellCommand()
        if forceLoginShell {
            // Multi-argument tmux commands exec directly: the wrapper's POSIX
            // syntax must not be interpreted by a custom default-shell (e.g. tcsh).
            args += ["/bin/sh", "-c", command ?? defaultCommandWrapper]
        } else if let command {
            args.append(command)
        }

        // Remove legacy NO_COLOR only while the originating session still exists.
        var commands = [["set-environment", "-u", "-t", target, "NO_COLOR"], args]
        if let creationID {
            // A separate command preserves the new-window target through the
            // workspace guard; an embedded semicolon would become shell argv.
            commands.append(["set-option", "-p", "-t", target, "@ctrlx-creation-id", creationID.uuidString])
        }
        switch titleOrigin {
        case .automaticDefault:
            break
        case .automaticFollowing:
            if let windowName, !windowName.isEmpty {
                commands.append(["set-option", "-w", "-t", target, Self.autoTitleOptionKey, windowName])
            }
        case .explicitManual:
            commands.append(["set-option", "-w", "-t", target, Self.manualTitleOptionKey, "1"])
        }
        if let expectedSourcePaneID {
            guard let identity = expectedSourceIdentity ?? expectedWorkspacePane else { throw TmuxError.commandFailed(message: "The source terminal identity is unavailable. Reopen Fork.") }
            commands = try [WorkspaceTerminalInputGuard.arguments(target: expectedSourcePaneID, identity: identity, commands: commands)]
        }
        let arguments = try WorkspaceTerminalInputGuard.batch(commands, target: Self.sessionTarget(sessionName), identity: identity, scope: .session)
        try await beforeCreate?()
        let created = try await runPaneCreation(arguments, guardedFork: creationID != nil && expectedSourcePaneID != nil)
        let paneId = created.paneID

        // Name the new window "terminal N" so the tab shows a stable label
        // instead of the running command. tmux's auto-rename is implicitly
        // disabled once we rename the window. Snapshot *after* new-window
        // returns so concurrent calls see each other's creations and avoid
        // picking the same number. Skip when the caller already supplied a name
        // — overriding it would defeat the point of `--name`.
        if windowName == nil {
            let existingNames = await listWindowNames(in: sessionName)
            let nextName = Self.nextTerminalWindowName(existingNames: existingNames)
            try await runCreatedPaneCommand([["rename-window", "-t", paneId, nextName]], created: created)
        }

        // Launch only in the newly returned pane, using the same login-shell,
        // telemetry and editor-override path as project/session creation.
        let didAttemptLaunch = OSAllocatedUnfairLock(initialState: false)
        let launchAttempted = { didAttemptLaunch.withLock { $0 } }
        do {
            try await beforeCreate?()
            try await setLaunchPayload(launchPayload, paneID: created.paneID)
            try await runInitialCommand(
                runCommand,
                in: created,
                promptLaunch: promptLaunch,
                beforeLaunch: beforeCreate,
                onBeforeSendKeys: { didAttemptLaunch.withLock { $0 = true } }
            )
        } catch is CancellationError where !launchAttempted() && beforeCreate != nil && creationID != nil {
            if let creationID {
                await retireUnlaunchedPane(created, creationID: creationID)
            }
            throw CancellationError()
        } catch {
            if !launchAttempted() {
                if beforeCreate != nil, let creationID {
                    await retireUnlaunchedPane(created, creationID: creationID)
                    throw TmuxError.commandFailed(message: "Agent launch failed before starting: \(error.localizedDescription)")
                }
                await clearLaunchPayload(paneID: created.paneID)
            }
            throw TmuxError.commandFailed(message: "Window created (\(paneId)), but agent launch failed: \(error.localizedDescription). Check that tab before retrying.")
        }

        // Refresh to pick up the new window
        await refreshPanes()
        try await runCreatedPaneCommand([["display-message", "-p", "-t", paneId, "#{pane_id}"]], created: created)

        return paneId
    }

    /// Escapes `#` once so tmux format expansion in `new-session -n`,
    /// `new-window -n`, and `rename-window` preserves the literal title.
    package nonisolated static func literalWindowName(_ name: String) -> String {
        name.replacingOccurrences(of: "#", with: "##")
    }

    /// Renames an existing tmux window (manual Stage A). Atomically marks
    /// `@ctrlx-manual-title = 1` and clears `@ctrlx-auto-title` in the same
    /// tmux command queue so automatic session title sync never overwrites it.
    /// - Parameters:
    ///   - target: The window target in the form `sessionName:windowIndex` or `@id`.
    ///   - name: The new window name.
    public func renameWindow(target: String, name: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        // tmux expands formats in rename-window; preserve the entered title.
        let literalName = Self.literalWindowName(name)
        _ = try await runWorkspaceCommand([
            ["rename-window", "-t", target, "--", literalName],
            ["set-option", "-w", "-t", target, Self.manualTitleOptionKey, "1"],
            ["set-option", "-w", "-u", "-t", target, Self.autoTitleOptionKey],
        ], target: target, identity: expectedWorkspacePane, scope: .window)
    }

    /// Atomically applies an automatic Agent session title inside tmux's command
    /// queue only while the source Agent pane still belongs to the expected
    /// physical window (`@ctrlx-pane-id` AND `@ctrlx-window-id`),
    /// `@ctrlx-manual-title` is not `"1"`, `window_name` still equals
    /// `expectedWindowName`, `@ctrlx-auto-title` still equals
    /// `expectedAutoTitle ?? ""`, and (when supplied) `window_panes` still
    /// equals `expectedPaneCount`.
    /// Never triggers Stage B Agent session rename.
    public func renameWindowForAutoTitle(
        sourcePaneTarget: String,
        name: String,
        expectedWindowName: String,
        expectedAutoTitle: String?,
        expectedWorkspacePane: WorkspacePaneIdentity,
        expectedPaneCount: Int? = nil,
        launch: (@MainActor @Sendable (@Sendable () throws -> Void) throws -> Void)? = nil
    ) async throws -> Bool {
        let literalName = Self.literalWindowName(name)
        let escapedExpectedWindow = AgentModelTmuxSubmission.escapeTmuxFormatLiteral(expectedWindowName)
        let escapedExpectedAuto = AgentModelTmuxSubmission.escapeTmuxFormatLiteral(expectedAutoTitle ?? "")
        let windowIDMatches = "#{==:#{\(WorkspaceTmuxRecovery.windowKey)},\(expectedWorkspacePane.windowID.uuidString)}"
        let notManual = "#{!=:#{\(Self.manualTitleOptionKey)},1}"
        let windowMatches = "#{==:#{window_name},\(escapedExpectedWindow)}"
        let autoMatches = "#{==:#{\(Self.autoTitleOptionKey)},\(escapedExpectedAuto)}"
        var extraCondition = "#{&&:\(windowIDMatches),#{&&:\(notManual),#{&&:\(windowMatches),\(autoMatches)}}}"
        if let expectedPaneCount {
            extraCondition = "#{&&:\(extraCondition),#{==:#{window_panes},\(expectedPaneCount)}}"
        }
        let arguments = try WorkspaceTerminalInputGuard.arguments(
            target: sourcePaneTarget,
            identity: expectedWorkspacePane,
            scope: .pane,
            extraCondition: extraCondition,
            commands: [
                ["rename-window", "-t", sourcePaneTarget, "--", literalName],
                ["set-option", "-w", "-t", sourcePaneTarget, Self.autoTitleOptionKey, name],
            ]
        )
        let result = try await runTmuxCommand(arguments, launch: launch)
        guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
        return result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) != WorkspaceTerminalInputGuard.rejection
    }

    /// Atomically promotes an observable external rename (`window_name != @ctrlx-auto-title`)
    /// to a permanent `@ctrlx-manual-title = 1` lock so later polls or restarts
    /// never overwrite it, even if renamed back to a default placeholder like `"codex"`.
    public func lockExternallyRenamedWindow(
        target: String,
        expectedAutoTitle: String,
        expectedWorkspacePane: WorkspacePaneIdentity
    ) async throws -> Bool {
        let escapedExpectedAuto = AgentModelTmuxSubmission.escapeTmuxFormatLiteral(expectedAutoTitle)
        let notManual = "#{!=:#{\(Self.manualTitleOptionKey)},1}"
        let autoMatches = "#{==:#{\(Self.autoTitleOptionKey)},\(escapedExpectedAuto)}"
        let nameDiverged = "#{!=:#{window_name},#{\(Self.autoTitleOptionKey)}}"
        let extraCondition = "#{&&:\(notManual),#{&&:\(autoMatches),\(nameDiverged)}}"
        let arguments = try WorkspaceTerminalInputGuard.arguments(
            target: target,
            identity: expectedWorkspacePane,
            scope: .window,
            extraCondition: extraCondition,
            commands: [
                ["set-option", "-w", "-t", target, Self.manualTitleOptionKey, "1"],
                ["set-option", "-w", "-u", "-t", target, Self.autoTitleOptionKey],
            ]
        )
        let result = try await runTmuxCommand(arguments)
        guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
        return result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) != WorkspaceTerminalInputGuard.rejection
    }

    /// Renames a tmux window atomically inside tmux's command queue only when
    /// both its persistent window identity and current `window_name` match.
    /// Returns `false` if the window identity or title changed before write.
    package func renameWindowIfUnchanged(
        target: String,
        from expectedWindowName: String,
        to name: String,
        expectedWorkspacePane: WorkspacePaneIdentity,
        launch: (@MainActor @Sendable (@Sendable () throws -> Void) throws -> Void)? = nil
    ) async throws -> Bool {
        let literalName = Self.literalWindowName(name)
        let expectedCondition = "#{==:#{window_name},\(AgentModelTmuxSubmission.escapeTmuxFormatLiteral(expectedWindowName))}"
        let arguments = try WorkspaceTerminalInputGuard.arguments(
            target: target,
            identity: expectedWorkspacePane,
            scope: .window,
            extraCondition: expectedCondition,
            commands: [["rename-window", "-t", target, "--", literalName]]
        )
        let result = try await runTmuxCommand(arguments, launch: launch)
        guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
        return result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) != WorkspaceTerminalInputGuard.rejection
    }

    /// Renames an existing tmux session without recreating its panes.
    ///
    /// The caller owns the subsequent pane refresh because it also needs to
    /// migrate UI state keyed by the old session name before observers prune it.
    public func renameSession(from sessionName: String, to requestedName: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        let currentName = sessionName
        guard !currentName.isEmpty else {
            throw TmuxError.invalidSessionName(reason: "the current name is empty")
        }

        let newName = try Self.validatedSessionName(requestedName)
        guard newName != currentName else { return }

        let existingNames = await getExistingSessionNames()
        guard existingNames.contains(currentName) else {
            throw TmuxError.sessionNotFound(name: currentName)
        }
        guard !existingNames.contains(newName) else {
            throw TmuxError.sessionAlreadyExists(name: newName)
        }

        _ = try await runWorkspaceCommand([[
            "rename-session",
            "-t", Self.sessionTarget(currentName),
            newName,
        ]], target: Self.sessionTarget(currentName), identity: expectedWorkspacePane, scope: .session)
    }

    /// Trims and validates a tmux session name supplied by the user.
    package nonisolated static func validatedSessionName(_ rawName: String) throws -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw TmuxError.invalidSessionName(reason: "name must not be empty")
        }
        guard !name.contains(":"), !name.contains(".") else {
            throw TmuxError.invalidSessionName(reason: "':' and '.' are not allowed")
        }
        guard !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw TmuxError.invalidSessionName(reason: "control characters are not allowed")
        }
        return name
    }

    package struct WindowPosition: Equatable, Sendable {
        package let stableId: String
        package var index: Int
    }

    package struct WindowSwap: Equatable, Sendable {
        package let sourceId: String
        package let targetIndex: Int
    }

    /// Produces the minimal left-to-right swap sequence while preserving the
    /// session's actual index slots (including base-index 1 and sparse slots).
    package nonisolated static func windowReorderSwaps(
        current: [WindowPosition],
        desiredIds: [String]
    ) throws -> [WindowSwap] {
        guard !current.isEmpty else {
            throw TmuxError.invalidWindowOrder(reason: "session has no windows")
        }
        let currentIds = current.map(\.stableId)
        guard Set(currentIds).count == currentIds.count else {
            throw TmuxError.invalidWindowOrder(reason: "tmux returned duplicate window ids")
        }
        guard Set(current.map(\.index)).count == current.count else {
            throw TmuxError.invalidWindowOrder(reason: "tmux returned duplicate window indices")
        }
        guard desiredIds.count == current.count, Set(desiredIds).count == desiredIds.count else {
            throw TmuxError.invalidWindowOrder(reason: "every window must appear exactly once")
        }
        guard Set(desiredIds) == Set(currentIds) else {
            throw TmuxError.invalidWindowOrder(reason: "window set changed during drag")
        }

        let targetIndices = current.map(\.index).sorted()
        var indexById = Dictionary(uniqueKeysWithValues: current.map { ($0.stableId, $0.index) })
        var idByIndex = Dictionary(uniqueKeysWithValues: current.map { ($0.index, $0.stableId) })
        var swaps: [WindowSwap] = []

        for (desiredId, targetIndex) in zip(desiredIds, targetIndices) {
            guard let sourceIndex = indexById[desiredId] else {
                throw TmuxError.invalidWindowOrder(reason: "window \(desiredId) disappeared")
            }
            guard sourceIndex != targetIndex else { continue }
            guard let displacedId = idByIndex[targetIndex] else {
                throw TmuxError.invalidWindowOrder(reason: "target index \(targetIndex) disappeared")
            }

            swaps.append(WindowSwap(sourceId: desiredId, targetIndex: targetIndex))
            indexById[desiredId] = targetIndex
            indexById[displacedId] = sourceIndex
            idByIndex[targetIndex] = desiredId
            idByIndex[sourceIndex] = displacedId
        }
        return swaps
    }

    /// Reads the current stable window order through the verified session route.
    public func currentWindowOrder(in sessionName: String, expectedWorkspacePane: WorkspacePaneIdentity) async throws -> [String] {
        let listed = try await runWorkspaceCommand([[
            "list-windows", "-t", Self.sessionTarget(sessionName), "-F", "#{window_id}",
        ]], target: Self.sessionTarget(sessionName), identity: expectedWorkspacePane, scope: .session)
        return listed.stdoutString.split(separator: "\n").map(String.init)
    }

    /// Reorders every window in one session using tmux's stable `#{window_id}`.
    /// Existing index slots are retained; no destination is overwritten.
    ///
    /// Returns the old `session:index` to new `session:index` mapping so local
    /// UI state that intentionally stores executable tmux targets can migrate
    /// before the refreshed pane snapshot is published.
    @discardableResult
    public func moveWindows(in sessionName: String, to requestedIds: [String], expectedWorkspacePane: WorkspacePaneIdentity? = nil, expectedOrder: [String]? = nil) async throws -> [String: String] {
        guard windowReordersInFlight.insert(sessionName).inserted else {
            throw TmuxError.invalidWindowOrder(reason: "another reorder is already in progress")
        }
        defer { windowReordersInFlight.remove(sessionName) }

        let identity = expectedWorkspacePane ?? panes.first(where: { $0.sessionName == sessionName })?.workspaceIdentity
        let target = Self.sessionTarget(sessionName)
        let sep = String(PaneInfo.fieldSeparator)
        let listed = try await runWorkspaceCommand([[
            "list-windows", "-t", Self.sessionTarget(sessionName),
            "-F", "#{window_id}\(sep)#{window_index}",
        ]], target: target, identity: identity, scope: .session)

        let original = try listed.stdoutString
            .split(separator: "\n")
            .map(String.init)
            .map { line -> WindowPosition in
                let fields = line.split(separator: PaneInfo.fieldSeparator, omittingEmptySubsequences: false)
                guard fields.count == 2, let index = Int(fields[1]) else {
                    throw TmuxError.invalidWindowOrder(reason: "could not parse tmux window list")
                }
                return WindowPosition(stableId: String(fields[0]), index: index)
            }

        guard expectedOrder == nil || original.map(\.stableId) == expectedOrder else {
            throw TmuxError.invalidWindowOrder(reason: "the window order changed while this move was being prepared")
        }

        // Accept legacy `session:index` requests from an older viewer, but
        // normalize immediately so every actual swap is addressed by @id.
        let stableIds = Set(original.map(\.stableId))
        let legacyToStable = Dictionary(uniqueKeysWithValues: original.map {
            ("\(sessionName):\($0.index)", $0.stableId)
        })
        let normalizedIds = requestedIds.map { id in
            stableIds.contains(id) ? id : (legacyToStable[id] ?? id)
        }
        let swaps = try Self.windowReorderSwaps(current: original, desiredIds: normalizedIds)

        var applied = 0
        for swap in swaps {
            do {
                _ = try await runWorkspaceCommand([[
                    "swap-window", "-d",
                    "-s", swap.sourceId,
                    "-t", Self.windowTarget(in: sessionName, windowIndex: "\(swap.targetIndex)"),
                ]], target: target, identity: identity, scope: .session)
            } catch {
                if applied > 0 {
                    await restoreWindowOrder(original, in: sessionName, identity: identity)
                }
                throw error
            }
            applied += 1
        }

        let targetIndices = original.map(\.index).sorted()
        let newIndexById = Dictionary(uniqueKeysWithValues: zip(normalizedIds, targetIndices))
        return Dictionary(uniqueKeysWithValues: original.compactMap { position in
            guard let newIndex = newIndexById[position.stableId] else { return nil }
            return (
                "\(sessionName):\(position.index)",
                "\(sessionName):\(newIndex)"
            )
        })
    }

    private func restoreWindowOrder(_ original: [WindowPosition], in sessionName: String, identity: WorkspacePaneIdentity?) async {
        let desired = original.sorted { $0.index < $1.index }.map(\.stableId)
        let sep = String(PaneInfo.fieldSeparator)
        let target = Self.sessionTarget(sessionName)
        guard
            let listed = try? await runWorkspaceCommand([[
                "list-windows", "-t", Self.sessionTarget(sessionName),
                "-F", "#{window_id}\(sep)#{window_index}",
            ]], target: target, identity: identity, scope: .session)
        else { return }
        let current = listed.stdoutString.split(separator: "\n").compactMap { line -> WindowPosition? in
            let fields = line.split(separator: PaneInfo.fieldSeparator, omittingEmptySubsequences: false)
            guard fields.count == 2, let index = Int(fields[1]) else { return nil }
            return WindowPosition(stableId: String(fields[0]), index: index)
        }
        guard let rollback = try? Self.windowReorderSwaps(current: current, desiredIds: desired) else { return }
        for swap in rollback {
            guard
                (try? await runWorkspaceCommand([[
                    "swap-window", "-d",
                    "-s", swap.sourceId,
                    "-t", Self.windowTarget(in: sessionName, windowIndex: "\(swap.targetIndex)"),
                ]], target: target, identity: identity, scope: .session)) != nil
            else { return }
        }
    }

    /// Lists window names for a session in window-index order.
    private func listWindowNames(in sessionName: String) async -> [String] {
        guard
            let result = try? await runTmuxCommand([
                "list-windows", "-t", Self.sessionTarget(sessionName), "-F", "#{window_name}",
            ]), result.isSuccess
        else {
            return []
        }
        return result.stdoutString
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Computes the next "terminal N" name based on existing window names.
    /// - If any existing name matches `terminal \d+`, returns `"terminal (maxN + 1)"`.
    /// - Otherwise returns `"terminal 1"`.
    package static func nextTerminalWindowName(existingNames: [String]) -> String {
        let maxTerminalNumber = existingNames.compactMap { terminalNumber(in: $0) }.max() ?? 0
        return "terminal \(maxTerminalNumber + 1)"
    }

    /// Extracts the integer N from a name of the form "terminal N".
    private static func terminalNumber(in name: String) -> Int? {
        let prefix = "terminal "
        guard name.hasPrefix(prefix) else { return nil }
        return Int(name.dropFirst(prefix.count))
    }

    /// Sends Ctrl+C to cancel the current operation in a pane
    public func sendInterrupt(_ target: String) async throws {
        _ = try await runHumanTmuxInput([
            "send-keys",
            "-t", target,
            "C-c",
        ], target: target)
    }

    /// Kills a tmux session by name.
    public func killSession(
        _ sessionName: String,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        skipArchive: Bool = false,
        archiveNote: String? = nil,
        expectedPaneIDs: [String]? = nil,
        refreshBeforePhysicalCloseCheck: (@MainActor @Sendable () async throws -> Void)? = nil,
        beforePhysicalCloseCheck: (@MainActor @Sendable () throws -> Void)? = nil
    ) async throws {
        try await closeTarget(
            .session,
            target: Self.sessionTarget(sessionName),
            expected: expectedWorkspacePane,
            skipArchive: skipArchive,
            archiveNote: archiveNote,
            expectedPaneIDs: expectedPaneIDs,
            refreshBeforePhysicalCloseCheck: refreshBeforePhysicalCloseCheck,
            beforePhysicalCloseCheck: beforePhysicalCloseCheck
        )
    }

    /// Killing the last pane also closes its window/session.
    public func killPane(
        _ paneId: String,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        expectedCreationID: UUID? = nil,
        skipArchive: Bool = false,
        archiveNote: String? = nil,
        refreshBeforePhysicalCloseCheck: (@MainActor @Sendable () async throws -> Void)? = nil,
        beforePhysicalCloseCheck: (@MainActor @Sendable () throws -> Void)? = nil,
        launchPhysicalClose: (@MainActor @Sendable (@Sendable () throws -> Void) throws -> Void)? = nil
    ) async throws {
        try await closeTarget(
            .pane,
            target: paneId,
            expected: expectedWorkspacePane,
            expectedCreationID: expectedCreationID,
            skipArchive: skipArchive,
            archiveNote: archiveNote,
            refreshBeforePhysicalCloseCheck: refreshBeforePhysicalCloseCheck,
            beforePhysicalCloseCheck: beforePhysicalCloseCheck,
            launchPhysicalClose: launchPhysicalClose
        )
    }

    /// Kills a physical window, including its links in other sessions.
    public func killWindow(
        _ windowTarget: String,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        skipArchive: Bool = false,
        archiveNote: String? = nil,
        expectedPaneCount: Int? = nil,
        expectedPaneIDs: [String]? = nil,
        refreshBeforePhysicalCloseCheck: (@MainActor @Sendable () async throws -> Void)? = nil,
        beforePhysicalCloseCheck: (@MainActor @Sendable () throws -> Void)? = nil
    ) async throws {
        try await closeTarget(
            .window,
            target: windowTarget,
            expected: expectedWorkspacePane,
            skipArchive: skipArchive,
            archiveNote: archiveNote,
            expectedPaneCount: expectedPaneCount,
            expectedPaneIDs: expectedPaneIDs,
            refreshBeforePhysicalCloseCheck: refreshBeforePhysicalCloseCheck,
            beforePhysicalCloseCheck: beforePhysicalCloseCheck
        )
    }

    package func closeTerminalTab(
        _ spec: CloseTerminalTab,
        expectedWorkspacePane: WorkspacePaneIdentity?,
        hasIndependentResources: @escaping @MainActor (UUID) -> Bool,
        refreshBeforePhysicalCloseCheck: (@MainActor @Sendable () async throws -> Void)? = nil,
        beforePhysicalCloseCheck: (@MainActor @Sendable () throws -> Void)? = nil
    ) async throws {
        if spec.scope == .pane {
            guard
                let targetPaneID = spec.paneID?.trimmingCharacters(in: .whitespacesAndNewlines),
                !targetPaneID.isEmpty,
                let expectedWorkspacePane else {
                throw WorkspaceRecoveryCloseRequest.scopeChanged
            }
            try await killPane(
                targetPaneID,
                expectedWorkspacePane: expectedWorkspacePane,
                skipArchive: spec.skipArchive == true,
                archiveNote: spec.archiveNote,
                refreshBeforePhysicalCloseCheck: refreshBeforePhysicalCloseCheck,
                beforePhysicalCloseCheck: beforePhysicalCloseCheck
            )
            return
        }
        let kind: WorkspaceRecoveryCloseRequest.Kind = spec.scope == .session ? .session : .window
        let target = Self.sessionTarget(spec.sessionName) + spec.windowID
        let request = try await workspaceCloseRequest(kind, target: target, expected: expectedWorkspacePane, tabWindowID: spec.windowID)
        let archiveRequest = TmuxCloseArchiveRequest(
            kind: kind,
            target: target,
            serverID: request.serverID,
            runtimeID: request.runtimeID,
            identity: request.identity,
            skipArchive: spec.skipArchive == true,
            archiveNote: spec.archiveNote,
            refreshBeforePhysicalCloseCheck: refreshBeforePhysicalCloseCheck,
            beforePhysicalCloseCheck: beforePhysicalCloseCheck
        )
        try await runArchiveGuardedClose(archiveRequest) { [self] beforePhysicalClose in
            try await performWorkspaceClose { [self] in
                try await refreshBeforePhysicalCloseCheck?()
                let keepsResources = request.resourceSessionID.map(hasIndependentResources) == true
                if spec.scope == .session, keepsResources {
                    throw WorkspaceRecoveryCloseRequest.scopeChanged
                }
                try beforePhysicalCloseCheck?()
                try beforePhysicalClose()
                return try await request.closedTarget(
                    runTmuxCommand(
                        request.arguments(
                            keepingResourceRoom: keepsResources,
                            requireSinglePane: spec.requireSinglePane == true,
                            expectedPaneIDs: spec.expectedPaneIDs
                        )
                    )
                )
            }
        }
        await refreshPanes()
    }

    package func workspaceCloseRequest(
        _ kind: WorkspaceRecoveryCloseRequest.Kind, target: String, expected: WorkspacePaneIdentity?, tabWindowID: String? = nil
    ) async throws -> WorkspaceRecoveryCloseRequest {
        let format = kind.captureFormat + (tabWindowID == nil ? "" : WorkspaceRecoveryCloseRequest.terminalTabContextFormat)
        let identity = try await runTmuxCommand(["display-message", "-p", "-t", target, format])
        guard identity.isSuccess else { throw TmuxError.commandFailed(message: identity.stderrString) }
        return try WorkspaceRecoveryCloseRequest(kind: kind, output: identity.stdoutString, expected: expected, tabWindowID: tabWindowID)
    }

    private func closeTarget(
        _ kind: WorkspaceRecoveryCloseRequest.Kind,
        target: String,
        expected: WorkspacePaneIdentity?,
        expectedCreationID: UUID? = nil,
        skipArchive: Bool = false,
        archiveNote: String? = nil,
        expectedPaneCount: Int? = nil,
        expectedPaneIDs: [String]? = nil,
        refreshBeforePhysicalCloseCheck: (@MainActor @Sendable () async throws -> Void)? = nil,
        beforePhysicalCloseCheck: (@MainActor @Sendable () throws -> Void)? = nil,
        launchPhysicalClose: (@MainActor @Sendable (@Sendable () throws -> Void) throws -> Void)? = nil
    ) async throws {
        if
            workspaceCloseHandler != nil
            || archiveCloseHandler != nil
            || expected != nil
            || expectedCreationID != nil
            || expectedPaneCount != nil
            || expectedPaneIDs != nil
            || refreshBeforePhysicalCloseCheck != nil
            || beforePhysicalCloseCheck != nil
            || launchPhysicalClose != nil {
            let request = try await workspaceCloseRequest(kind, target: target, expected: expected)
            let archiveRequest = TmuxCloseArchiveRequest(
                kind: kind,
                target: target,
                serverID: request.serverID,
                runtimeID: request.runtimeID,
                identity: request.identity,
                skipArchive: skipArchive,
                archiveNote: archiveNote,
                refreshBeforePhysicalCloseCheck: refreshBeforePhysicalCloseCheck,
                beforePhysicalCloseCheck: beforePhysicalCloseCheck
            )
            try await runArchiveGuardedClose(archiveRequest) { [self] beforePhysicalClose in
                try await performWorkspaceClose { [self] in
                    try await refreshBeforePhysicalCloseCheck?()
                    let closeLaunch: (@MainActor @Sendable (@Sendable () throws -> Void) throws -> Void)? =
                        if let launchPhysicalClose {
                            { start in
                                try beforePhysicalCloseCheck?()
                                try beforePhysicalClose()
                                try launchPhysicalClose(start)
                            }
                        } else {
                            nil
                        }
                    if closeLaunch == nil {
                        try beforePhysicalCloseCheck?()
                        try beforePhysicalClose()
                    }
                    return try await request.closedTarget(
                        runTmuxCommand(
                            request.arguments(
                                expectedPaneCount: expectedPaneCount,
                                expectedPaneIDs: expectedPaneIDs,
                                expectedCreationID: expectedCreationID
                            ),
                            launch: closeLaunch
                        )
                    )
                }
            }
        } else {
            let result = try await runTmuxCommand(["kill-\(kind.rawValue)", "-t", target])
            guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
        }
        await refreshPanes()
    }

    private func runArchiveGuardedClose(
        _ request: TmuxCloseArchiveRequest,
        closeOperation: @escaping TmuxArchiveCloseOperation
    ) async throws {
        if let archiveCloseHandler {
            try await archiveCloseHandler(request, closeOperation)
        } else {
            try await closeOperation { }
        }
    }

    private func performWorkspaceClose(_ operation: WorkspaceRecoveryCloseOperation) async throws {
        if let handler = workspaceCloseHandler {
            try await handler(operation)
        } else {
            _ = try await operation()
        }
    }

    // MARK: - Custom Descriptions and Colors

    /// The tmux user option key used to persist CtrlX custom descriptions.
    /// User options must be prefixed with `@`; tmux stores them on the session
    /// and any pane resolves the lookup via the session→window→pane chain.
    private static let descriptionOptionKey = "@ctrlx-description"

    /// The tmux user option key used to persist CtrlX session colors.
    /// Stored at session scope just like `descriptionOptionKey`.
    private static let colorOptionKey = "@ctrlx-color"

    /// The tmux user option key used to persist CtrlX session emoji icons.
    /// Stored at session scope just like `descriptionOptionKey`.
    private static let emojiOptionKey = "@ctrlx-emoji"

    /// The tmux user option key used to persist cross-device room pinning.
    /// Stored as `"1"` at session scope; unset when unpinned.
    private static let pinnedOptionKey = "@ctrlx-pinned"

    /// Persists the custom description for a session as a tmux user option.
    ///
    /// Writes `@ctrlx-description` at session scope so it survives app restarts
    /// (the tmux server keeps the option for the session's lifetime). Any existing
    /// window-level overrides inside the session are cleared first so the new value
    /// applies uniformly across every window — defensive against stray overrides
    /// from older versions of CtrlX or manual `tmux set-option -w` tweaks.
    /// - Parameters:
    ///   - description: The description text, or `nil` to clear the option.
    ///   - sessionName: The tmux session name.
    public func setSessionDescription(_ description: String?, for sessionName: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        try await setSessionOption(Self.descriptionOptionKey, value: description, in: sessionName, expectedWorkspacePane: expectedWorkspacePane)
    }

    /// Persists the custom color for a session as a tmux user option.
    ///
    /// Mirrors `setSessionDescription` — writes `@ctrlx-color` at session
    /// scope after sweeping any window-level overrides.
    /// - Parameters:
    ///   - color: The color, or `nil` to clear the option.
    ///   - sessionName: The tmux session name.
    public func setSessionColor(_ color: RoomColor?, for sessionName: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        try await setSessionOption(Self.colorOptionKey, value: color?.rawValue, in: sessionName, expectedWorkspacePane: expectedWorkspacePane)
    }

    /// Persists the custom emoji for a session as a tmux user option.
    ///
    /// Mirrors `setSessionDescription` — writes `@ctrlx-emoji` at session
    /// scope after sweeping any window-level overrides.
    /// - Parameters:
    ///   - emoji: The emoji string, or `nil` to clear the option.
    ///   - sessionName: The tmux session name.
    public func setSessionEmoji(_ emoji: String?, for sessionName: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        try await setSessionOption(Self.emojiOptionKey, value: emoji?.isEmpty == true ? nil : emoji, in: sessionName, expectedWorkspacePane: expectedWorkspacePane)
    }

    /// Persists the pinned state for a session as the `@ctrlx-pinned` tmux user option.
    public func setSessionPinned(_ pinned: Bool, for sessionName: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        try await setSessionOption(Self.pinnedOptionKey, value: pinned ? "1" : nil, in: sessionName, expectedWorkspacePane: expectedWorkspacePane)
    }

    private func setSessionOption(_ key: String, value: String?, in sessionName: String, expectedWorkspacePane: WorkspacePaneIdentity?) async throws {
        let target = Self.sessionTarget(sessionName)
        let windows = try await runWorkspaceCommand(
            [["list-windows", "-t", target, "-F", "#{window_index}"]],
            target: target, identity: expectedWorkspacePane, scope: .session
        )
        for index in windows.stdoutString.split(separator: "\n") {
            let windowTarget = Self.windowTarget(in: sessionName, windowIndex: String(index))
            _ = try await runWorkspaceCommand(
                [["set-option", "-wu", "-t", windowTarget, key]],
                target: windowTarget, identity: expectedWorkspacePane, scope: .session
            )
        }
        let command = if let value {
            ["set-option", "-t", target, key, value]
        } else {
            ["set-option", "-u", "-t", target, key]
        }
        _ = try await runWorkspaceCommand([command], target: target, identity: expectedWorkspacePane, scope: .session)
    }

    /// Sets a tmux session-scoped environment variable.
    ///
    /// Used by `ctrlx apply` to honor the `environment:` block in a layout
    /// config. tmux's `set-environment -t <session>` only affects new shells
    /// spawned inside the session — already-running panes keep their existing
    /// environment.
    /// - Parameters:
    ///   - sessionName: The tmux session whose environment is being modified.
    ///   - name: The environment variable name.
    ///   - value: The value to set, or `nil` to unset (`set-environment -u`).
    public func setSessionEnvironment(
        sessionName: String,
        name: String,
        value: String?,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil
    ) async throws {
        let target = Self.sessionTarget(sessionName)
        let args: [String] = if let value {
            ["set-environment", "-t", target, name, value]
        } else {
            ["set-environment", "-u", "-t", target, name]
        }
        _ = try await runWorkspaceCommand([args], target: target, identity: expectedWorkspacePane, scope: .session)
    }

    /// Applies a tmux layout (preset name or dumped layout string) to a window.
    ///
    /// Accepts the standard presets (`even-horizontal`, `tiled`, etc.) as well
    /// as dumped layout hex strings of the form `select-layout <hex>` exports.
    /// - Parameters:
    ///   - target: The tmux window target (e.g. `session:0`).
    ///   - layout: The layout name or dumped hex string.
    public func selectLayout(target: String, layout: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws {
        _ = try await runWorkspaceCommand([[
            "select-layout",
            "-t", target,
            layout,
        ]], target: target, identity: expectedWorkspacePane, scope: .window)
    }

    /// Sets a tmux option at session, window, or global scope.
    ///
    /// Mirrors `tmux set-option [-g|-w] -t <target> <name> <value>`. Used by
    /// `ctrlx apply` to pass through the `options:` blocks in a layout
    /// config. We do not validate option names — tmux is the source of truth
    /// and surfaces unknown options as a non-zero exit that we propagate.
    /// - Parameters:
    ///   - target: The tmux target (session or window) the option applies to.
    ///   - name: The option name.
    ///   - value: The option value.
    ///   - scope: The option scope (`session` or `window`). Global scope is
    ///     unsupported — CtrlX owns the tmux server.
    public enum TmuxOptionScope: Sendable {
        case session
        case window
    }

    public func setOption(
        target: String,
        name: String,
        value: String,
        scope: TmuxOptionScope,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil
    ) async throws {
        var args = ["set-option"]
        switch scope {
        case .session: break
        case .window: args.append("-w")
        }
        args.append(contentsOf: ["-t", target, name, value])
        _ = try await runWorkspaceCommand([args], target: target, identity: expectedWorkspacePane, scope: scope == .session ? .session : .window)
    }

    /// Captures the current contents of a pane as plain text (no escape sequences).
    ///
    /// Intended for scripts that need to read pane output (grep a build log,
    /// assert on a test output, wait for a specific line). Unlike `capturePane`,
    /// this omits the `-e` flag so the result is plain text suitable for grep.
    /// - Parameters:
    ///   - target: The pane target (e.g. `%3` or `session:0.0`).
    ///   - scrollback: When `true`, includes the entire scrollback history.
    /// - Returns: The captured plain-text content.
    public func capturePaneText(_ target: String, scrollback: Bool = false) async throws -> String {
        var args = ["capture-pane", "-t", target, "-p"]
        if scrollback {
            args.append("-S")
            args.append("-")
        }
        let result = try await runTmuxCommand(args)
        guard result.isSuccess else {
            // Surface tmux's stderr verbatim so scripts get an actionable message
            // (e.g. "can't find pane: %99", "no server running") instead of a
            // generic "pane not found".
            throw TmuxError.commandFailed(message: result.stderrString)
        }
        return result.stdoutString
    }

    /// Describes a process running in a tmux pane (foreground or background).
    public struct RunningProcess: Sendable {
        /// The pane index within its window (e.g., 0, 1)
        public let paneIndex: Int
        /// The process name (e.g., "python", "node", "make")
        public let name: String
        /// Whether this is the foreground process (vs a background child)
        public let isForeground: Bool
    }

    /// Known shell executables that indicate an idle pane.
    package nonisolated static let knownShells: Set = [
        "bash", "zsh", "sh", "fish", "dash", "csh", "tcsh", "ksh",
    ]

    /// Snapshot of the system process tree, built from `ps` output.
    /// Shared by `detectClaudePanes` and `runningProcesses`.
    private struct ProcessTree: Sendable {
        private let childrenOf: [String: [String]]
        private let parentOf: [String: String]
        private let names: [String: String]

        @concurrent
        package static func parse(psOutput: String) async throws -> Self {
            try Task.checkCancellation()
            return Self(psOutput: psOutput)
        }

        package init(psOutput: String) {
            var children: [String: [String]] = [:]
            var parents: [String: String] = [:]
            var processNames: [String: String] = [:]

            for line in psOutput.split(separator: "\n") {
                let cols = line.split(whereSeparator: \.isWhitespace)
                guard cols.count >= 3 else { continue }
                let pid = String(cols[0])
                let ppid = String(cols[1])
                // comm may contain path separators — take just the basename
                let comm = String(cols[cols.count - 1])
                let basename = comm.split(separator: "/").last.map(String.init) ?? comm
                children[ppid, default: []].append(pid)
                parents[pid] = ppid
                processNames[pid] = basename
            }

            self.childrenOf = children
            self.parentOf = parents
            self.names = processNames
        }

        package func processName(for pid: String) -> String? {
            names[pid]
        }

        package func tmuxServerProcessID(for pid: String) -> Int32? {
            guard
                let ppid = parentOf[pid],
                let numeric = Int32(ppid),
                numeric > 1,
                let name = names[ppid],
                name == "tmux" || name.hasPrefix("tmux:")
            else { return nil }
            return numeric
        }

        /// Tools can spawn helpers or other Agent CLIs. Only independent roots
        /// identify sessions in this pane, regardless of plugin.
        package func outermostProcesses(in candidates: Set<String>, from rootPid: String) -> Set<String> {
            guard candidates.count > 1 else { return candidates }
            var result: Set<String> = []
            var seen: Set<String> = []
            var stack = [rootPid]
            while let pid = stack.popLast() {
                guard seen.insert(pid).inserted else { continue }
                if candidates.contains(pid) {
                    result.insert(pid)
                } else {
                    stack.append(contentsOf: childrenOf[pid, default: []])
                }
            }
            return result
        }

        /// Returns all descendant PIDs of the given root (excluding the root itself).
        package func descendants(of rootPid: String) -> [String] {
            var result: [String] = []
            var seen: Set<String> = [rootPid]
            var stack = childrenOf[rootPid, default: []]
            while let pid = stack.popLast() {
                guard seen.insert(pid).inserted else { continue }
                result.append(pid)
                stack.append(contentsOf: childrenOf[pid, default: []])
            }
            return result
        }
    }

    /// Builds a `ProcessTree` from the current system state.
    private func processTree(panePIDs: Set<String>? = nil) async throws -> ProcessTree? {
        let psResult = try await ProcessRunner.$nativeProcessTreeRoots.withValue(panePIDs) {
            try await processRunner.run(
                executable: "/bin/ps",
                arguments: ["-eo", "pid,ppid,comm"],
                environment: nil,
                timeout: 5
            )
        }
        guard psResult.isSuccess else { return nil }
        return try await ProcessTree.parse(psOutput: psResult.stdoutString)
    }

    /// Detects running processes across all panes of a tmux session.
    ///
    /// Checks both the foreground command (`pane_current_command`) and background
    /// child processes (via `ps` process tree walk from `pane_pid`). A pane whose
    /// foreground command is a known shell and has no child processes is considered idle.
    ///
    /// - Parameter sessionName: The tmux session name to inspect
    /// - Returns: Array of running processes found across the session's panes
    public func runningProcesses(inSession sessionName: String) async -> [RunningProcess] {
        // list-panes -s lists all panes in the session (across all windows)
        await runningProcesses(listPanesArgs: ["-s", "-t", Self.sessionTarget(sessionName)])
    }

    /// Detects running processes across all panes of a specific tmux window.
    ///
    /// Same detection as `runningProcesses(inSession:)` but scoped to a single window.
    ///
    /// - Parameter windowTarget: The tmux window target (e.g., "session:0")
    /// - Returns: Array of running processes found across the window's panes
    public func runningProcesses(inWindow windowTarget: String) async -> [RunningProcess] {
        // list-panes without -s lists panes only in the specified window
        await runningProcesses(listPanesArgs: ["-t", windowTarget])
    }

    /// Shared implementation for detecting running processes in tmux panes.
    private func runningProcesses(listPanesArgs: [String]) async -> [RunningProcess] {
        do {
            // Joined with U+001F so a `|` in a process name (unusual but
            // permitted) can't corrupt the pid field — see
            // `PaneInfo.fieldSeparator`.
            let sep = String(PaneInfo.fieldSeparator)
            let format = "#{pane_index}\(sep)#{pane_current_command}\(sep)#{pane_pid}"
            let result = try await runTmuxCommand(
                ["list-panes"] + listPanesArgs + ["-F", format]
            )
            guard result.isSuccess else { return [] }

            struct PaneEntry {
                let paneIndex: Int
                let command: String
                let pid: String
            }

            var entries: [PaneEntry] = []
            for line in result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n") {
                let parts = line.split(separator: PaneInfo.fieldSeparator, maxSplits: 2)
                guard parts.count == 3, let index = Int(parts[0]) else { continue }
                entries.append(PaneEntry(paneIndex: index, command: String(parts[1]), pid: String(parts[2])))
            }

            guard !entries.isEmpty else { return [] }

            let tree = try await processTree(panePIDs: Set(entries.map(\.pid)))
            guard let tree else { return [] }

            var running: [RunningProcess] = []

            for entry in entries {
                let isShell = Self.knownShells.contains(entry.command)

                // If foreground process is not a shell, it's a running process
                if !isShell {
                    running.append(RunningProcess(
                        paneIndex: entry.paneIndex,
                        name: entry.command,
                        isForeground: true
                    ))
                }

                // Walk the process tree from the pane's shell PID to find background children.
                let descendants = tree.descendants(of: entry.pid)
                for pid in descendants {
                    if let name = tree.processName(for: pid), !Self.knownShells.contains(name) {
                        // Skip the foreground process — already counted above
                        if !isShell && name == entry.command {
                            continue
                        }
                        running.append(RunningProcess(
                            paneIndex: entry.paneIndex,
                            name: name,
                            isForeground: false
                        ))
                    }
                }
            }

            return running
        } catch {
            logger.warning("runningProcesses failed: \(error)")
            return []
        }
    }

    /// Gets the pane ID for a target
    public func getPaneId(_ target: String) async throws -> String {
        let result = try await runTmuxCommand([
            "display-message",
            "-t", target,
            "-p", "#{pane_id}",
        ])

        guard result.isSuccess else {
            throw TmuxError.invalidPane(target: target)
        }

        return result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Session Creation

    /// Forces the server-wide tmux options needed for high-fidelity passthrough to
    /// apps like Claude Code, so users don't need to add these lines to their
    /// `~/.tmux.conf`:
    ///  - `extended-keys on` + the `xterm*:extkeys` feature so modified keys
    ///    (notably Shift+Enter) round-trip cleanly.
    ///  - the `xterm*:RGB` feature so 24-bit color (advertised to agents via
    ///    `COLORTERM=truecolor`) reaches the mirror instead of being quantized to
    ///    256 colors.
    ///
    /// `extended-keys` is a scalar so re-setting it is harmless. `terminal-features`
    /// is a list option and tmux's `-a` appends without deduping, so we read the
    /// current value first and only append a feature if it isn't already present —
    /// otherwise the value would grow into `…,xterm*:extkeys,xterm*:extkeys,…` over
    /// a long-running server.
    private func applyTerminalFeatureOptions() async {
        _ = try? await runTmuxCommand(["set-option", "-s", "extended-keys", "on"])

        let current = (try? await runTmuxCommand(["show-options", "-sv", "terminal-features"]))?
            .stdoutString
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !current.contains("xterm*:extkeys") {
            _ = try? await runTmuxCommand([
                "set-option", "-sa", "terminal-features", "xterm*:extkeys",
            ])
        }
        if !current.contains("xterm*:RGB") {
            _ = try? await runTmuxCommand([
                "set-option", "-sa", "terminal-features", "xterm*:RGB",
            ])
        }
    }

    public struct CreatedRoom: Sendable {
        public let sessionName: String
        public let paneId: String
        public let serverID: String
        public let created: Bool

        public init(sessionName: String, paneId: String, serverID: String, created: Bool = true) {
            self.sessionName = sessionName
            self.paneId = paneId
            self.serverID = serverID
            self.created = created
        }
    }

    /// Creates a new tmux session with the specified name and dimensions.
    /// If a session with the given name already exists, appends a number suffix.
    /// - Parameters:
    ///   - baseName: The desired base name for the session
    ///   - width: Terminal width in columns
    ///   - height: Terminal height in rows
    ///   - extraEnvironment: Additional `KEY=VALUE` strings to set on the session
    ///     via `-e`, on top of `terminalEnvironmentVars`.
    ///   - launchPayload: Base64 Agent script delivered through tmux stdin and
    ///     consumed by the target pane before the Agent starts.
    ///   - firstWindowName: Name for the first window. The explicit name also
    ///     disables tmux's automatic-rename so the tab doesn't track the
    ///     running command.
    /// Returns the physical tmux incarnation along with the created session.
    /// Creates a new pane inside the Host's lightweight single-directory backing tmux session
    /// for `workingDirectory` (reusing an existing single-directory session for the exact same
    /// canonicalized path while keeping distinct Git worktrees and legacy multi-directory
    /// sessions isolated). Serialized per canonical path via `directoryCoordinator` to prevent
    /// concurrent launches from creating duplicate backing sessions.
    public func createOrReuseDirectoryPane(
        workingDirectory: String?,
        preferredBaseName: String? = nil,
        width: Int = 120,
        height: Int = 40,
        runCommand: String? = nil,
        extraEnvironment: [String] = [],
        launchPayload: String? = nil,
        firstWindowName: String = "terminal 1",
        firstWindowTitleOrigin: TmuxWindowTitleOrigin = .automaticDefault,
        creationID: UUID? = nil,
        sessionOptions: [String: String] = [:],
        expectedSourcePaneID: String? = nil,
        expectedSourceIdentity: WorkspacePaneIdentity? = nil,
        promptLaunch: AgentPromptLaunchContext? = nil,
        beforeCreate: (@Sendable () async throws -> Void)? = nil
    ) async throws -> CreatedRoom {
        let canonicalPath = HostDirectoryPath.canonicalize(workingDirectory)
        let baseName: String = if let preferred = preferredBaseName?.trimmingCharacters(in: .whitespacesAndNewlines), !preferred.isEmpty {
            preferred
        } else {
            HostDirectoryPath.defaultSessionBaseName(for: canonicalPath)
        }
        return try await directoryCoordinator.withDirectoryLock(canonicalPath: canonicalPath) { @MainActor in
            await self.refreshPanes()
            let recent = await self.directoryCoordinator.recentSession(for: canonicalPath)
            if
                let existing = HostDirectoryCoordinator.matchingSingleDirectorySession(
                    for: canonicalPath,
                    panes: self.panes,
                    resourceRooms: self.resourceRooms,
                    recentSession: recent
                ) {
                let hasLivePanes = self.panes.contains { $0.sessionName == existing.sessionName }
                let existingResourceID: UUID? = hasLivePanes
                    ? nil
                    : self.resourceRooms.first(where: { $0.id == existing.sessionID && $0.name == existing.sessionName })?.id
                var canReuse = true
                if !hasLivePanes, existingResourceID == nil {
                    // Only skip reuse BEFORE invoking creation when a stale `recent` entry has no
                    // live tmux session and no retained resource room. Never retry after `newWindow`
                    // or `createSession` has started, so post-launch confirmation errors cannot
                    // launch the Agent twice.
                    if !(await self.sessionExists(named: existing.sessionName)) {
                        await self.directoryCoordinator.clearRecentSession(named: existing.sessionName)
                        canReuse = false
                    }
                }
                if canReuse {
                    if !hasLivePanes, let existingResourceID {
                        let created = try await self.createSession(
                            baseName: existing.sessionName,
                            width: width,
                            height: height,
                            workingDirectory: canonicalPath,
                            runCommand: runCommand,
                            extraEnvironment: extraEnvironment,
                            launchPayload: launchPayload,
                            firstWindowName: firstWindowName,
                            firstWindowTitleOrigin: firstWindowTitleOrigin,
                            resourceSessionID: existingResourceID,
                            creationID: creationID,
                            expectedSourcePaneID: expectedSourcePaneID,
                            expectedSourceIdentity: expectedSourceIdentity,
                            promptLaunch: promptLaunch,
                            beforeCreate: beforeCreate
                        )
                        let resolvedSessionID = self.panes.first(where: { $0.paneId == created.paneId })?.workspaceIdentity?.sessionID
                            ?? existingResourceID
                        await self.directoryCoordinator.recordCreatedSession(
                            HostDirectorySession(
                                sessionName: created.sessionName,
                                sessionID: resolvedSessionID,
                                canonicalPath: canonicalPath
                            )
                        )
                        return CreatedRoom(
                            sessionName: created.sessionName,
                            paneId: created.paneId,
                            serverID: created.serverID,
                            created: false
                        )
                    }
                    let paneId = try await self.newWindow(
                        sessionName: existing.sessionName,
                        workingDirectory: canonicalPath,
                        windowName: firstWindowName,
                        titleOrigin: firstWindowTitleOrigin,
                        runCommand: runCommand,
                        extraEnvironment: extraEnvironment,
                        launchPayload: launchPayload,
                        expectedSourcePaneID: expectedSourcePaneID,
                        expectedSourceIdentity: expectedSourceIdentity,
                        resourceSessionID: existingResourceID,
                        creationID: creationID,
                        promptLaunch: promptLaunch,
                        beforeCreate: beforeCreate
                    )
                    var serverID = self.panes.first(where: { $0.paneId == paneId })?.tmuxServerID
                        ?? self.panes.first(where: { $0.sessionName == existing.sessionName })?.tmuxServerID
                        ?? ""
                    var resolvedSessionID = self.panes.first(where: { $0.paneId == paneId })?.workspaceIdentity?.sessionID
                        ?? existing.sessionID
                    if serverID.isEmpty, let captured = try? await self.captureWorkspacePane(target: paneId) {
                        serverID = captured.identity.serverID
                        resolvedSessionID = captured.identity.sessionID
                    }
                    await self.directoryCoordinator.recordCreatedSession(
                        HostDirectorySession(
                            sessionName: existing.sessionName,
                            sessionID: resolvedSessionID,
                            canonicalPath: canonicalPath
                        )
                    )
                    return CreatedRoom(
                        sessionName: existing.sessionName,
                        paneId: paneId,
                        serverID: serverID,
                        created: false
                    )
                }
            }

            var mergedOptions = sessionOptions
            if mergedOptions[HostDirectoryPath.sessionOptionName] == nil, mergedOptions[WorkspaceTmuxRecovery.orbieHostKey] == nil {
                mergedOptions[HostDirectoryPath.sessionOptionName] = canonicalPath
            }
            let created = try await self.createSession(
                baseName: baseName,
                width: width,
                height: height,
                workingDirectory: canonicalPath,
                runCommand: runCommand,
                extraEnvironment: extraEnvironment,
                launchPayload: launchPayload,
                firstWindowName: firstWindowName,
                firstWindowTitleOrigin: firstWindowTitleOrigin,
                creationID: creationID,
                sessionOptions: mergedOptions,
                expectedSourcePaneID: expectedSourcePaneID,
                expectedSourceIdentity: expectedSourceIdentity,
                promptLaunch: promptLaunch,
                beforeCreate: beforeCreate
            )
            let createdSessionID = self.panes.first(where: { $0.paneId == created.paneId })?.workspaceIdentity?.sessionID
            await self.directoryCoordinator.recordCreatedSession(
                HostDirectorySession(
                    sessionName: created.sessionName,
                    sessionID: createdSessionID,
                    canonicalPath: canonicalPath
                )
            )
            return created
        }
    }

    public func createSession(
        baseName: String,
        width: Int,
        height: Int,
        workingDirectory: String? = nil,
        runCommand: String? = nil,
        extraEnvironment: [String] = [],
        launchPayload: String? = nil,
        firstWindowName: String = "terminal 1",
        firstWindowTitleOrigin: TmuxWindowTitleOrigin = .automaticDefault,
        resourceSessionID: UUID? = nil,
        restoredRoomID: UUID? = nil,
        creationID: UUID? = nil,
        sessionOptions: [String: String] = [:],
        expectedSourcePaneID: String? = nil,
        expectedSourceIdentity: WorkspacePaneIdentity? = nil,
        reuseIfExists: Bool = false,
        promptLaunch: AgentPromptLaunchContext? = nil,
        beforeCreate: (@Sendable () async throws -> Void)? = nil
    ) async throws -> CreatedRoom {
        // Get existing session names
        let existingNames = await getExistingSessionNames()

        if let resourceSessionID {
            guard resourceRooms.contains(where: { $0.id == resourceSessionID && $0.name == baseName }), !existingNames.contains(baseName) else {
                throw TmuxError.commandFailed(message: "The room changed while opening the terminal. Refresh and try again.")
            }
        }
        let canonicalBase = Self.sanitizedSessionBaseName(baseName)
        if reuseIfExists, resourceSessionID == nil, existingNames.contains(canonicalBase) {
            let existing = try await captureWorkspacePane(target: Self.sessionTarget(canonicalBase))
            return CreatedRoom(
                sessionName: canonicalBase,
                paneId: existing.info.paneId,
                serverID: existing.identity.serverID,
                created: false
            )
        }
        // Find a unique name unless `reuseIfExists` requires atomic create-or-reuse
        // on the canonical name without auto-suffixing (R08).
        // When restoring a hidden Room, also avoid names held by active resource-only
        // Rooms with a different UUID so distinct Rooms are never merged.
        let occupiedNames: Set<String> = if let restoredRoomID {
            existingNames.union(resourceRooms.filter { $0.id != restoredRoomID }.map(\.name))
        } else {
            existingNames
        }
        let sessionName: String = if resourceSessionID != nil {
            baseName
        } else if reuseIfExists {
            canonicalBase
        } else {
            findUniqueSessionName(baseName: baseName, existingNames: occupiedNames)
        }

        // Build command arguments
        // -d: detached, -x: width, -y: height, -c: working directory
        // -e: set environment variables (suppress oh-my-zsh update prompts)
        // -n: name the first window up front so the tab doesn't briefly show
        //     the shell command name before we rename it
        let allEnvironmentVars = terminalEnvironmentVars + extraEnvironment
        // Chain `set-environment -gu NO_COLOR ; set-option … ; new-session …`
        // in one tmux invocation. A CtrlX app launched from an agent shell may
        // inherit NO_COLOR; when this invocation starts a fresh tmux server, that
        // value otherwise enters the server's global environment and disables
        // color in every child TUI. Remove only the inherited global value here —
        // a user's shell startup files can still deliberately export NO_COLOR.
        //
        // The options must also be installed *before* `new-session` so the first
        // pane uses them. `default-terminal` pins TERM to a 256-color entry;
        // `screen-256color` is chosen over `tmux-256color` because the latter's
        // terminfo entry is missing on some macOS installs. Every operation is
        // idempotent, so the same sequence is safe against an existing server.
        var commands = [
            ["set-environment", "-gu", "NO_COLOR"],
            ["set-option", "-g", "default-terminal", "screen-256color"],
            ["set-option", "-g", "default-command", defaultCommandWrapper],
        ]
        var args = [
            "new-session",
            "-d", "-P", "-F", TmuxCreatedPane.format,
            "-s", sessionName,
            "-n", Self.literalWindowName(firstWindowName),
            "-x", String(width),
            "-y", String(height),
        ] + allEnvironmentVars.flatMap { ["-e", $0] }

        // Add working directory if specified
        if let workingDirectory, !workingDirectory.isEmpty {
            args.append(contentsOf: ["-c", workingDirectory])
        }

        if let command = await instrumentedShellCommand() {
            args.append(command)
        }
        commands.append(args)

        if let resourceSessionID {
            guard let resource = resourceRooms.first(where: { $0.id == resourceSessionID && $0.name == sessionName }) else {
                throw TmuxError.commandFailed(message: "The resource session closed while preparing the terminal.")
            }
            commands.append(["set-option", "-t", Self.sessionTarget(sessionName), WorkspaceTmuxRecovery.sessionKey, resourceSessionID.uuidString])
            if resource.isPinned == true, sessionOptions[Self.pinnedOptionKey] == nil {
                commands.append(["set-option", "-t", Self.sessionTarget(sessionName), Self.pinnedOptionKey, "1"])
            }
        } else if let restoredRoomID {
            // Restore the hidden Room's original stable UUID even if another active Room
            // now uses the same name (findUniqueSessionName avoids merging them).
            commands.append(["set-option", "-t", Self.sessionTarget(sessionName), WorkspaceTmuxRecovery.sessionKey, restoredRoomID.uuidString])
        }
        if let creationID {
            commands.append(["set-option", "-p", "-t", Self.sessionTarget(sessionName), "@ctrlx-creation-id", creationID.uuidString])
        }
        switch firstWindowTitleOrigin {
        case .automaticDefault:
            break
        case .automaticFollowing:
            if !firstWindowName.isEmpty {
                commands.append(["set-option", "-w", "-t", Self.sessionTarget(sessionName), Self.autoTitleOptionKey, firstWindowName])
            }
        case .explicitManual:
            commands.append(["set-option", "-w", "-t", Self.sessionTarget(sessionName), Self.manualTitleOptionKey, "1"])
        }
        var effectiveSessionOptions = sessionOptions
        if
            effectiveSessionOptions[HostDirectoryPath.sessionOptionName] == nil,
            effectiveSessionOptions[WorkspaceTmuxRecovery.orbieHostKey] == nil,
            let workingDirectory,
            !workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            effectiveSessionOptions[HostDirectoryPath.sessionOptionName] = HostDirectoryPath.canonicalize(workingDirectory)
        }
        for (key, value) in effectiveSessionOptions.sorted(by: { $0.key < $1.key }) {
            commands.append(["set-option", "-t", Self.sessionTarget(sessionName), key, value])
        }
        // Create the session with specified dimensions
        var arguments: [String]
        if let expectedSourcePaneID {
            guard let identity = expectedSourceIdentity else { throw TmuxError.commandFailed(message: "The Fork source identity is unavailable.") }
            arguments = try WorkspaceTerminalInputGuard.arguments(target: expectedSourcePaneID, identity: identity, commands: commands)
        } else {
            arguments = commands.enumerated().flatMap { ($0.offset == 0 ? [] : [";"]) + $0.element }
        }
        if let owner = sessionOptions[WorkspaceTmuxRecovery.orbieHostKey] {
            guard let hostID = UUID(uuidString: owner) else { throw TmuxError.commandFailed(message: "The Orbie Host identity is invalid.") }
            arguments = OrbieSessionOwnership.guarding(arguments, hostID: hostID, startServer: true)
        }
        let created: TmuxCreatedPane
        do {
            try await beforeCreate?()
            created = try await runPaneCreation(arguments, guardedFork: creationID != nil && expectedSourcePaneID != nil)
        } catch {
            if
                reuseIfExists, resourceSessionID == nil,
                error.localizedDescription.localizedCaseInsensitiveContains("duplicate session"),
                await getExistingSessionNames().contains(sessionName) {
                let existing = try await captureWorkspacePane(target: Self.sessionTarget(sessionName))
                return CreatedRoom(
                    sessionName: sessionName,
                    paneId: existing.info.paneId,
                    serverID: existing.identity.serverID,
                    created: false
                )
            }
            throw error
        }

        // Apply server-wide options required for extended-key and truecolor
        // passthrough so Shift+Enter (and other modified keys) and 24-bit color
        // reach apps like Claude Code without the user editing ~/.tmux.conf.
        // Server options are global and idempotent — re-running on each session
        // create is harmless and additive (`-a` appends to the terminal-features
        // list).
        await applyTerminalFeatureOptions()

        let paneId = created.paneID

        let didAttemptLaunch = OSAllocatedUnfairLock(initialState: false)
        let launchAttempted = { didAttemptLaunch.withLock { $0 } }
        do {
            if let resourceSessionID, !resourceRooms.contains(where: { $0.id == resourceSessionID }) {
                throw TmuxError.commandFailed(message: "The resource session closed while opening the terminal.")
            }
            try await beforeCreate?()
            try await setLaunchPayload(launchPayload, paneID: created.paneID)
            try await runInitialCommand(
                runCommand,
                in: created,
                promptLaunch: promptLaunch,
                beforeLaunch: beforeCreate,
                onBeforeSendKeys: { didAttemptLaunch.withLock { $0 = true } }
            )
            await refreshPanes()
            try await runCreatedPaneCommand([["display-message", "-p", "-t", paneId, "#{pane_id}"]], created: created)
            if let resourceSessionID, !resourceRooms.contains(where: { $0.id == resourceSessionID }) {
                throw TmuxError.commandFailed(message: "The resource session closed while opening the terminal.")
            }
        } catch is CancellationError where !launchAttempted() && beforeCreate != nil && creationID != nil {
            if let creationID {
                await retireUnlaunchedPane(created, creationID: creationID)
            }
            throw CancellationError()
        } catch {
            if !launchAttempted() {
                if beforeCreate != nil, let creationID {
                    await retireUnlaunchedPane(created, creationID: creationID)
                    throw error
                }
                await clearLaunchPayload(paneID: created.paneID)
            }
            if let resourceSessionID, !resourceRooms.contains(where: { $0.id == resourceSessionID }) {
                do { try await runCreatedPaneCommand([["kill-window", "-t", paneId]], created: created) }
                catch { logger.warning("Could not retire the terminal created for a closed resource session: \(error)") }
            }
            throw error
        }

        return CreatedRoom(sessionName: sessionName, paneId: paneId, serverID: created.serverID)
    }

    private func runPaneCreation(_ arguments: [String], guardedFork: Bool) async throws -> TmuxCreatedPane {
        let result = try await runTmuxCommand(arguments)
        guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
        let output = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only the guard's exclusive rejection branch proves that new-window
        // or new-session did not run. Missing or mixed replies are ambiguous.
        if guardedFork, !result.outputTruncated, output == WorkspaceTerminalInputGuard.rejection || output == OrbieSessionOwnership.rejection {
            throw OrbieSessionPlacement.NotStarted(reason: "The Fork source or destination changed before terminal creation.")
        }
        try OrbieSessionOwnership.validate(output: output)
        try WorkspaceTerminalInputGuard.validate(output: output)
        return try TmuxCreatedPane(output: output)
    }

    /// Both new sessions and agent windows must retain plugin arguments/env,
    /// shell aliases and the explicit VISUAL override without duplicating it.
    private func runInitialCommand(
        _ runCommand: String?,
        in created: TmuxCreatedPane,
        promptLaunch: AgentPromptLaunchContext? = nil,
        beforeLaunch: (@Sendable () async throws -> Void)? = nil,
        onBeforeSendKeys: (@Sendable () -> Void)? = nil
    ) async throws {
        let paneId = created.paneID
        if let runCommand, !runCommand.isEmpty {
            var promptScope: (
                workspace: WorkspacePaneIdentity,
                directory: String,
                claim: AgentWorkflowInputGate.Claim,
                pluginID: String?,
                folderTrust: AgentPromptFolderTrust?
            )?
            if onAgentPromptLaunch != nil, let gate = workflowInputGate {
                let claim = gate.claim(paneID: paneId)
                do {
                    let pane = try await captureWorkspacePane(target: paneId, expectedServerID: created.serverID)
                    // Bind directory authorization to the authoritative launch intent, never
                    // to `pane.info.currentPath` which shell rc scripts can change.
                    let directory = promptLaunch?.directory ?? pane.info.currentPath
                    let folderTrust: AgentPromptFolderTrust? = if let promptLaunch {
                        await preparePromptFolderTrust?(promptLaunch, pane.identity, paneId)
                    } else {
                        nil
                    }
                    promptScope = (pane.identity, directory, claim, promptLaunch?.pluginID, folderTrust)
                } catch {
                    logger.notice("Could not watch startup prompts for the new terminal: \(error.localizedDescription)")
                }
            }
            try await beforeLaunch?()
            // App-launched agents are typed into a login shell that has already
            // sourced the user's rc files — so when the override is active we
            // chain `export VISUAL=…` onto the same line (issue #591 §5) rather
            // than relying on the new-pane injector, which would see the agent
            // (not a shell) as `pane_current_command` and skip the pane. The
            // chained form runs the command through the shell, so aliases /
            // functions for the agent still resolve.
            let line = overrideCommandPrefix().map { "\($0); \(runCommand)" } ?? runCommand
            try await runCreatedPaneCommand(
                [["send-keys", "-t", paneId, line, "Enter"]],
                created: created,
                onBeforeSpawn: onBeforeSendKeys
            )
            if let promptScope {
                onAgentPromptLaunch?(
                    promptScope.workspace,
                    promptScope.directory,
                    promptScope.claim,
                    nil,
                    promptScope.pluginID,
                    promptScope.folderTrust
                )
            }
            // The override is now asserted on this pane's command line; mark it so
            // the new-pane injector never also types into it.
            if overrideVisualInShellPanes {
                injectedOverridePaneIds.insert(paneId)
            }
        }
    }

    /// The `export VISUAL=…` statement to chain ahead of an app-launched command
    /// when the override is active, or nil when it isn't (or the shell/CLI is
    /// unknown). Uses the user's login shell to pick the right syntax.
    private func overrideCommandPrefix() -> String? {
        guard overrideVisualInShellPanes, let ctrlxVisualValue else { return nil }
        return EditorOverride.injectionCommand(visualValue: ctrlxVisualValue, shell: Self.userShellPath)
    }

    // MARK: - Editor Override (issue #591)

    /// Probes whether CtrlX's `$VISUAL` survives the user's rc files
    /// (issue #591 §1). Creates a detached probe session on the app-owned tmux
    /// server with `-e VISUAL=<sentinel>` and the normal `default-command`
    /// wrapper (real pty, real env, real startup), types a `printf` that echoes
    /// the resolved `$VISUAL` at the first prompt, polls `capture-pane` for the
    /// marker, then kills the session.
    ///
    /// - Sentinel intact → `.intact` (no conflict; never show the dialog).
    /// - Anything else (overridden or unset) → `.conflict` with the user's value.
    /// - No bundled CLI, an unknown shell that can't run the probe, or a timeout
    ///   → `.skipped` (treated as no-conflict).
    public func probeVisualConflict() async -> VisualProbeResult {
        // Nothing to fight over without the bundled CLI driving `$VISUAL`.
        guard editorCLIPath != nil else { return .skipped }
        guard !isProbingVisualConflict else { return .skipped }
        isProbingVisualConflict = true
        defer { isProbingVisualConflict = false }

        let sessionName = EditorOverride.probeSessionPrefix
        let target = Self.sessionTarget(sessionName)

        // Kill any probe session left behind by a crash mid-probe before reusing
        // the fixed name.
        _ = try? await runTmuxCommand(["kill-session", "-t", target])

        // Faithful pane env: the normal vars, but with the sentinel standing in
        // for the editor `$VISUAL` (that's the value we're testing for survival).
        var env = Self.baseEnvironmentVars
        if let apiSocketPath {
            env.append("CTRLX_SOCKET=\(apiSocketPath)")
        }
        if let zdotDirOverride {
            env.append("ZDOTDIR=\(zdotDirOverride)")
        }
        env.append("VISUAL=\(EditorOverride.probeSentinel)")

        // A wide pane keeps the typed `printf` command on one row so its echo
        // can't wrap into a line that starts with the marker.
        var args = [
            "set-environment", "-gu", "NO_COLOR",
            ";",
            "set-option", "-g", "default-command", defaultCommandWrapper,
            ";",
            "new-session",
            "-d",
            "-s", sessionName,
            "-x", "200",
            "-y", "50",
        ] + env.flatMap { ["-e", $0] }
        args.append(contentsOf: ["-c", FileManager.default.homeDirectoryForCurrentUser.path])

        guard let created = try? await runTmuxCommand(args), created.isSuccess else {
            logger.warning("VISUAL probe: failed to create probe session")
            return .skipped
        }

        // Type the marker command; the bytes buffer in the tty and execute after
        // all rc files, at the first prompt.
        _ = try? await runTmuxCommand(["send-keys", "-t", target, EditorOverride.probeCommand, "Enter"])

        // Poll capture-pane for the marker (≈10s budget).
        var outcome: VisualProbeResult = .skipped
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(250))
            guard
                let capture = try? await runTmuxCommand(["capture-pane", "-t", target, "-p"]),
                capture.isSuccess
            else { continue }
            if let parsed = EditorOverride.parseProbeOutput(capture.stdoutString) {
                outcome = parsed
                break
            }
        }

        _ = try? await runTmuxCommand(["kill-session", "-t", target])
        logger.info("VISUAL probe result: \(String(describing: outcome))")
        return outcome
    }

    /// Injects the override into every current shell pane we haven't typed into
    /// yet (issue #591 §5). Called when the user turns the override on, so panes
    /// that already exist pick it up immediately; new panes are handled by
    /// `refreshPanes`.
    public func injectVisualOverrideIntoExistingShellPanes() async {
        await injectOverrideIntoEligibleShellPanes()
    }

    /// Forgets which panes have been injected, so flipping the override off and
    /// back on re-injects current panes.
    public func clearInjectedOverrideTracking() {
        injectedOverridePaneIds.removeAll()
    }

    /// Types `export VISUAL='<editor> edit'` (or the fish equivalent) into each
    /// known-shell pane not yet injected, recording it so a pane is typed into at
    /// most once. Non-shell panes (a direct-command agent) are skipped — they
    /// never ran rc files, so their inherited `-e VISUAL` is already correct, and
    /// typing into a running program would corrupt its input.
    private func injectOverrideIntoEligibleShellPanes() async {
        guard overrideVisualInShellPanes, let ctrlxVisualValue else { return }

        // Bound the dedup set to live panes so it can't grow without limit.
        let livePaneIds = Set(panes.map(\.paneId))
        injectedOverridePaneIds.formIntersection(livePaneIds)

        for pane in panes {
            guard !injectedOverridePaneIds.contains(pane.paneId) else { continue }
            guard
                let command = EditorOverride.injectionCommand(
                    visualValue: ctrlxVisualValue,
                    shell: pane.command
                )
            else { continue }
            // Record before awaiting so an overlapping invocation skips this pane.
            injectedOverridePaneIds.insert(pane.paneId)
            do {
                try await sendKeys(pane.paneId, keys: command, literal: true)
                try await sendKeys(pane.paneId, keys: "Enter")
            } catch {
                logger.warning("VISUAL override injection failed for \(pane.paneId): \(error)")
                injectedOverridePaneIds.remove(pane.paneId)
            }
        }
    }

    /// Returns `true` when a tmux session with the given name currently exists.
    /// Uses tmux as the source of truth so the answer is correct even when the
    /// in-memory `panes` array hasn't been refreshed yet.
    public func sessionExists(named name: String) async -> Bool {
        await getExistingSessionNames().contains(name)
    }

    /// Gets all existing session names
    private func getExistingSessionNames() async -> Set<String> {
        guard
            let result = try? await runTmuxCommand(["list-sessions", "-F", "#{session_name}"]),
            result.isSuccess
        else {
            return []
        }

        let names = result.stdoutString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n")
            .map(String.init)

        return Set(names)
    }

    /// Sanitizes a requested room name into tmux's valid session-name alphabet
    /// (tmux disallows `:` and `.`). Shared across creation and `--if-missing`
    /// lookups so duplicate checks always match the actual tmux session name (R08).
    public nonisolated static func sanitizedSessionBaseName(_ baseName: String) -> String {
        baseName
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: ".", with: "-")
    }

    /// Finds a unique session name by appending numbers if needed
    private func findUniqueSessionName(baseName: String, existingNames: Set<String>) -> String {
        let sanitized = Self.sanitizedSessionBaseName(baseName)

        if !existingNames.contains(sanitized) {
            return sanitized
        }

        // Find the next available number
        var counter = 2
        while existingNames.contains("\(sanitized)-\(counter)") {
            counter += 1
        }

        return "\(sanitized)-\(counter)"
    }

    // MARK: - Private Helpers

    /// Wraps a session name in tmux's exact-match target syntax (`=<name>:`).
    ///
    /// tmux's `-t <name>` parser falls back to prefix and substring matching
    /// when no exact match is found — and in tmux 3.6 it picks an alphabetic
    /// candidate even when an exact match exists, so `-t terminal` can resolve
    /// to a session named `terminal-2`. The `=` prefix forces an exact
    /// session-name match; the trailing `:` disambiguates the target as a
    /// session (rather than a window or pane) so `set-option`, `list-windows`,
    /// etc. resolve to the right scope.
    package static func sessionTarget(_ sessionName: String) -> String {
        "=\(sessionName):"
    }

    /// Window target inside a specific session, using exact-match session
    /// resolution. See `sessionTarget(_:)` for why this is necessary.
    private static func windowTarget(in sessionName: String, windowIndex: String) -> String {
        "=\(sessionName):\(windowIndex)"
    }

    package nonisolated func runTmuxCommand(
        _ arguments: [String],
        launch: (@MainActor @Sendable (@Sendable () throws -> Void) throws -> Void)? = nil,
        allowCancelled: Bool = false,
        onBeforeSpawn: (@Sendable () -> Void)? = nil
    ) async throws -> ProcessResult {
        if !allowCancelled {
            try Task.checkCancellation()
        }
        let configuration = commandConfiguration.withLock { $0 }
        var args = arguments

        // Use one configuration snapshot across a concurrent settings update.
        if let socket = configuration.socket {
            args = ["-S", socket] + args
        }

        onBeforeSpawn?()
        if let launch {
            return try await processRunner.runWithLaunch(
                executable: configuration.path, arguments: args, environment: ["TMUX": "", "TMUX_PANE": ""], timeout: nil, launch: launch
            )
        }

        return try await processRunner.run(
            executable: configuration.path,
            arguments: args,
            // The Mac app process can inherit `TMUX` / `TMUX_PANE` from the
            // launching shell when started by hand from a tmux pane. tmux uses
            // these to bias `-t <name>` target parsing — for session-scoped
            // options it reinterprets the target as a window in the current
            // pane's session, so e.g. `set-option -t terminal @ctrlx-color
            // red` ends up writing to the *current* session whenever a window
            // there has a name starting with "terminal". Force them empty for
            // every subprocess invocation since the Mac app is not actually
            // running inside a tmux pane.
            environment: ["TMUX": "", "TMUX_PANE": ""],
            timeout: nil
        )
    }

    /// Installs the per-pane Agent script through tmux's stdin so its contents
    /// never appear in a tmux client's process arguments or another pane.
    private func setLaunchPayload(_ payload: String?, paneID: String) async throws {
        guard let payload else { return }
        let command = ["set-option", "-p", "-t", paneID, RoomLaunchPreparation.launchPayloadOption, payload]
            .map(\.posixSingleQuoted).joined(separator: " ")
        var arguments = ["source-file", "-"]
        if let socketPath {
            arguments = ["-S", socketPath] + arguments
        }
        let result = try await processRunner.runWithInput(
            executable: tmuxPath,
            arguments: arguments,
            environment: ["TMUX": "", "TMUX_PANE": ""],
            timeout: nil,
            input: Data((command + "\n").utf8)
        )
        guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
    }

    private func clearLaunchPayload(paneID: String) async {
        _ = try? await runTmuxCommand([
            "set-option", "-pu", "-t", paneID, RoomLaunchPreparation.launchPayloadOption,
        ], allowCancelled: true)
    }

    /// Safely retires a newly created workflow pane before any Agent command has been
    /// dispatched. Uses pane-level `kill-pane` guarded by both tmux server identity and
    /// `@ctrlx-creation-id` so sibling panes split into the same window are never closed,
    /// and executes with `allowCancelled: true` so Host shutdown cancellation still cleans up.
    private func retireUnlaunchedPane(_ created: TmuxCreatedPane, creationID: UUID) async {
        let paneId = created.paneID
        let creationCondition = "#{==:#{@ctrlx-creation-id},\(creationID.uuidString)}"
        do {
            try await runCreatedPaneCommand(
                [
                    ["set-option", "-pu", "-t", paneId, RoomLaunchPreparation.launchPayloadOption],
                    ["kill-pane", "-t", paneId],
                ],
                created: created,
                extraCondition: creationCondition,
                allowCancelled: true
            )
        } catch {
            logger.warning("Could not retire unlaunched workflow pane \(paneId): \(error)")
        }
    }
}

/// Authoritative geometry committed by one guarded Fit operation.
package struct CommittedTerminalFit: Sendable {
    package let panes: [FittedTerminalPane]
    package let changed: Bool
}

public struct FittedTerminalPane: Sendable {
    package let serverID: String
    package let paneID: String
    package let width: Int
    package let height: Int

    package init(line: String) throws {
        let fields = line.components(separatedBy: "\t")
        guard
            fields.count == 4, fields[1].hasPrefix("%"),
            let width = Int(fields[2]), width > 0, let height = Int(fields[3]), height > 0 else {
            throw TmuxError.commandFailed(message: "Terminal resized but its dimensions could not be verified. Check the tab before retrying.")
        }
        self.serverID = fields[0]
        self.paneID = fields[1]
        self.width = width
        self.height = height
    }
}

/// Preserve Dependencies' creation scope and per-operation overrides off MainActor.
private struct TmuxProcessDependencies: Sendable {
    @Dependency(ProcessRunner.self) package var runner
}
