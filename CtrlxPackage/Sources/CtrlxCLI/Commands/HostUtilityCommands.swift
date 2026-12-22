import ArgumentParser
import Foundation

private func validateLocalUtilityTarget(_ options: GlobalOptions) throws {
    try rejectRemoteHost(options, command: "cache/relay")
    guard options.pane == nil, options.room == nil, options.window == nil else { throw ValidationError("This command targets the Mac owning --socket; Room/window/pane selectors are not supported.") }
}

struct CacheCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cache", abstract: "Inspect or clean this Mac's file and network caches", subcommands: [CacheInfoCommand.self, CacheCleanCommand.self])
}

struct CacheInfoCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "info", abstract: "Show paths, sizes and reclaimable file cache bytes")
    @OptionGroup var options: GlobalOptions
    var method: String {
        "cache.info"
    }

    func parameters() throws -> [String: JSONValue] {
        try validateLocalUtilityTarget(options)
        return [:]
    }
}

struct CacheCleanCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "clean", abstract: "Remove expired file copies or clear network responses; active file copies are retained")
    @Option(help: "files (default), network or all") var kind = "files"
    @OptionGroup var options: GlobalOptions
    var method: String {
        "cache.clean"
    }

    func parameters() throws -> [String: JSONValue] {
        try validateLocalUtilityTarget(options)
        guard ["files", "network", "all"].contains(kind) else { throw ValidationError("Choose --kind files, network or all.") }
        return ["kind": .string(kind)]
    }
}

struct RelayCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "relay", abstract: "Check the Host's configured Relay", subcommands: [RelaySpeedTestCommand.self])
}

struct RelaySpeedTestCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "speed-test", abstract: "Measure latency, jitter and upload/download Mbps; transfers up to 8 MiB counted toward Relay quota")
    @Option(help: "Override the configured Relay URL; credentials remain scoped to that server") var server: String?
    @OptionGroup var options: GlobalOptions
    var method: String {
        "relay.speedTest"
    }

    var timeout: TimeInterval {
        110
    }

    func parameters() throws -> [String: JSONValue] {
        try validateLocalUtilityTarget(options)
        guard let server else { return [:] }
        guard let url = URLComponents(string: server), ["ws", "wss", "http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil, url.user == nil, url.password == nil else { throw ValidationError("Use a Relay URL without embedded credentials.") }
        return ["server": .string(server)]
    }
}
