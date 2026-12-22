import ArgumentParser
import Foundation

struct SendCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "send",
        abstract: "Send text to focused/specified pane"
    )

    @Argument(help: "Text to send") var text: String

    @Flag(name: .long, help: "Send a trailing Enter keypress after the text") var enter = false

    @OptionGroup var options: GlobalOptions

    func run() throws {
        var params: [String: JSONValue] = ["text": .string(text)]
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        if enter {
            params["enter"] = .bool(true)
        }
        let response = try executeRequest(method: "input.send_text", params: params, options: options)
        printResponse(response, json: options.json)
    }
}

struct SendKeyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "send-key",
        abstract: "Send a key press"
    )

    @Argument(help: "Key name: enter, tab, escape, backspace, delete, up, down, left, right, space") var key: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        var params: [String: JSONValue] = ["key": .string(key)]
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(method: "input.send_key", params: params, options: options)
        printResponse(response, json: options.json)
    }
}

struct PasteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "paste",
        abstract: "Bracketed-paste text (up to 64 KiB) safely into a pane via tmux paste-buffer"
    )

    @Argument(help: "Text to paste (omit when using --text, --file, or --stdin)") var positionalText: String?
    @Option(name: .long, help: "Inline text to paste") var text: String?
    @Option(name: .long, help: "Local UTF-8 file to paste") var file: String?
    @Flag(name: .long, help: "Read text to paste from stdin") var stdin = false
    @OptionGroup var options: GlobalOptions

    func resolvedContent() throws -> String {
        let sources = [positionalText != nil, text != nil, file != nil, stdin].filter { $0 }.count
        guard sources == 1 else {
            throw ValidationError("Specify exactly one of <text>, --text, --file, or --stdin.")
        }
        let content: String
        if let positionalText {
            content = positionalText
        } else if let text {
            content = text
        } else if let file {
            let data = try Data(contentsOf: URL(fileURLWithPath: localCLIPath(file)))
            guard let decoded = String(data: data, encoding: .utf8) else {
                throw ValidationError("--file must be valid UTF-8.")
            }
            content = decoded
        } else {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let decoded = String(data: data, encoding: .utf8) else {
                throw ValidationError("stdin must be valid UTF-8.")
            }
            content = decoded
        }
        guard content.utf8.count <= 64 * 1_024 else {
            throw ValidationError("Paste text exceeds 64 KiB.")
        }
        return content
    }

    func run() throws {
        let content = try resolvedContent()
        var params: [String: JSONValue] = ["text": .string(content)]
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(method: "input.paste", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct SendRawCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "send-raw",
        abstract: "Send raw hexadecimal bytes (e.g. control sequences) directly to a pane"
    )

    @Option(name: .long, help: "Even-length hex string (e.g. 1b5b41 for Up arrow)") var hex: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let cleaned = hex.replacingOccurrences(of: " ", with: "")
        guard
            !cleaned.isEmpty, cleaned.count.isMultiple(of: 2),
            cleaned.allSatisfy(\.isHexDigit) else {
            throw ValidationError("--hex must be a non-empty even-length hexadecimal string.")
        }
        var params: [String: JSONValue] = ["hex": .string(cleaned)]
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(method: "input.send_raw", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct DropFilesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "drop-files",
        abstract: "Shell-quote and paste one or more file paths into a pane (Tier 3A operator)"
    )

    @Argument(help: "One or more paths on the target Host") var paths: [String]
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard !paths.isEmpty else {
            throw ValidationError("Provide at least one file path.")
        }
        var params: [String: JSONValue] = [
            "paths": .array(paths.map { .string(hostPathParameter($0, options: options)) }),
        ]
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(method: "input.drop_files", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}
