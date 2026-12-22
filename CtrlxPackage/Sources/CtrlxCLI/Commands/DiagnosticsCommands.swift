import ArgumentParser
import Foundation

enum CLIBuildInfo {
    static var executable: URL {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    }

    static var version: String {
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bundle = app.pathExtension == "app" ? Bundle(url: app) : nil
        let version = bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = bundle?.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return version.map { "\($0) (\(build ?? "unknown"))" } ?? "development"
    }

    static func details(socket: String?) -> [String: JSONValue] {
        ["version": .string(version), "executable": .string(executable.path), "socket": .string(socket ?? SocketClient.socketPath)]
    }
}

struct VersionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "version", abstract: "Show this CLI's build and socket without connecting")
    @OptionGroup var options: GlobalOptions
    func run() throws {
        printResponse(.init(id: UUID().uuidString, result: CLIBuildInfo.details(socket: options.socket)), json: options.json)
    }
}

struct DoctorCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "doctor", abstract: "Read CLI/App/API diagnostics; optionally check an Agent skills/hooks installation")
    @Option(help: "Agent plugin ID, such as codex or claude-code") var agent: String?
    @Option(help: "Agent configuration folder; requires --agent") var configRoot: String?
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "doctor")
        guard options.pane == nil, options.room == nil, options.window == nil, configRoot == nil || agent != nil else { throw ValidationError("Doctor is local-App scoped; --config-root requires --agent.") }
        let response = try executeLocalRequest(method: "system.diagnostics", params: [:], options: options)
        var result: [String: JSONValue] = ["cli": .object(CLIBuildInfo.details(socket: options.socket)), "host": .object(response.result ?? [:])]
        if let agent {
            let p = try AgentPluginOptions.parameters(id: agent, configRoot: configRoot, options: options)
            let installation = try executeLocalRequest(method: "agentPlugin.status", params: p, options: options, timeout: 60)
            result["agent_plugin"] = .object(installation.result ?? [:])
        }
        printResponse(.init(id: response.id, result: result), json: options.json, method: "system.diagnostics")
    }
}

struct AgentPluginCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "agent-plugin", abstract: "Maintain the Agent's bundled CtrlX skills/hooks (sidecars use plugin update)", subcommands: [AgentPluginStatusCommand.self, AgentPluginInstallCommand.self, AgentPluginReinstallCommand.self, AgentPluginUninstallCommand.self])
}

struct AgentPluginOptions: ParsableArguments {
    @Argument(help: "Agent plugin ID: codex, traex, claude-code or antigravity") var id: String
    @Option(help: "Agent configuration folder on this Mac") var configRoot: String?
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        try Self.parameters(id: id, configRoot: configRoot, options: options)
    }

    static func parameters(id: String, configRoot: String?, options: GlobalOptions) throws -> [String: JSONValue] {
        try rejectRemoteHost(options, command: "agent-plugin")
        guard options.pane == nil, options.room == nil, options.window == nil else { throw ValidationError("Agent plugins are installed on the Mac owning this socket; target overrides are not supported.") }
        guard !id.isEmpty, configRoot?.isEmpty != true else { throw ValidationError("Provide an Agent ID and a nonempty configuration folder.") }
        var p: [String: JSONValue] = ["plugin_id": .string(id)]
        if let configRoot {
            p["config_root"] = .string(localCLIPath(configRoot))
        }
        return p
    }
}

protocol AgentPluginRPCCommand: LocalRPCCommand {
    var installation: AgentPluginOptions { get }
}

extension AgentPluginRPCCommand {
    var options: GlobalOptions {
        installation.options
    }

    var timeout: TimeInterval {
        300
    }

    func parameters() throws -> [String: JSONValue] {
        try installation.parameters()
    }
}

struct AgentPluginStatusCommand: AgentPluginRPCCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Show installed/bundled versions and the resolved configuration folder")
    @OptionGroup var installation: AgentPluginOptions
    var method: String {
        "agentPlugin.status"
    }
}

struct AgentPluginInstallCommand: AgentPluginRPCCommand {
    static let configuration = CommandConfiguration(commandName: "install", abstract: "Install missing or newer skills/hooks without downgrading", aliases: ["update"])
    @OptionGroup var installation: AgentPluginOptions
    var method: String {
        "agentPlugin.install"
    }
}

struct AgentPluginReinstallCommand: AgentPluginRPCCommand {
    static let configuration = CommandConfiguration(commandName: "reinstall", abstract: "Refresh bundled skills even at the same version; preserve unchanged hooks")
    @OptionGroup var installation: AgentPluginOptions
    var method: String {
        "agentPlugin.reinstall"
    }
}

struct AgentPluginUninstallCommand: AgentPluginRPCCommand {
    static let configuration = CommandConfiguration(commandName: "uninstall", abstract: "Remove CtrlX skills/hooks from this Agent configuration")
    @OptionGroup var installation: AgentPluginOptions
    var method: String {
        "agentPlugin.uninstall"
    }
}
