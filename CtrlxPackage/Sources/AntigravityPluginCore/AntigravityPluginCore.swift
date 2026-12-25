import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

/// Native automation capabilities around Antigravity CLI's native hooks.
/// Installation, supervision, state and telemetry keep their existing owner.
public actor AntigravityPluginCore: AgentPluginMaintenance, AgentWorkflowProviding, AgentPromptProviding, AgentSessionRenaming, PluginDeferredIngress, PluginAutomaticPermissionDelivery {
    public static let pluginID = "antigravity"
    public static let terminalLaunchArguments = ["--settings", #"{"altScreenMode":"always","showFeedbackSurvey":false}"#]
    static let supportedCLIVersions = "agy 1.5.x or 1.6.x"
    public nonisolated let sidecar: any PluginCore
    let chatHistory = AntigravityContextExporter.ChatHistory()
    var knownDefaultConversations: Set<String> = []
    var nativeStateTask: Task<Void, Never>?
    var nativeStateNeedsPaneRefresh = false
    var host: (any PluginHost)?
    var nativeFormResponses: [String: String] = [:]
    var nativeFormSequences: [String: UInt64] = [:]
    var nativeForms: [String: AntigravityNativeForm] = [:]
    var formTasks: [String: Task<Void, Never>] = [:]
    /// Memory-only loopback ConversationService endpoints harvested from private
    /// ingress hooks, bound to process instance + sequence. Stripped before
    /// forwarding frames to the sidecar.
    struct RegisteredLSEndpoint: Sendable {
        let peer: PluginIngressPeer?
        let processID: String?
        let runtimeID: String?
        let conversationID: String
        let eventName: String?
        let sequence: UInt64
        let order: UInt64
        let endpoint: AntigravityLSEndpoint?
        let recordedAt: ContinuousClock.Instant

        func matches(processID: String, runtimeID: String) -> Bool {
            if let peer {
                guard let pid = Int32(processID) else { return false }
                return peer.contains(processID: pid, runtimeID: runtimeID)
            }
            guard let storedPID = self.processID, let storedRuntime = self.runtimeID else {
                return false
            }
            return storedPID == processID && storedRuntime == runtimeID
        }

        var parentChainKey: [String]? {
            guard let peer else { return nil }
            let parents = peer.processes.dropFirst().map(\.runtimeID)
            return parents.isEmpty ? peer.processes.map(\.runtimeID) : parents
        }

        func hasSameParentChain(as other: Self) -> Bool {
            if let lhs = parentChainKey, let rhs = other.parentChainKey {
                return lhs == rhs
            }
            if let lhsRuntime = runtimeID, let rhsRuntime = other.runtimeID {
                return lhsRuntime == rhsRuntime
            }
            return false
        }
    }

    var lsEndpointsByPane: [String: [RegisteredLSEndpoint]] = [:]
    private var lsEndpointOrder: UInt64 = 0
    private let pluginVersion: String?
    var command = "agy"
    var additionalConfigFolders: [String] = []
    var nativeAuthentication = ""
    struct PendingStop {
        let sequence: UInt64
        let peer: PluginIngressPeer?
        let recordedAt: ContinuousClock.Instant
        let task: Task<Void, Never>
    }

    var pendingStops: [String: PendingStop] = [:]

    /// Always strips loopback LS credentials before any frame reaches the sidecar.
    private func stripLSEndpointCredentials(from frame: IngressFrame) -> (stripped: IngressFrame, address: String?, csrf: String?) {
        let addr = frame.context["CTRLX_AGY_LS_ADDRESS"]
        let csrf = frame.context["CTRLX_AGY_CSRF_TOKEN"]
        guard addr != nil || csrf != nil else { return (frame, nil, nil) }
        var stripped = frame.context
        stripped.removeValue(forKey: "CTRLX_AGY_LS_ADDRESS")
        stripped.removeValue(forKey: "CTRLX_AGY_CSRF_TOKEN")
        return (IngressFrame(pluginID: frame.pluginID, context: stripped, payload: frame.payload), addr, csrf)
    }

    /// Registers or clears the LS endpoint for the sending process instance ONLY
    /// after verifying kernel peer ownership and per-instance sequence ordering.
    /// Entries are isolated per process instance so a successor process whose
    /// `SessionStart` arrives before Host refreshes `eventOrigin` still keeps its
    /// own endpoint without ever borrowing a stale origin or allowing delayed
    /// hooks from an older process to overwrite or hijack it.
    private func updateLSEndpoint(
        pane: String?,
        address: String?,
        csrf: String?,
        payload: [String: Any]?
    ) async {
        guard let pane, !pane.isEmpty else { return }
        let peer = PluginIngressPeer.current
        let origin = await host?.eventOrigin(paneID: pane)
        let matchedOrigin: PluginEventOrigin? = {
            guard let origin else { return nil }
            if let peer {
                guard let pid = Int32(origin.processID), peer.contains(processID: pid, runtimeID: origin.runtimeID) else {
                    return nil
                }
            }
            return origin
        }()
        // Require either a kernel-verified ingress peer or (only when no peer-verified
        // slots exist for this pane) a Host-verified origin.
        var slots = lsEndpointsByPane[pane] ?? []
        if peer == nil {
            guard matchedOrigin != nil, !slots.contains(where: { $0.peer != nil }) else {
                return
            }
        }

        let conversationID = payload?["conversationId"] as? String
        let eventName = payload?["hookEventName"] as? String
        let sequence = payload?["sourceSequence"] as? UInt64 ?? 0
        let validConversation = conversationID.flatMap { UUID(uuidString: $0) != nil ? $0 : nil }
        let candidateEndpoint: AntigravityLSEndpoint? = if let address, let csrf {
            AntigravityLSEndpoint(address: address, csrfToken: csrf)
        } else {
            nil
        }
        lsEndpointOrder &+= 1
        let now = ContinuousClock.now
        let incoming = RegisteredLSEndpoint(
            peer: peer,
            processID: matchedOrigin?.processID,
            runtimeID: matchedOrigin?.runtimeID,
            conversationID: validConversation ?? "",
            eventName: eventName,
            sequence: sequence,
            order: lsEndpointOrder,
            endpoint: validConversation != nil ? candidateEndpoint : nil,
            recordedAt: now
        )

        if let index = slots.firstIndex(where: { incoming.hasSameParentChain(as: $0) }) {
            let existing = slots[index]
            if existing.peer != nil, peer == nil {
                return
            }
            // Reject out-of-order delayed frames from the same process instance.
            if existing.sequence > 0, sequence > 0, sequence < existing.sequence {
                return
            }
            if validConversation != nil, candidateEndpoint != nil {
                slots[index] = incoming
            } else if eventName == "SessionStart" || (validConversation != nil && existing.conversationID != validConversation) {
                // Explicit SessionStart without endpoint or conversation switch clears prior endpoint.
                slots[index] = RegisteredLSEndpoint(
                    peer: peer ?? existing.peer,
                    processID: matchedOrigin?.processID ?? existing.processID,
                    runtimeID: matchedOrigin?.runtimeID ?? existing.runtimeID,
                    conversationID: validConversation ?? existing.conversationID,
                    eventName: eventName,
                    sequence: max(existing.sequence, sequence),
                    order: lsEndpointOrder,
                    endpoint: nil,
                    recordedAt: now
                )
            }
            lsEndpointsByPane[pane] = slots
            return
        }

        guard incoming.endpoint != nil || eventName == "SessionStart" else { return }
        slots.append(incoming)
        if slots.count > 16 {
            slots.removeFirst(slots.count - 16)
        }
        lsEndpointsByPane[pane] = slots
    }

    func resolvedLSEndpoint(paneID: String, processID: String, runtimeID: String, conversationID: String) -> AntigravityLSEndpoint? {
        let matching = (lsEndpointsByPane[paneID] ?? [])
            .filter { $0.matches(processID: processID, runtimeID: runtimeID) }
            .sorted { lhs, rhs in
                if lhs.sequence != rhs.sequence {
                    return lhs.sequence < rhs.sequence
                }
                return lhs.order < rhs.order
            }
        var activeConversation: String?
        var activeEndpoint: AntigravityLSEndpoint?
        for entry in matching {
            if let endpoint = entry.endpoint, !entry.conversationID.isEmpty {
                activeConversation = entry.conversationID
                activeEndpoint = endpoint
            } else if entry.eventName == "SessionStart" || (!entry.conversationID.isEmpty && entry.conversationID != activeConversation) {
                if !entry.conversationID.isEmpty {
                    activeConversation = entry.conversationID
                }
                activeEndpoint = nil
            }
        }
        guard activeConversation == conversationID else { return nil }
        return activeEndpoint
    }

    public func deferIngress(_ frame: IngressFrame, emit: @escaping @Sendable (PluginEvent) async -> Void) async -> Bool {
        let strippedResult = stripLSEndpointCredentials(from: frame)
        let strippedFrame = strippedResult.stripped
        guard
            let payload = try? JSONSerialization.jsonObject(with: strippedFrame.payload) as? [String: Any],
            let event = payload["hookEventName"] as? String,
            let pane = strippedFrame.tmuxPane, let sequence = payload["sourceSequence"] as? UInt64, sequence > 0 else { return false }
        await updateLSEndpoint(pane: pane, address: strippedResult.address, csrf: strippedResult.csrf, payload: payload)
        let frame = strippedFrame
        if
            let id = payload["conversationId"] as? String, UUID(uuidString: id) != nil,
            let path = payload["artifactDirectoryPath"] as? String, path.hasPrefix("/") {
            let expected = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/brain/" + id).resolvingSymlinksInPath()
            if URL(fileURLWithPath: path).resolvingSymlinksInPath() == expected {
                if knownDefaultConversations.insert(id).inserted {
                    nativeStateNeedsPaneRefresh = true
                }
            } else {
                knownDefaultConversations.remove(id)
            }
        }
        if await deferNativeForm(frame, payload: payload, event: event, pane: pane, emit: emit) {
            return true
        }
        let isSuccess = ["NO_TOOL_CALL", "TERMINAL_STEP_TYPE", "INJECTED_RESPONSE"].contains(payload["terminationReason"] as? String ?? "")
        let needsFinalDecision = event == "Stop" && (payload["fullyIdle"] as? Bool == true || !isSuccess)
        if let pending = pendingStops[pane], sequence <= pending.sequence {
            // Late failures still pass the sidecar's final-state check before
            // the workflow router checks their ownership.
            return event == "Stop" && isSuccess
        }
        if event == "PreInvocation" || event == "SessionStart" || event == "Stop" {
            pendingStops.removeValue(forKey: pane)?.task.cancel()
        }
        guard needsFinalDecision else { return false }
        let sidecar = sidecar
        let clock = ContinuousClock()
        let task = Task { [weak self] in
            let deadline = clock.now.advanced(by: .seconds(60))
            while !Task.isCancelled, clock.now < deadline {
                if let settled = await sidecar.handleIngress(frame) {
                    guard !Task.isCancelled else { return }
                    await self?.emitSettled(settled, pane: pane, sequence: sequence, emit: emit)
                    return
                }
                try? await clock.sleep(for: .milliseconds(100))
            }
            await self?.expireStop(pane: pane, sequence: sequence)
        }
        pendingStops[pane] = .init(sequence: sequence, peer: PluginIngressPeer.current, recordedAt: .now, task: task)
        return true
    }

    private func emitSettled(_ event: PluginEvent, pane: String, sequence: UInt64, emit: @Sendable (PluginEvent) async -> Void) async {
        guard pendingStops[pane]?.sequence == sequence else { return }
        pendingStops.removeValue(forKey: pane)
        await emit(event)
    }

    private func expireStop(pane: String, sequence: UInt64) {
        if pendingStops[pane]?.sequence == sequence {
            pendingStops.removeValue(forKey: pane)
        }
    }

    public init(sidecar: any PluginCore, pluginVersion: String? = nil) {
        self.sidecar = sidecar
        self.pluginVersion = pluginVersion
    }

    public func initialize(_ env: PluginEnv, host: any PluginHost) async throws {
        self.host = host
        readSettings(env.settings)
        try await sidecar.initialize(env, host: host)
        startNativeStateObservation()
    }

    public func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
        let strippedResult = stripLSEndpointCredentials(from: frame)
        if !PluginIngressPeer.isReadOnlyPrecheck {
            let payload = try? JSONSerialization.jsonObject(with: strippedResult.stripped.payload) as? [String: Any]
            await updateLSEndpoint(pane: strippedResult.stripped.tmuxPane, address: strippedResult.address, csrf: strippedResult.csrf, payload: payload)
        }
        return await sidecar.handleIngress(strippedResult.stripped)
    }

    public func deliverResponse(sessionID: String, requestID: String, _ response: AgentResponse) async {
        if await deliverNativeForm(sessionID: sessionID, requestID: requestID, response) {
            return
        }
        await sidecar.deliverResponse(sessionID: sessionID, requestID: requestID, response)
    }

    public func refreshProjects() async {
        await sidecar.refreshProjects()
    }

    public func commandForLaunch(projectPath: String) async -> LaunchCommand? {
        do { return try await commandForLaunch(projectPath: projectPath, providerID: nil) }
        catch {
            await host?.log(.init(level: .error, message: error.localizedDescription))
            return nil
        }
    }

    public nonisolated var serializesConfigRoots: Bool {
        true
    }

    public func install(configRoot: String?) async throws -> InstallResult {
        let (_, changed) = try await synchronizePlugin(configRoot: configRoot, reinstall: false)
        return changed ? .installed(message: "Antigravity CtrlX plugin installed.") : .alreadyInstalled
    }

    public func uninstall(configRoot: String?) async throws {
        try await sidecar.uninstall(configRoot: configRoot)
    }

    public func installStatus(configRoot: String?) async -> PluginInstallStatus {
        await sidecar.installStatus(configRoot: configRoot)
    }

    public func bundledPluginVersion() async throws -> String {
        guard let pluginVersion, AgentPluginResourceClient.isVersion(pluginVersion) else {
            throw AgentPluginInstallError("The bundled Antigravity CtrlX plugin version is unavailable. Restart the updated CtrlX app and retry.")
        }
        return pluginVersion
    }

    public func reinstall(configRoot: String?) async throws -> PluginInstallStatus {
        try await synchronizePlugin(configRoot: configRoot, reinstall: true).0
    }

    private func synchronizePlugin(configRoot: String?, reinstall: Bool) async throws -> (PluginInstallStatus, Bool) {
        try Task.checkCancellation()
        let target = try await bundledPluginVersion()
        let before = await sidecar.installStatus(configRoot: configRoot)
        try Task.checkCancellation()
        if case let .installed(version) = before, version == nil || !AgentPluginResourceClient.isVersion(version ?? "") {
            throw AgentPluginInstallError("Cannot verify the installed Antigravity plugin version. Check the native plugin before retrying.")
        }
        if
            case let .installed(version) = before, let version,
            AgentPluginResourceClient.isVersion(version),
            !reinstall || version != target, !AgentPluginResourceClient.updateAvailable(installed: version, bundled: target) {
            return (before, false)
        }
        // The sidecar validates ownership and replaces its native cached plugin.
        // Do not uninstall first: a failed install should retain the old plugin.
        _ = try await sidecar.install(configRoot: configRoot)
        try Task.checkCancellation()
        let after = await sidecar.installStatus(configRoot: configRoot)
        try Task.checkCancellation()
        guard
            case let .installed(version) = after, let version,
            AgentPluginResourceClient.isVersion(version),
            !AgentPluginResourceClient.updateAvailable(installed: version, bundled: target) else {
            throw AgentPluginInstallError("Antigravity did not confirm CtrlX plugin version \(target). Retry installation in this configuration folder.")
        }
        return (after, true)
    }

    public func pruneClosedPanes(
        _ targets: [ClosedPanePruneTarget],
        isProcessAlive: @escaping @Sendable (_ processID: Int32, _ runtimeID: String) -> Bool
    ) async {
        guard !targets.isEmpty else { return }
        for target in targets {
            if let slots = lsEndpointsByPane[target.paneID] {
                let remaining = slots.filter { slot in
                    !target.shouldEvict(
                        entryPluginID: Self.pluginID,
                        peer: slot.peer,
                        entryProcessID: slot.processID,
                        entryRuntimeID: slot.runtimeID,
                        recordedAt: slot.recordedAt,
                        isProcessAlive: isProcessAlive
                    )
                }
                lsEndpointsByPane[target.paneID] = remaining.isEmpty ? nil : remaining
            }
            if
                let pending = pendingStops[target.paneID],
                target.shouldEvict(
                    entryPluginID: Self.pluginID,
                    peer: pending.peer,
                    recordedAt: pending.recordedAt,
                    isProcessAlive: isProcessAlive
                ) {
                pending.task.cancel()
                pendingStops.removeValue(forKey: target.paneID)
            }
        }
    }

    public func shutdown() async {
        nativeStateTask?.cancel()
        nativeStateTask = nil
        knownDefaultConversations.removeAll()
        for task in formTasks.values {
            task.cancel()
        }
        formTasks.removeAll()
        nativeFormResponses.removeAll()
        nativeForms.removeAll()
        nativeFormSequences.removeAll()
        lsEndpointsByPane.removeAll()
        for pending in pendingStops.values {
            pending.task.cancel()
        }
        pendingStops.removeAll()
        await chatHistory.clear()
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
        additionalConfigFolders = (settings?["additional_config_folders"] as? [String] ?? []).filter { $0.hasPrefix("/") }
        nativeAuthentication = settings?["native_authentication"] as? String ?? ""
        let value = (settings?["command_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value, !value.isEmpty {
            command = value
        } else {
            command = "agy"
        }
    }

    public nonisolated var workflowCapabilities: AgentWorkflowCapabilities {
        .init(maximumInputBytes: 256 * 1_024, mediaTypes: ["image/png", "image/jpeg"])
    }

    public nonisolated var workflowComposer: AgentWorkflowComposer {
        .init(
            prompt: "> ",
            enclosedByRules: true,
            pendingInputHints: ["media attached"],
            coloredPlaceholders: [
                "Auto mode: edits & safe commands auto-approved (shift+tab to cycle)",
                "Plan mode: research & plan only (shift+tab to cycle)",
                "Accept-edits mode: file edits auto-approved (shift+tab to cycle)",
            ],
            usesMediaSummary: true
        )
    }

    public nonisolated var sessionRenameCommand: AgentSessionRenameCommand {
        .inline("/rename")
    }

    public nonisolated var workflowCLIVersionSupport: String? {
        Self.supportedCLIVersions
    }

    public nonisolated func supportsWorkflowCLI(_ version: String) -> Bool {
        Self.supportedVersion(version) != nil
    }

    static func supportedVersion(_ output: String) -> String? {
        output.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of: /(?:agy\s+)?(1\.[56]\.[0-9]+)/).map { String($0.output.1) }
    }

    func verifiedCLIVersion(_ executable: String, environment: [String: String] = [:]) async throws -> String {
        @Dependency(ProcessRunner.self) var process
        var environment = environment
        environment["TMUX_PANE"] = ""
        let check = try await process.run(executable, ["--version"], environment, 10)
        guard check.isSuccess else {
            throw AgentResumeConfigurationError("Could not verify the Antigravity CLI executable (exit status \(check.exitCode)).")
        }
        guard let version = Self.supportedVersion(check.stdoutString) else {
            let found = check.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AgentResumeConfigurationError("Unsupported Antigravity CLI version: \(found.isEmpty ? "unknown" : String(found.prefix(128))). Supported versions: \(Self.supportedCLIVersions).")
        }
        return version
    }

    static func standaloneArguments(_ arguments: [String], version: String) throws -> [String] {
        let arguments = try AgentResumeArguments.capture(arguments, values: resumeValues, flags: resumeFlags, ignoredValues: [], ignoredFlags: ["--no-server"])
        let is16 = version.hasPrefix("1.6.")
        var options = arguments[...], settings: [String: Any] = [:], remaining: [String] = []
        var hasAgentViewSetting = false
        while let key = options.popFirst() {
            if resumeFlags.contains(key) {
                remaining.append(key)
                continue
            }
            guard let value = options.popFirst() else { break }
            if key == "--settings" {
                guard let values = safeInlineSettings(value) else {
                    throw AgentResumeConfigurationError("Custom Antigravity settings must be managed in its terminal.")
                }
                hasAgentViewSetting = hasAgentViewSetting || values["agentViewOnStart"] != nil
                settings.merge(values) { _, latest in latest }
            } else {
                remaining += [key, value]
            }
        }
        if !is16, !hasAgentViewSetting {
            return arguments
        }
        // Agent View can still open with --no-server. Keep one conversation UI
        // per managed process, and remove this 1.6-only setting on downgrade.
        settings["agentViewOnStart"] = is16 ? false : nil
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        let inline = settings.isEmpty ? [] : ["--settings", String(decoding: data, as: UTF8.self)]
        return (is16 ? ["--no-server"] : []) + inline + remaining
    }

    /// Explicit manual workspace recovery guarantees safe standalone and display
    /// settings even when the source process lacked verified launch flags.
    static func standaloneManualArguments(_ arguments: [String], version: String) throws -> [String] {
        let captured = try Self.capture(arguments)
        let is16 = version.hasPrefix("1.6.")
        var options = captured[...], settings: [String: Any] = [:], remaining: [String] = []
        while let key = options.popFirst() {
            if resumeFlags.contains(key) {
                if key != "--no-server" {
                    remaining.append(key)
                }
                continue
            }
            guard let value = options.popFirst() else { break }
            if key == "--settings" {
                guard let values = safeInlineSettings(value) else {
                    throw AgentResumeConfigurationError("Custom Antigravity settings must be managed in its terminal.", blocksManualResume: true)
                }
                settings.merge(values) { _, latest in latest }
            } else {
                remaining += [key, value]
            }
        }
        settings["altScreenMode"] = "always"
        settings["showFeedbackSurvey"] = false
        settings["agentViewOnStart"] = is16 ? false : nil
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        guard let inline = String(bytes: data, encoding: .utf8) else {
            throw AgentResumeConfigurationError("Could not encode Antigravity startup settings.", blocksManualResume: true)
        }
        return (is16 ? ["--no-server"] : []) + ["--settings", inline] + remaining
    }

    public nonisolated func isSkippableRetryFeedback(_ lines: [String]) -> Bool {
        // The rating menu replaces the composer. Never match a survey copied into
        // the transcript above a newer prompt, dialog or draft.
        let rows = lines.suffix(12).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard
            let footer = rows.last, footer == "? for shortcuts" || footer.hasPrefix("? for shortcuts "),
            let error = rows.lastIndex(where: { $0.hasPrefix("Error ID: ") }),
            let id = rows[error].wholeMatch(of: #/Error ID: ([\da-fA-F-]{36})-\d+/#),
            UUID(uuidString: String(id.output.1)) != nil else { return false }
        let survey = rows.dropFirst(error + 1).dropLast().joined()
        let expected = "How's the CLI experience so far? Help us improve: [1] Good [2] Fine [3] Bad [0] Skip"
        return survey.filter { !$0.isWhitespace } == expected.filter { !$0.isWhitespace }
    }

    public nonisolated func promptAction(in lines: [String], directory _: String) -> AgentPromptAction? {
        isSkippableRetryFeedback(lines) ? .skipFeedback : nil
    }

    public nonisolated func workflowTranscript(conversationID: String, nativeTurnID: String, prompt: String, candidate: String) -> any AgentWorkflowTranscriptParser {
        AntigravityWorkflowTranscript(nativeTurnID: nativeTurnID, candidate: candidate)
    }
}
