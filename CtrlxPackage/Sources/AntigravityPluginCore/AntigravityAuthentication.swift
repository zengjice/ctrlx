import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

public enum AntigravityAuthentication: String, CaseIterable, Sendable {
    case cli
    case gemini
    case adc

    public static let geminiKeychainAccount = AgentProviderKeychainAccount.account(pluginID: "antigravity", providerID: "gemini")
    public static var options: [AgentProviderOption] {
        [.init(id: "cli", name: "Current native CLI configuration"), .init(id: "gemini", name: "Gemini API key"), .init(id: "adc", name: "Application Default Credentials (ADC)")]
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
            throw AgentProviderError("Choose a supported native Antigravity authentication method.")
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
        var unset = launch.unsetEnvironment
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
            environment["AGY_ADC_AUTH"] = "false"
        } else if authentication == .adc {
            // Empty overrides a persisted Gemini-only provider. Credential
            // discovery and renewal stay with Google's native ADC implementation.
            settings["modelProvider"] = ""
            environment["AGY_ADC_AUTH"] = "true"
            environment.removeValue(forKey: "GEMINI_API_KEY")
            if !unset.contains("GEMINI_API_KEY") {
                unset.append("GEMINI_API_KEY")
            }
        } else {
            settings.removeValue(forKey: "modelProvider")
        }
        settings["altScreenMode"] = settings["altScreenMode"] ?? "always"
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        return .init(
            command: launch.command,
            args: ["--settings", String(decoding: data, as: UTF8.self)] + args,
            env: environment,
            unsetEnvironment: unset
        )
    }

    static func safeInlineSettings(_ value: String) -> [String: String]? {
        guard
            let values = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: String],
            !values.isEmpty, Set(values.keys).isSubset(of: ["altScreenMode", "modelProvider"]),
            values["altScreenMode"].map({ ["always", "default", "never"].contains($0) }) ?? true,
            values["modelProvider"].map({ ["", "gemini"].contains($0) }) ?? true else { return nil }
        return values
    }
}

extension AntigravityPluginCore {
    static func authenticationEnvironment(_ descriptor: AgentResumeDescriptor) throws -> [String: String] {
        guard descriptor.providerID == "adc" else { return [:] }
        let roots = descriptor.configurationRoots ?? [:]
        guard
            Set(roots.keys).isSubset(of: ["GOOGLE_APPLICATION_CREDENTIALS", "XDG_CONFIG_HOME"]),
            roots.values.allSatisfy({ $0.hasPrefix("/") && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) else {
            throw AgentResumeConfigurationError("The native ADC credential location cannot be restored safely.")
        }
        return roots
    }
}
