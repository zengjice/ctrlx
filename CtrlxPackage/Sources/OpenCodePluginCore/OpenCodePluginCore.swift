import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import os

/// Native automation capabilities around the existing OpenCode sidecar transport.
/// Installation, supervision, state and telemetry keep their existing owner.
public actor OpenCodePluginCore: PluginCore, AgentWorkflowProviding, AgentSessionRenaming, AgentNativeControlIdentityProviding {
    private struct TrackedRootSession: Sendable {
        var peer: PluginIngressPeer?
        var runID: String?
        var state: AgentConversationIdentityState
        var childIDs: Set<String>
        var retiredIDs: Set<String>
        var hasExplicitSelection: Bool
        var recordedAt: ContinuousClock.Instant = .now

        func startedStrictlyBefore(_ other: Self) -> Bool {
            guard let lhs = peer?.processes.first, let rhs = other.peer?.processes.first else {
                return false
            }
            return lhs.startSeconds < rhs.startSeconds
                || (lhs.startSeconds == rhs.startSeconds && lhs.startMicroseconds < rhs.startMicroseconds)
        }

        mutating func activate(_ rootID: String, explicit: Bool) {
            guard !childIDs.contains(rootID) else { return }
            if explicit {
                retiredIDs.remove(rootID)
            } else if retiredIDs.contains(rootID) {
                // Bridges with explicit selection evidence (0.3.0 workflow submit
                // or 0.3.1 ctrlx.session.selected) prove non-explicit activity on
                // a retired root is background progress, so ignore it. Legacy
                // bridges (0.2.3) lack explicit selection events and cannot
                // distinguish returning to an existing session from background
                // work: revoke the active target to fail closed.
                if !hasExplicitSelection {
                    if case let .verified(existingID) = state {
                        retiredIDs.insert(existingID)
                    }
                    state = .unknown
                }
                return
            }
            if case let .verified(existingID) = state {
                if existingID == rootID {
                    return
                }
                retiredIDs.insert(existingID)
            }
            state = .verified(rootID)
        }
    }

    public static let pluginID = "opencode"
    public nonisolated let sidecar: any PluginCore
    private nonisolated let rootSessions = OSAllocatedUnfairLock(initialState: [String: TrackedRootSession]())
    var command = "opencode"

    public init(sidecar: any PluginCore) {
        self.sidecar = sidecar
    }

    public func initialize(_ env: PluginEnv, host: any PluginHost) async throws {
        readSettings(env.settings)
        try await sidecar.initialize(env, host: host)
    }

    public func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
        if !PluginIngressPeer.isReadOnlyPrecheck {
            recordRootSessionTransition(from: frame, peer: PluginIngressPeer.current)
        }
        guard let event = await sidecar.handleIngress(frame) else { return nil }
        if
            event.sessionTitleChanged == true,
            event.state == nil,
            event.notification == nil,
            event.appActions.isEmpty,
            let pane = frame.tmuxPane, !pane.isEmpty {
            let allowed = rootSessions.withLock { table -> Bool in
                guard let tracked = table[pane] else { return true }
                if tracked.childIDs.contains(event.sessionID) || tracked.retiredIDs.contains(event.sessionID) {
                    return false
                }
                if case let .verified(activeRoot) = tracked.state, activeRoot != event.sessionID {
                    return false
                }
                return true
            }
            if !allowed {
                return nil
            }
        }
        return event
    }

    public nonisolated func nativeControlIdentity(
        paneID: String,
        processID: Int32,
        runtimeID: String
    ) -> AgentNativeControlIdentity? {
        rootSessions.withLock { table in
            guard let tracked = table[paneID] else { return nil }
            if let peer = tracked.peer {
                guard peer.contains(processID: processID, runtimeID: runtimeID) else {
                    return nil
                }
            }
            return AgentNativeControlIdentity(
                state: tracked.state,
                supportsWorkingModelSwitch: false,
                supportsNativeRename: true
            )
        }
    }

    private nonisolated static func isValidWorkflowTurnID(_ value: String) -> Bool {
        guard value.hasPrefix("msg_"), value.count > 4 else { return false }
        return value.dropFirst(4).utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }

    private nonisolated func recordRootSessionTransition(from frame: IngressFrame, peer: PluginIngressPeer?) {
        guard
            let pane = frame.tmuxPane, !pane.isEmpty,
            let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
            let eventType = payload["type"] as? String else { return }
        let props = payload["properties"] as? [String: Any] ?? [:]
        let info = props["info"] as? [String: Any] ?? [:]
        let runID = frame.context["OPENCODE_RUN_ID"]
        let hasWorkflowBridge = frame.context["CTRLX_WORKFLOW_VERSION"] == "1" && frame.context["CTRLX_INGRESS_ACK"] == "1"
        // Only bridges advertising independent `ctrlx.session.selected` (0.3.1+) can
        // reliably prove that a retired root's `busy` event is background progress.
        // 0.3.0 emits `ctrlx.workflow.submitted` when `session.get` succeeds, which
        // explicitly activates the root on arrival (R23), but cannot guarantee that
        // every return to an existing root produced a delivered submission frame (R22).
        let hasExplicitSelectionContext = frame.context["CTRLX_SESSION_SELECTION"] == "1"
        let propSessionID = props["sessionID"] as? String
        let infoID = (info["id"] as? String) ?? propSessionID
        let parentID = info["parentID"] as? String
        let statusType = (props["status"] as? [String: Any])?["type"] as? String
        let isValidWorkflowSubmit =
            hasWorkflowBridge
                && (props["nativeTurnID"] as? String).map(Self.isValidWorkflowTurnID) == true
                && (props["transcriptPath"] as? String)?.hasPrefix("/") == true
                && props["text"] is String

        rootSessions.withLock { table in
            let incomingProbe = TrackedRootSession(
                peer: peer,
                runID: runID,
                state: .unknown,
                childIDs: [],
                retiredIDs: [],
                hasExplicitSelection: hasExplicitSelectionContext
            )
            if let existing = table[pane], incomingProbe.startedStrictlyBefore(existing) {
                // Ignore delayed frames from an older OpenCode process instance.
                return
            }

            let isDifferentPeer: Bool = {
                guard let existingPeer = table[pane]?.peer, let peer else { return false }
                guard let lhs = existingPeer.processes.first, let rhs = peer.processes.first else { return false }
                return lhs.runtimeID != rhs.runtimeID
            }()

            if eventType == "ctrlx.lifecycle.started" {
                table[pane] = TrackedRootSession(
                    peer: peer,
                    runID: runID,
                    state: .unknown,
                    childIDs: [],
                    retiredIDs: [],
                    hasExplicitSelection: hasExplicitSelectionContext
                )
                return
            }
            if eventType == "ctrlx.lifecycle.stopped" {
                guard let existing = table[pane] else { return }
                if let existingRun = existing.runID, let runID, existingRun != runID {
                    return
                }
                if isDifferentPeer {
                    return
                }
                table.removeValue(forKey: pane)
                return
            }

            var current: TrackedRootSession
            if let existing = table[pane], !isDifferentPeer {
                current = existing
                if current.peer == nil {
                    current.peer = peer
                }
                if let existingRun = current.runID, let runID, existingRun != runID {
                    current = TrackedRootSession(
                        peer: peer,
                        runID: runID,
                        state: .unknown,
                        childIDs: [],
                        retiredIDs: [],
                        hasExplicitSelection: hasExplicitSelectionContext
                    )
                } else if current.runID == nil {
                    current.runID = runID
                }
            } else {
                current = TrackedRootSession(
                    peer: peer,
                    runID: runID,
                    state: .unknown,
                    childIDs: [],
                    retiredIDs: [],
                    hasExplicitSelection: hasExplicitSelectionContext
                )
            }
            if hasExplicitSelectionContext {
                current.hasExplicitSelection = true
            }

            let validRootID: (String?) -> String? = { candidate in
                guard let candidate, AgentForkSource.isValidSessionID(candidate, pluginID: "opencode") else {
                    return nil
                }
                return candidate
            }

            switch eventType {
            case "ctrlx.session.selected":
                current.hasExplicitSelection = true
                if let rootID = validRootID(propSessionID) {
                    current.activate(rootID, explicit: true)
                }
            case "ctrlx.workflow.submitted":
                if isValidWorkflowSubmit, let rootID = validRootID(propSessionID) {
                    current.activate(rootID, explicit: true)
                }
            case "session.created":
                if let parentID, !parentID.isEmpty {
                    if let infoID, !infoID.isEmpty {
                        current.childIDs.insert(infoID)
                    }
                } else if let rootID = validRootID(infoID) {
                    current.activate(rootID, explicit: true)
                }
            case "session.updated":
                if let parentID, !parentID.isEmpty, let infoID, !infoID.isEmpty {
                    current.childIDs.insert(infoID)
                }
            case "session.deleted":
                if let infoID, !infoID.isEmpty {
                    current.retiredIDs.insert(infoID)
                    if case let .verified(activeID) = current.state, activeID == infoID {
                        current.state = .unknown
                    }
                }
            case "session.status":
                let sid = validRootID(propSessionID)
                if let sid, statusType == "busy" {
                    current.activate(sid, explicit: false)
                } else if let sid, statusType == "retry" {
                    // Retry is background progress on an existing turn; never let it
                    // reclaim a retired root or switch away from another verified root.
                    if case .unknown = current.state {
                        current.activate(sid, explicit: false)
                    }
                }
            case "permission.asked",
                 "permission.updated",
                 "permission.v2.asked",
                 "question.asked",
                 "question.v2.asked":
                if let sid = validRootID(propSessionID) {
                    current.activate(sid, explicit: false)
                }
            default:
                break
            }

            current.recordedAt = .now
            table[pane] = current
        }
    }

    public func deliverResponse(sessionID: String, requestID: String, _ response: AgentResponse) async {
        await sidecar.deliverResponse(sessionID: sessionID, requestID: requestID, response)
    }

    public func refreshProjects() async {
        await sidecar.refreshProjects()
    }

    public func commandForLaunch(projectPath: String) async -> LaunchCommand? {
        await sidecar.commandForLaunch(projectPath: projectPath)
    }

    public func install(configRoot: String?) async throws -> InstallResult {
        try await sidecar.install(configRoot: configRoot)
    }

    public func uninstall(configRoot: String?) async throws {
        try await sidecar.uninstall(configRoot: configRoot)
    }

    public func installStatus(configRoot: String?) async -> PluginInstallStatus {
        await sidecar.installStatus(configRoot: configRoot)
    }

    public func pruneClosedPanes(
        _ targets: [ClosedPanePruneTarget],
        isProcessAlive: @escaping @Sendable (_ processID: Int32, _ runtimeID: String) -> Bool
    ) async {
        guard !targets.isEmpty else { return }
        rootSessions.withLock { table in
            for target in targets {
                guard let tracked = table[target.paneID] else { continue }
                if
                    target.shouldEvict(
                        entryPluginID: Self.pluginID,
                        peer: tracked.peer,
                        recordedAt: tracked.recordedAt,
                        isProcessAlive: isProcessAlive
                    ) {
                    table.removeValue(forKey: target.paneID)
                }
            }
        }
    }

    public func shutdown() async {
        rootSessions.withLock { $0.removeAll() }
        await sidecar.shutdown()
    }

    public func applySettings(_ raw: Data) async -> SettingsResult {
        let result = await sidecar.applySettings(raw)
        if case .applied = result {
            readSettings(raw)
        }
        return result
    }

    private func readSettings(_ data: Data) {
        let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let value = (settings?["command_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value, !value.isEmpty {
            command = value
        } else {
            command = "opencode"
        }
    }

    public nonisolated var workflowCapabilities: AgentWorkflowCapabilities {
        .init(maximumInputBytes: 256 * 1_024, mediaTypes: [])
    }

    public nonisolated var workflowComposer: AgentWorkflowComposer {
        .init(prompt: "┃  ", enclosedByLeftBorder: true, pendingInputHints: ["esc interrupt", "queued"], allowsLeadingWhitespace: true, placeholderPrefix: "Ask anything...", placeholderForeground: 8)
    }

    public nonisolated var sessionRenameCommand: AgentSessionRenameCommand {
        .dialog(command: "/rename", title: "Rename Session")
    }

    public nonisolated var workflowCLIVersionSupport: String? {
        "OpenCode 1.18.x"
    }

    public nonisolated func supportsWorkflowCLI(_ version: String) -> Bool {
        version.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of: /(?:opencode\s+)?1\.18\.[0-9]+/) != nil
    }

    public nonisolated func workflowTranscript(conversationID: String, nativeTurnID: String, prompt: String, candidate: String) -> any AgentWorkflowTranscriptParser {
        OpenCodeWorkflowTranscript(conversationID: conversationID, nativeTurnID: nativeTurnID, candidate: candidate)
    }
}
