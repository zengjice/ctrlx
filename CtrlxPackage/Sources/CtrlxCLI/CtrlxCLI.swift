import ArgumentParser
import Foundation

@main
struct CtrlxCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ctrlx",
        abstract: "Control CtrlX from the command line",
        version: CLIBuildInfo.version,
        subcommands: [
            // Rooms
            ListRoomsCommand.self,
            NewRoomCommand.self,
            SelectRoomCommand.self,
            CurrentRoomCommand.self,
            CloseRoomCommand.self,
            RoomStateCommand.self,
            SetTitleCommand.self,
            SetColorCommand.self,
            SetEmojiCommand.self,
            SetPinnedCommand.self,
            FindEmojiCommand.self,
            // Windows
            ListWindowsCommand.self,
            NewWindowCommand.self,
            SelectWindowCommand.self,
            RenameWindowCommand.self,
            CloseWindowCommand.self,
            // Panes
            ListPanesCommand.self,
            SplitPaneCommand.self,
            SelectPaneCommand.self,
            CapturePaneCommand.self,
            SetProgressCommand.self,
            // Input
            SendCommand.self,
            SendKeyCommand.self,
            // Notifications
            NotifyCommand.self,
            // Editor
            EditCommand.self,
            // Projects
            ListProjectsCommand.self,
            StartProjectCommand.self,
            // Plugins
            PluginCommand.self,
            AgentPluginCommand.self,
            AgentCommand.self,
            HostsCommand.self,
            WorkflowCommand.self,
            ContextCommand.self,
            OrbieCommand.self,
            NotesCommand.self,
            CacheCommand.self,
            RelayCommand.self,
            // Layouts
            ApplyCommand.self,
            // Utility
            PingCommand.self,
            VersionCommand.self,
            DoctorCommand.self,
            WaitReadyCommand.self,
            CapabilitiesCommand.self,
            IdentifyCommand.self,
            BrowserCommand.self,
            SimulatorCommand.self,
        ]
    )
}

/// Global options shared across all commands.
struct GlobalOptions: ParsableArguments {
    @Option(name: .long, help: "Custom socket path") var socket: String?

    @Flag(name: .long, help: "Output as JSON") var json = false

    @Option(name: .long, help: "Target specific pane") var pane: String?

    @Option(name: [.long, .customLong("session")], help: "Target a specific room") var room: String?

    @Option(name: .long, help: "Target specific window") var window: String?

    /// The pane ID for the calling shell, derived from `$TMUX_PANE`.
    ///
    /// Returns `nil` when running outside tmux. Each command decides whether
    /// to fall back to this value based on which targeting flags it actually
    /// consumes — irrelevant flags should not suppress the fallback.
    var callingPaneId: String? {
        let envPane = ProcessInfo.processInfo.environment["TMUX_PANE"]
        return envPane?.isEmpty == false ? envPane : nil
    }
}

/// Helper to send a request and handle common error reporting.
func executeRequest(
    method: String,
    params: [String: JSONValue] = [:],
    options: GlobalOptions,
    timeoutSeconds: TimeInterval? = nil,
    responseLimit: Int? = nil
) throws -> JSONRPCResponse {
    let request = JSONRPCRequest(
        id: UUID().uuidString,
        method: method,
        params: params
    )
    let response: JSONRPCResponse
    do {
        response = try SocketClient.send(request, socketPath: options.socket, timeoutSeconds: timeoutSeconds, responseLimit: responseLimit)
    } catch {
        if options.json {
            let message = (error as? CLIError)?.description ?? error.localizedDescription
            printResponse(.init(id: request.id, error: .init(code: "transport_error", message: message)), json: true)
            throw ExitCode.failure
        }
        throw error
    }
    if !response.ok, let error = response.error {
        // Honor --json on the error path too: scripted callers parsing stdout
        // get the full {"ok":false,"error":{...}} response instead of prose.
        // Either way exit non-zero so shell scripts can branch on failure —
        // `CleanExit.message` would print to stdout and exit 0.
        if options.json {
            printResponse(response, json: true)
        } else {
            FileHandle.standardError.write(Data("Error: \(error.message)\n".utf8))
        }
        throw ExitCode.failure
    }
    return response
}

/// Prints a response as JSON or as formatted text.
func printResponse(_ response: JSONRPCResponse, json: Bool) {
    if json {
        if
            let data = try? JSONEncoder().encode(response),
            let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    } else if let result = response.result {
        if
            let data = try? JSONEncoder().encode(result),
            let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }
}
