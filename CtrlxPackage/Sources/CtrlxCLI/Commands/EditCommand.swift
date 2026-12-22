import ArgumentParser
import Foundation

struct EditCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "edit",
        abstract: "Open file in prompt editor (blocks until done)"
    )

    @Argument(help: "File path to edit") var file: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "edit")
        guard let paneId = options.pane ?? options.callingPaneId, !paneId.isEmpty else {
            try emitCLIError(code: "invalid_params", message: "TMUX_PANE not set and --pane not provided", json: options.json)
        }

        // This blocks until the user finishes editing in the app; check response.ok
        // and honor --json so $VISUAL/git callers detect cancellations and RPC errors.
        let response = try executeRequest(
            method: "editor.open",
            params: [
                "pane_id": .string(paneId),
                "file_path": .string(file),
            ],
            options: options
        )
        if options.json {
            printResponse(response, json: true)
        }
    }
}
