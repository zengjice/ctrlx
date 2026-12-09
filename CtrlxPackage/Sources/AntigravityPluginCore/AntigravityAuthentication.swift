import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

public enum AntigravityAuthentication: String, CaseIterable, Sendable {
    case cli
    case gemini

    public static let geminiKeychainAccount = AgentProviderKeychainAccount.account(pluginID: "antigravity", providerID: "gemini")
    public static var options: [AgentProviderOption] {
        [.init(id: "cli", name: "Current native CLI configuration"), .init(id: "gemini", name: "Gemini API key")]
    }
}

extension AntigravityPluginCore: AgentProviderSelecting {
    public func providerOptions() -> [AgentProviderOption] {
        AntigravityAuthentication.options
    }

    public func commandForLaunch(projectPath: String, providerID: String?) async throws -> LaunchCommand? {
        guard let launch = await sidecar.commandForLaunch(projectPath: projectPath) else { return nil }
        return try await authenticated(launch, providerID: providerID ?? nativeAuthentication)
    }

    func authenticated(_ launch: LaunchCommand, providerID: String?) async throws -> LaunchCommand {
        let id = providerID.flatMap { $0.isEmpty ? nil : $0 } ?? "cli"
        guard let authentication = AntigravityAuthentication(rawValue: id) else {
            throw AgentProviderError("Choose Current native CLI configuration or Gemini API key for Antigravity.")
        }
        var args: [String] = []
        var settings: [String: String] = [:]
        var remaining = launch.args[...]
        while let value = remaining.popFirst() {
            if value == "--settings" {
                guard let json = remaining.popFirst(), let values = Self.safeInlineSettings(json) else {
                    throw AgentProviderError("Custom Antigravity settings must be managed in its terminal.")
                }
                settings.merge(values) { _, latest in latest }
            } else {
                args.append(value)
            }
        }
        var environment = launch.env
        environment[AgentProviderEnvironment.markerKey] = id
        if authentication == .gemini {
            @Dependency(SecretsService.self) var secrets
            let key: String?
            do { key = try await secrets.loadSecret(AntigravityAuthentication.geminiKeychainAccount) }
            catch { throw AgentProviderError("The Antigravity Gemini API key could not be read from Keychain.") }
            guard let key, !key.isEmpty else {
                throw AgentProviderError("Save a Gemini API key in Settings → Agents → Antigravity CLI before starting this Agent.")
            }
            settings["modelProvider"] = "gemini"
            environment["GEMINI_API_KEY"] = key
        } else {
            settings.removeValue(forKey: "modelProvider")
        }
        settings["altScreenMode"] = settings["altScreenMode"] ?? "always"
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        return .init(
            command: launch.command,
            args: ["--settings", String(decoding: data, as: UTF8.self)] + args,
            env: environment,
            unsetEnvironment: launch.unsetEnvironment
        )
    }

    static func safeInlineSettings(_ value: String) -> [String: String]? {
        guard
            let values = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: String],
            !values.isEmpty, Set(values.keys).isSubset(of: ["altScreenMode", "modelProvider"]),
            values["altScreenMode"].map({ ["always", "default", "never"].contains($0) }) ?? true,
            values["modelProvider"].map({ $0 == "gemini" }) ?? true else { return nil }
        return values
    }
}
