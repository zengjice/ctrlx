import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

/// Native automation capabilities around the existing OpenCode sidecar transport.
/// Installation, supervision, state and telemetry keep their existing owner.
public actor OpenCodePluginCore: PluginCore, AgentWorkflowProviding, AgentSessionRenaming {
    public static let pluginID = "opencode"
    public nonisolated let sidecar: any PluginCore
    var command = "opencode"

    public init(sidecar: any PluginCore) {
        self.sidecar = sidecar
    }

    public func initialize(_ env: PluginEnv, host: any PluginHost) async throws {
        readSettings(env.settings)
        try await sidecar.initialize(env, host: host)
    }

    public func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
        await sidecar.handleIngress(frame)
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

    public func shutdown() async {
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
