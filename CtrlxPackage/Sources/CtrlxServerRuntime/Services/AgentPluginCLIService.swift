import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

@MainActor
package enum AgentPluginCLIService {
    package nonisolated static let methods = ["agentPlugin.status", "agentPlugin.install", "agentPlugin.reinstall", "agentPlugin.uninstall"]

    package static func handle(_ request: JSONRPCRequest, installations: AgentPluginInstallations) async -> JSONRPCResponse {
        let p = request.params
        guard
            methods.contains(request.method), Set(p.keys).isSubset(of: ["plugin_id", "config_root"]),
            let id = p["plugin_id"]?.stringValue,
            ["codex", "traex", "claude-code", "antigravity"].contains(id),
            p["config_root"] == nil || p["config_root"]?.stringValue?.hasPrefix("/") == true else {
            return .invalidParams(id: request.id, "Expected a bundled Agent plugin_id and optional absolute config_root.")
        }
        let location = AgentPluginLocation(pluginID: id, configRoot: p["config_root"]?.stringValue)
        guard !installations.isStopping else {
            return .init(id: request.id, error: .init(code: "shutting_down", message: "CtrlX is shutting down. Retry after restarting CtrlX."))
        }
        guard !installations.isBusy(location) else {
            return .init(id: request.id, error: .init(code: "busy", message: "This Agent plugin configuration is being checked or changed. Retry when it finishes."))
        }
        switch request.method {
        case "agentPlugin.install": await installations.install(location)
        case "agentPlugin.reinstall": await installations.reinstall(location)
        case "agentPlugin.uninstall": await installations.uninstall(location)
        default: await installations.refresh(location)
        }
        if installations.isStopping || Task.isCancelled {
            return .init(id: request.id, error: .init(code: "shutting_down", message: "Operation cancelled because CtrlX is shutting down."))
        }
        guard let state = installations.installations[location] else { return .internalError(id: request.id, "Agent plugin status is unavailable.") }
        if request.method != "agentPlugin.status" {
            if let error = state.error {
                return .init(id: request.id, error: .init(code: "installation_failed", message: error))
            }
            if state.status == .agentUnavailable {
                return .init(id: request.id, error: .init(code: "agent_unavailable", message: "The Agent plugin is disabled or its CLI is unavailable."))
            }
            if case let .checkFailed(message) = state.status {
                return .init(id: request.id, error: .init(code: "check_failed", message: message))
            }
        }
        var value: [String: JSONValue] = [
            "plugin_id": .string(id), "config_root": location.configRoot.map(JSONValue.string) ?? .null,
            "bundled_version": state.bundledVersion.map(JSONValue.string) ?? .null,
            "update_available": .bool(state.updateAvailable),
        ]
        switch state.status {
        case let .installed(version): value["status"] = .string("installed")
            value["installed_version"] = version.map(JSONValue.string) ?? .null
        case .notInstalled: value["status"] = .string("not_installed")
        case .agentUnavailable: value["status"] = .string("agent_unavailable")
        case let .checkFailed(message): value["status"] = .string("check_failed")
            value["error"] = .string(message)
        case nil: value["status"] = .string("unknown")
        }
        if let error = state.error {
            value["error"] = .string(error)
        }
        let installed: String? = if case let .installed(version) = state.status {
            version
        } else {
            nil
        }
        value["components"] = .object([
            "installed": .object(components(installed)),
            "bundled": .object(components(state.bundledVersion)),
        ])
        return .init(id: request.id, result: value)
    }

    private static func components(_ version: String?) -> [String: JSONValue] {
        guard let version else { return ["skills": .null, "hooks": .null] }
        let parts = version.components(separatedBy: " + hooks ")
        return [
            "skills": parts.first.flatMap { AgentPluginResourceClient.isVersion($0) ? .string($0) : nil } ?? .null,
            "hooks": parts.count == 2 && AgentPluginResourceClient.isVersion(parts[1]) ? .string(parts[1]) : .null,
        ]
    }
}
