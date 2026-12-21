import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

/// Native automation capabilities around Antigravity CLI's native hooks.
/// Installation, supervision, state and telemetry keep their existing owner.
public actor AntigravityPluginCore: AgentPluginMaintenance, AgentWorkflowProviding, AgentPromptProviding, AgentSessionRenaming, PluginDeferredIngress, PluginAutomaticPermissionDelivery {
    public static let pluginID = "antigravity"
    public static let terminalLaunchArguments = ["--settings", #"{"altScreenMode":"always"}"#]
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
    /// ingress hooks. Stripped before forwarding frames to the sidecar.
    var lsEndpointsByPane: [String: (conversationID: String, endpoint: AntigravityLSEndpoint)] = [:]
    private let pluginVersion: String?
    var command = "agy"
    var additionalConfigFolders: [String] = []
    var nativeAuthentication = ""
    private struct PendingStop {
        let sequence: UInt64
        let task: Task<Void, Never>
    }

    private var pendingStops: [String: PendingStop] = [:]

    private func captureAndStripLSEndpoint(from frame: IngressFrame, payload: [String: Any]? = nil) -> IngressFrame {
        let addr = frame.context["CTRLX_AGY_LS_ADDRESS"]
        let csrf = frame.context["CTRLX_AGY_CSRF_TOKEN"]
        if let pane = frame.tmuxPane {
            let parsedPayload = payload ?? (try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any])
            let conversationID = parsedPayload?["conversationId"] as? String
            if
                let addr, let csrf, let conversationID, UUID(uuidString: conversationID) != nil,
                let endpoint = AntigravityLSEndpoint(address: addr, csrfToken: csrf) {
                lsEndpointsByPane[pane] = (conversationID: conversationID, endpoint: endpoint)
            } else if let conversationID, lsEndpointsByPane[pane]?.conversationID != conversationID {
                lsEndpointsByPane.removeValue(forKey: pane)
            }
        }
        guard addr != nil || csrf != nil else { return frame }
        var stripped = frame.context
        stripped.removeValue(forKey: "CTRLX_AGY_LS_ADDRESS")
        stripped.removeValue(forKey: "CTRLX_AGY_CSRF_TOKEN")
        return IngressFrame(pluginID: frame.pluginID, context: stripped, payload: frame.payload)
    }

    public func deferIngress(_ frame: IngressFrame, emit: @escaping @Sendable (PluginEvent) async -> Void) async -> Bool {
        guard
            let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
            let event = payload["hookEventName"] as? String,
            let pane = frame.tmuxPane, let sequence = payload["sourceSequence"] as? UInt64, sequence > 0 else { return false }
        let frame = captureAndStripLSEndpoint(from: frame, payload: payload)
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
        pendingStops[pane] = .init(sequence: sequence, task: task)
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
        let stripped = captureAndStripLSEndpoint(from: frame)
        return await sidecar.handleIngress(stripped)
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
        let target = try await bundledPluginVersion()
        let before = await sidecar.installStatus(configRoot: configRoot)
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
        let after = await sidecar.installStatus(configRoot: configRoot)
        guard
            case let .installed(version) = after, let version,
            AgentPluginResourceClient.isVersion(version),
            !AgentPluginResourceClient.updateAvailable(installed: version, bundled: target) else {
            throw AgentPluginInstallError("Antigravity did not confirm CtrlX plugin version \(target). Retry installation in this configuration folder.")
        }
        return (after, true)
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
