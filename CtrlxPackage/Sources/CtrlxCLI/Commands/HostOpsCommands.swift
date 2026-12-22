import ArgumentParser
import Foundation

struct DashboardCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dashboard",
        abstract: "Show Host dashboard metrics (active rooms, Agent states, and usage telemetry)",
        aliases: ["usage"]
    )

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(method: "host.dashboard", options: options, timeoutSeconds: 30, responseLimit: 2 * 1_024 * 1_024)
        printResponse(response, json: options.json, method: "host.dashboard")
    }
}

struct AppCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "app",
        abstract: "Inspect and manage CtrlX Host application updates",
        subcommands: [AppUpdateCommand.self]
    )
}

struct AppUpdateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update",
        abstract: "Check for or install CtrlX app updates",
        subcommands: [AppUpdateCheckCommand.self, AppUpdateInstallCommand.self]
    )
}

struct AppUpdateCheckCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "check", abstract: "Check for available CtrlX updates on the local Host")
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "app update check")
        let response = try executeRequest(method: "app.update.check", options: options, timeoutSeconds: 60)
        printResponse(response, json: options.json)
    }
}

struct AppUpdateInstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Download and install an available CtrlX update (Tier 3B human-confirmed)"
    )
    @Option(name: .long, help: "Target version string (defaults to latest discovered update)") var version: String?
    @Option(name: .long, help: "Target build string (defaults to latest discovered update)") var build: String?
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "app update install")
        var params: [String: JSONValue] = [:]
        if let version, !version.isEmpty {
            params["version"] = .string(version)
        }
        if let build, !build.isEmpty {
            params["build"] = .string(build)
        }
        let response = try executeRequest(method: "app.update.install", params: params, options: options, timeoutSeconds: 180)
        printResponse(response, json: options.json)
    }
}

struct PairingCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pairing",
        abstract: "Inspect pairing state or generate/revoke local Host pairings",
        subcommands: [PairingStatusCommand.self, PairingCodeCommand.self, PairingUnpairCommand.self]
    )
}

struct PairingStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Show local Host pairing status and paired devices")
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "pairing status")
        let response = try executeRequest(method: "pairing.status", options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct PairingCodeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "code",
        abstract: "Generate a temporary pairing code for this Mac (Tier 3B human-confirmed)"
    )
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "pairing code")
        let response = try executeRequest(method: "pairing.code", options: options, timeoutSeconds: 150)
        if options.json {
            printResponse(response, json: true)
        } else if let code = response.result?["code"]?.stringValue {
            let expires = response.result?["expires_at"]?.stringValue ?? ""
            print("Pairing code: \(code)\(expires.isEmpty ? "" : " (expires \(expires))")")
        }
    }
}

struct PairingUnpairCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "unpair",
        abstract: "Unpair a device or all paired viewers (Tier 3B human-confirmed)"
    )
    @Argument(help: "Paired viewer ID to unpair (omit if using --all)") var deviceID: String?
    @Flag(name: .long, help: "Unpair all paired viewers") var all = false
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "pairing unpair")
        guard all || (deviceID?.isEmpty == false) else {
            throw ValidationError("Provide a device ID or --all.")
        }
        var params: [String: JSONValue] = [:]
        if all {
            params["all"] = .bool(true)
        } else if let deviceID {
            params["device_id"] = .string(deviceID)
        }
        let response = try executeRequest(method: "pairing.unpair", params: params, options: options, timeoutSeconds: 150)
        printResponse(response, json: options.json)
    }
}

struct LicenseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "license",
        abstract: "Inspect local Host license and trial status",
        subcommands: [LicenseStatusCommand.self]
    )
}

struct LicenseStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Read local Host license/trial state")
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "license status")
        let response = try executeRequest(method: "license.status", options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct FeishuCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "feishu",
        abstract: "Inspect local Host Feishu bridge status",
        subcommands: [FeishuStatusCommand.self]
    )
}

struct FeishuStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Read local Host Feishu integration state")
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "feishu status")
        let response = try executeRequest(method: "feishu.status", options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct CompletionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "completion",
        abstract: "Generate shell completion script for zsh, bash, or fish"
    )

    @Argument(help: "Target shell: zsh, bash, or fish") var shell: String

    func run() throws {
        let completionShell: CompletionShell
        switch shell.lowercased() {
        case "zsh": completionShell = .zsh
        case "bash": completionShell = .bash
        case "fish": completionShell = .fish
        default: throw ValidationError("Unsupported shell '\(shell)'. Use zsh, bash, or fish.")
        }
        print(CtrlxCLI.completionScript(for: completionShell))
    }
}
