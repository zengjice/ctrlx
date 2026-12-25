import CtrlxNetworking
import Foundation

/// Native recovery is optional and does not change the sidecar wire contract.
public protocol AgentSessionResuming: PluginCore {
    func recoveryDescriptor(sessionID: String, projectPath: String, invocation: AgentResumeInvocation?) async throws -> AgentResumeDescriptor
    func commandForResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch
    func commandForExitAndResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentRestartLaunch
    func commandForLogoutAndResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch
    func automaticResumeUnavailableReason(_ descriptor: AgentResumeDescriptor, currentVersion: String?) async -> String?
    func allowsHistoryRecovery(unavailableCaptureReason: String?) async -> Bool
    func manualResumeUnavailableReason(_ descriptor: AgentResumeDescriptor, unavailableCaptureReason: String?) async -> String?
    func canManuallyResume(_ descriptor: AgentResumeDescriptor, unavailableCaptureReason: String?) async -> Bool
    func commandForManualResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch
}

public extension AgentSessionResuming {
    func commandForExitAndResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentRestartLaunch {
        try await AgentRestartLaunch(resume: commandForResume(descriptor))
    }

    func commandForLogoutAndResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
        throw AgentResumeConfigurationError("This Agent does not support logging out and resuming.")
    }

    func automaticResumeUnavailableReason(_ descriptor: AgentResumeDescriptor, currentVersion: String?) async -> String? {
        if let reason = descriptor.automaticResumeUnavailableReason {
            return reason
        }
        guard let recorded = descriptor.cliVersion, currentVersion == recorded else {
            return "The Agent CLI changed or is unavailable. Choose Resume to reopen it explicitly."
        }
        return nil
    }

    func allowsHistoryRecovery(unavailableCaptureReason _: String?) async -> Bool {
        true
    }

    func manualResumeUnavailableReason(_: AgentResumeDescriptor, unavailableCaptureReason _: String?) async -> String? {
        nil
    }

    func canManuallyResume(_ descriptor: AgentResumeDescriptor, unavailableCaptureReason: String?) async -> Bool {
        await manualResumeUnavailableReason(descriptor, unavailableCaptureReason: unavailableCaptureReason) == nil
    }

    func commandForManualResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
        try await commandForResume(descriptor)
    }
}

/// The Host checks readiness with the same exported environment it will use
/// to resume, before stopping the active process.
public struct AgentRestartLaunch: Sendable {
    public let resume: AgentForkLaunch
    public let logoutBeforeResume: Bool
    public let checkReadiness: (@Sendable ([String: String]) async throws -> Void)?

    public init(
        resume: AgentForkLaunch,
        logoutBeforeResume: Bool = false,
        checkReadiness: (@Sendable ([String: String]) async throws -> Void)? = nil
    ) {
        self.resume = resume
        self.logoutBeforeResume = logoutBeforeResume
        self.checkReadiness = checkReadiness
    }
}

public extension AgentForkLaunch {
    /// Run both commands under the same scoped environment, after the old Agent
    /// exits. A failed logout must not silently resume the still-signed-in account.
    func loggingOutFirst(arguments: [String], executable: String? = nil) -> AgentForkLaunch {
        func quote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let logout = ([executable ?? command.command] + arguments).map(quote).joined(separator: " ")
        let resume = ([command.command] + command.args).map(quote).joined(separator: " ")
        let script = "if \(logout); then exec \(resume); else printf '%s\\n' 'Logout failed. Resume was not started. Check the error above and retry manually.' >&2; exit 1; fi"
        return AgentForkLaunch(
            command: LaunchCommand(command: "/bin/sh", args: ["-c", script], env: command.env, unsetEnvironment: command.unsetEnvironment),
            unsetEnvironment: unsetEnvironment
        )
    }
}

/// Transient process evidence. Raw argv may contain a prompt; never persist this value.
public struct AgentResumeInvocation: Sendable {
    public let executable: String
    public let arguments: [String]
    public let configurationRoots: [String: String]
    public let providerID: String?
    public let version: String?
    /// Version bound to the running process, rather than its current disk path.
    public let processVersion: String?
    /// Verified live model selection for native Fork or Resume. Plugins encode
    /// only supported model/effort options into the recovery descriptor.
    public var modelSelection: AgentModelSelection?
    /// Non-sensitive presence indicator for `GEMINI_API_KEY` in the live process
    /// environment. Never stores or persists secret values.
    public let hasGeminiAPIKey: Bool
    /// Verified live working directory of the source Agent pane when available.
    public var workingDirectory: String?

    public init(
        executable: String,
        arguments: [String],
        configurationRoots: [String: String] = [:],
        providerID: String? = nil,
        version: String? = nil,
        processVersion: String? = nil,
        modelSelection: AgentModelSelection? = nil,
        hasGeminiAPIKey: Bool = false,
        workingDirectory: String? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.configurationRoots = configurationRoots
        self.providerID = providerID
        self.version = version
        self.processVersion = processVersion
        self.modelSelection = modelSelection
        self.hasGeminiAPIKey = hasGeminiAPIKey
        self.workingDirectory = workingDirectory
    }
}

/// Only verified identity, configuration location and whitelisted invocation options.
public struct AgentResumeDescriptor: Codable, Equatable, Sendable {
    public let pluginID: String
    public let sessionID: String
    public let projectPath: String
    public let configurationRoot: String
    public let usesDefaultConfiguration: Bool
    public let executable: String?
    public let cliVersion: String?
    /// Process-bound source evidence; old descriptors decode without granting it.
    public let sourceProcessVersion: String?
    public let arguments: [String]
    /// Capture-time hint. Native plugins may reevaluate compatibility at resume.
    public let automaticResumeUnavailableReason: String?
    /// Non-sensitive Provider identity recorded by the launch environment.
    public let providerID: String?
    /// Native configuration locations only; never credentials or inline JSON.
    public let configurationRoots: [String: String]?

    public init(
        pluginID: String, sessionID: String, projectPath: String, configurationRoot: String, usesDefaultConfiguration: Bool,
        executable: String? = nil, cliVersion: String? = nil, sourceProcessVersion: String? = nil, arguments: [String] = [],
        automaticResumeUnavailableReason: String? = "The original process invocation was not recorded.",
        providerID: String? = nil,
        configurationRoots: [String: String]? = nil
    ) {
        self.pluginID = pluginID
        self.sessionID = sessionID
        self.projectPath = projectPath
        self.configurationRoot = configurationRoot
        self.usesDefaultConfiguration = usesDefaultConfiguration
        self.cliVersion = cliVersion
        self.sourceProcessVersion = sourceProcessVersion
        self.executable = executable
        self.arguments = arguments
        self.automaticResumeUnavailableReason = automaticResumeUnavailableReason
        self.providerID = providerID
        self.configurationRoots = configurationRoots
    }
}

/// Options are owned by each native plugin. Positional prompts, source resume IDs,
/// images and telemetry overrides are deliberately excluded from the saved argv.
public enum AgentResumeArguments {
    public static func capture(
        _ arguments: [String], values: Set<String>, flags: Set<String>,
        ignoredValues: Set<String>, ignoredFlags: Set<String>, aliases: [String: String] = [:],
        configKeys: Set<String> = [], ignoredConfigPrefixes: Set<String> = [],
        valueOverrides: [(String, String)] = [], configOverrides: [String: String] = [:],
        forbiddenPositionals: Set<String> = []
    ) throws -> [String] {
        var result: [String] = []
        var index = 0
        while index < arguments.count {
            let raw = arguments[index]
            index += 1
            if raw == "--" {
                if let command = arguments[index...].first, forbiddenPositionals.contains(command) {
                    throw AgentResumeConfigurationError("A native subcommand must be restored in its own terminal: \(command)")
                }
                break
            }
            guard raw.hasPrefix("-") else {
                guard !forbiddenPositionals.contains(raw) else {
                    throw AgentResumeConfigurationError("A native subcommand must be restored in its own terminal: \(raw)")
                }
                continue
            }
            let parts = raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = aliases[String(parts[0])] ?? String(parts[0])
            let inline = parts.count == 2 ? String(parts[1]) : nil
            func value() throws -> String {
                if let inline {
                    return inline
                }
                guard index < arguments.count else { throw AgentResumeConfigurationError("A startup option has no value: \(key)") }
                defer { index += 1 }
                return arguments[index]
            }
            if ignoredFlags.contains(key) {
                continue
            }
            if ignoredValues.contains(key) {
                _ = try value()
                continue
            }
            if key == "--config" {
                let override = try value()
                let name = override.split(separator: "=", maxSplits: 1).first.map(String.init) ?? ""
                if name.hasPrefix("otel.") || ignoredConfigPrefixes.contains(where: name.hasPrefix) {
                    continue
                }
                guard configKeys.contains(name), override.contains("=") else {
                    throw AgentResumeConfigurationError("A custom startup configuration cannot be restored automatically: \(name)")
                }
                if configOverrides[name] == nil {
                    result += [key, override]
                }
            } else if values.contains(key) {
                let captured = try value()
                if !valueOverrides.contains(where: { $0.0 == key }) {
                    result += [key, captured]
                }
            } else if flags.contains(key), inline == nil {
                result.append(key)
            } else {
                throw AgentResumeConfigurationError("An unsupported startup option must be restored manually: \(key)")
            }
        }
        return result + valueOverrides.flatMap { [$0.0, $0.1] }
            + configOverrides.sorted { $0.key < $1.key }.flatMap { ["--config", "\($0.key)=\($0.value)"] }
    }
}

public struct AgentResumeConfigurationError: LocalizedError, Sendable {
    public let message: String
    public let blocksManualResume: Bool

    public init(_ message: String, blocksManualResume: Bool = false) {
        self.message = message
        self.blocksManualResume = blocksManualResume
    }

    public var errorDescription: String? {
        message
    }
}
