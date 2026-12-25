import CtrlxNetworking
import Foundation

// MARK: - PluginCore

/// The agent-specific contract — the single seam between the agent-blind core
/// and per-agent logic (spec §4). One conformer per agent module. In v1 every
/// conformer is an in-process `actor`; v2 adds a transport-adapter conformer
/// (`SidecarPluginCore`) without changing anything upstream.
///
/// The app drives these methods; the plugin calls back through the `PluginHost`
/// it receives at `initialize`.
public protocol PluginCore: Actor {
    /// Called once after construction. `host` is the callback channel. THROW to
    /// enter failed-init (left disabled, error surfaced in Settings). Identity,
    /// presentation, and pane-detection data come from the MANIFEST (§10), not
    /// the core — so `initialize` returns nothing. `env.settings` is the
    /// authoritative initial settings value (§11).
    func initialize(_ env: PluginEnv, host: any PluginHost) async throws

    /// A raw host-agent payload arrived on the app-owned ingress socket tagged
    /// with this plugin's id. Translate into a `PluginEvent`, or return `nil` to
    /// drop (log-and-ignore). The app dispatches the returned envelope.
    func handleIngress(_ frame: IngressFrame) async -> PluginEvent?

    /// iOS submitted an `AgentResponse` for a request this core previously
    /// emitted (matched by `requestID`). The core looks up the retained context
    /// and drives delivery to the host agent — typically `host.sendText` /
    /// `host.sendKeys`.
    func deliverResponse(sessionID: String, requestID: String, _ response: AgentResponse) async

    /// The user clicked "refresh projects". The core SHOULD rescan and call
    /// `host.setProjects`; it MAY no-op if its data is already fresh.
    func refreshProjects() async

    /// CtrlX is about to auto-launch the agent in a tmux pane for a project.
    /// Return the command/env/args, or `nil` to decline. Gated upstream by the
    /// plugin's `autoRun` setting.
    func commandForLaunch(projectPath: String) async -> LaunchCommand?

    /// Register the host-agent plugin via its own CLI (marketplace + install),
    /// scoped to `configRoot` (CLAUDE_CONFIG_DIR / CODEX_HOME; `nil` = default
    /// root). The app never edits agent settings files directly (spec §1–2).
    func install(configRoot: String?) async throws -> InstallResult

    /// Remove the host-agent plugin via its CLI, scoped to `configRoot`.
    func uninstall(configRoot: String?) async throws

    /// Query install state for `configRoot`.
    func installStatus(configRoot: String?) async -> PluginInstallStatus

    /// Apply user settings (raw JSON from `settings.json`). The core decodes its
    /// typed struct and runs semantic validation; return `.error` to surface
    /// inline (spec §11). The Host serializes saves per plugin, including the
    /// disk write, this asynchronous apply and publication of accepted settings.
    func applySettings(_ raw: Data) async -> SettingsResult

    /// Graceful teardown (stop FSEvents watchers, flush). Called on disable/quit.
    func shutdown() async

    /// Prunes per-pane runtime state for tmux panes confirmed closed by the Host.
    func pruneClosedPanes(
        _ targets: [ClosedPanePruneTarget],
        isProcessAlive: @escaping @Sendable (_ processID: Int32, _ runtimeID: String) -> Bool
    ) async
}

/// Opt-in capability for sidecar plugin cores that accept a verified absolute
/// CLI executable path per maintenance request (`R02`), preventing concurrent
/// global settings refreshes from redirecting maintenance to another binary.
public protocol PluginMaintenanceExecutableOverriding: PluginCore {
    func install(configRoot: String?, commandPath: String?) async throws -> InstallResult
    func uninstall(configRoot: String?, commandPath: String?) async throws
    func installStatus(configRoot: String?, commandPath: String?) async -> PluginInstallStatus
}

/// Identifies a tmux pane confirmed closed by the Host so plugins can evict
/// stale state belonging to that closed instance while preserving concurrently
/// starting or same-ID recycled panes (e.g., after a tmux server restart).
public struct ClosedPanePruneTarget: Equatable, Sendable {
    public let paneID: String
    public let pluginID: String?
    public let processID: String?
    public let runtimeID: String?
    public let serverProcessID: Int32?
    public let observedAt: ContinuousClock.Instant?

    public init(
        paneID: String,
        pluginID: String? = nil,
        processID: String? = nil,
        runtimeID: String? = nil,
        serverProcessID: Int32? = nil,
        observedAt: ContinuousClock.Instant? = nil
    ) {
        self.paneID = paneID
        self.pluginID = pluginID
        self.processID = processID
        self.runtimeID = runtimeID
        self.serverProcessID = serverProcessID
        self.observedAt = observedAt
    }

    /// Parses the leading PID from tmux's `#{pid}:#{start_time}` server ID.
    public static func parseServerProcessID(_ serverID: String?) -> Int32? {
        guard let serverID, let first = serverID.split(separator: ":").first else { return nil }
        return Int32(first)
    }

    /// Determines whether a plugin-cached entry for `paneID` should be evicted.
    public func shouldEvict(
        entryPluginID: String,
        peer: PluginIngressPeer?,
        entryProcessID: String? = nil,
        entryRuntimeID: String? = nil,
        recordedAt: ContinuousClock.Instant?,
        isProcessAlive: (_ processID: Int32, _ runtimeID: String) -> Bool
    ) -> Bool {
        if
            pluginID == entryPluginID,
            let closedPIDString = processID,
            let closedPID = Int32(closedPIDString),
            let closedRuntimeID = runtimeID,
            !closedRuntimeID.isEmpty {
            if let peer, peer.contains(processID: closedPID, runtimeID: closedRuntimeID) {
                return true
            }
            if
                peer == nil,
                let entryProcessID,
                let entryRuntimeID,
                entryProcessID == closedPIDString,
                entryRuntimeID == closedRuntimeID {
                return true
            }
        }

        if let observedAt, let recordedAt, recordedAt > observedAt {
            return false
        }

        if let peer {
            let paneProcesses = peer.processes.prefix { $0.processID != serverProcessID }
            if paneProcesses.contains(where: { isProcessAlive($0.processID, $0.runtimeID) }) {
                return false
            }
            return true
        }

        if
            let entryProcessID,
            let pid = Int32(entryProcessID),
            let entryRuntimeID,
            !entryRuntimeID.isEmpty {
            return !isProcessAlive(pid, entryRuntimeID)
        }

        return true
    }
}

public extension PluginCore {
    func pruneClosedPanes(
        _: [ClosedPanePruneTarget],
        isProcessAlive _: @escaping @Sendable (_ processID: Int32, _ runtimeID: String) -> Bool
    ) async { }
}

/// Some native hooks run before the Agent decides whether to continue. A core
/// may defer those frames without holding the ingress FIFO or their hook ACK.
/// The Host retains the original kernel peer for every deferred event.
public protocol PluginDeferredIngress: PluginCore {
    func deferIngress(_ frame: IngressFrame, emit: @escaping @Sendable (PluginEvent) async -> Void) async -> Bool
}

/// A synchronous native hook has returned its automatic approval decision.
/// A fallthrough can retain a manual form; an allow must retire its key context.
public protocol PluginNativePermissionIngress: PluginCore {
    func finishNativePermission(requestID: String, autoApproved: Bool) async
}

/// Result of sending a key sequence through `PluginHost`.
public enum PluginKeyDeliveryResult: Sendable, Equatable {
    /// Every keystroke batch completed without error.
    case delivered
    /// Delivery failed before any keystroke was written to the terminal.
    case notWritten
    /// At least one keystroke batch was launched before an error occurred;
    /// the terminal may have received partial input and must not be retried automatically.
    case uncertain
}

/// Native fallbacks can decline a stale approval without hiding its manual form.
public protocol PluginAutomaticPermissionDelivery: Sendable {
    func autoApprovePermission(sessionID: String, requestID: String) async -> Bool
}

/// A core that validates and delivers native form responses synchronously
/// enough to surface rejection or delivery failure to interactive callers.
public protocol PluginVerifiedResponseDelivery: PluginCore {
    func deliverVerifiedResponse(sessionID: String, requestID: String, _ response: AgentResponse) async throws
}

// MARK: - PluginHost

/// The callback channel the app hands each core at `initialize`. `Sendable` so a
/// core actor can hold and call it. Every method is `async` so the app can
/// serialize/route without the core caring how (spec §4).
public protocol PluginHost: Sendable {
    /// Replace the app's project list for this plugin (full list, not
    /// incremental). Push-based — the app never asks.
    func setProjects(_ projects: [AgentProject]) async

    /// Push a `PluginEvent` into the session pipeline (used when the core
    /// generates events without an incoming ingress frame — e.g. an FSEvents tick).
    func emit(_ event: PluginEvent) async
    func emit(_ event: PluginEvent, origin: PluginEventOrigin?) async
    func eventOrigin(paneID: String) async -> PluginEventOrigin?
    /// Kernel-verified startup selectors for this exact observed process.
    /// Transient only: raw arguments must never become persisted plugin state.
    func processInvocation(matching origin: PluginEventOrigin) async -> AgentResumeInvocation?

    /// Write text to the tmux pane backing this session (verbatim, no key
    /// processing). Used to deliver prompt/reply text or free-text answers.
    func sendText(sessionID: String, _ text: String) async

    /// Send a key sequence to the pane (e.g. `[.down, .down, .space, .enter]`).
    /// Used to drive in-terminal menus (AskUserQuestion, permission prompts).
    func sendKeys(sessionID: String, _ keys: [PluginTmuxKey]) async
    /// Send a key sequence for a native form and report whether any key may have
    /// reached the terminal so callers only allow retry when confirmed `.notWritten`.
    func sendNativeFormKeys(sessionID: String, _ keys: [PluginTmuxKey]) async -> PluginKeyDeliveryResult
    /// A native automatic approval needs a delivery receipt before hiding its form.
    func sendPermissionKeys(sessionID: String, _ keys: [PluginTmuxKey]) async -> Bool

    /// The tmux pane ids currently running THIS plugin's agent process (matched
    /// against the manifest's `process_names`). Legacy listing API: empty when
    /// introspection is unavailable. Lifecycle decisions must use
    /// `agentPanesIfAvailable()` instead of treating this empty list as an exit.
    func agentPanes() async -> [String]

    /// A reliable snapshot for lifecycle decisions: nil means the host cannot
    /// currently inspect processes; an empty list confirms no matching agents.
    /// Callers must preserve their previous state on nil.
    func agentPanesIfAvailable() async -> [String]?

    /// Read-only snapshot for native forms. Nil means unavailable; never a routing identity.
    func terminalSnapshot(paneID: String) async -> [String]?

    /// Structured log line, appended to the plugin's log file and surfaced in
    /// Settings → View Logs.
    func log(_ line: LogLine) async
}

public extension PluginHost {
    func sendNativeFormKeys(sessionID: String, _ keys: [PluginTmuxKey]) async -> PluginKeyDeliveryResult {
        await sendKeys(sessionID: sessionID, keys)
        return .delivered
    }

    func sendPermissionKeys(sessionID _: String, _: [PluginTmuxKey]) async -> Bool {
        false
    }

    func emit(_ event: PluginEvent, origin: PluginEventOrigin?) async {
        await emit(event)
    }

    func eventOrigin(paneID: String) async -> PluginEventOrigin? {
        nil
    }

    func processInvocation(matching origin: PluginEventOrigin) async -> AgentResumeInvocation? {
        nil
    }

    func terminalSnapshot(paneID: String) async -> [String]? {
        nil
    }

    /// Default: the host exposes no pane introspection (non-macOS, or a test
    /// double that doesn't model panes). The live macOS host overrides this.
    func agentPanes() async -> [String] {
        []
    }

    /// Unsupported introspection is unknown, never evidence that an agent exited.
    func agentPanesIfAvailable() async -> [String]? {
        nil
    }
}
