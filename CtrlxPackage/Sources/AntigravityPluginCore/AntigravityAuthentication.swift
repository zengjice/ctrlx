import CoreFoundation
import CtrlxCommon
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
        let authenticated = try await authenticated(launch, providerID: providerID ?? nativeAuthentication)
        @Dependency(AgentResumeExecutableClient.self) var executables
        let executable = try await executables.resolve(nil, authenticated.command)
        let version = try await verifiedCLIVersion(executable, environment: authenticated.env)
        let arguments = try Self.standaloneArguments(authenticated.args, version: version)
        return .init(command: executable, args: arguments, env: authenticated.env, unsetEnvironment: authenticated.unsetEnvironment)
    }

    func authenticated(_ launch: LaunchCommand, providerID: String?) async throws -> LaunchCommand {
        let id = providerID.flatMap { $0.isEmpty ? nil : $0 } ?? "cli"
        guard let authentication = AntigravityAuthentication(rawValue: id) else {
            throw AgentProviderError("Choose a supported native Antigravity authentication method.")
        }
        var args: [String] = []
        var settings: [String: Any] = [:]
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
        settings["showFeedbackSurvey"] = settings["showFeedbackSurvey"] ?? false
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        return .init(
            command: launch.command,
            args: ["--settings", String(decoding: data, as: UTF8.self)] + args,
            env: environment,
            unsetEnvironment: unset
        )
    }

    static func safeInlineSettings(_ value: String) -> [String: Any]? {
        guard
            let values = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
            !values.isEmpty, Set(values.keys).isSubset(of: ["altScreenMode", "modelProvider", "agentViewOnStart", "showFeedbackSurvey"]),
            values["altScreenMode"].map({ ["always", "default", "never"].contains($0 as? String ?? "") }) ?? true,
            values["modelProvider"].map({ ($0 as? String).map(["", "gemini"].contains) ?? false }) ?? true,
            values["agentViewOnStart"].map({ value in
                guard let boolean = value as? NSNumber else { return false }
                return CFGetTypeID(boolean) == CFBooleanGetTypeID() && !boolean.boolValue
            }) ?? true,
            values["showFeedbackSurvey"].map({ value in
                guard let boolean = value as? NSNumber else { return false }
                return CFGetTypeID(boolean) == CFBooleanGetTypeID()
            }) ?? true else { return nil }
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
