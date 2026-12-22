import ArgumentParser
import Foundation

struct FilesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "files",
        abstract: "Inspect and manage Host-backed File Tabs and remote Host files",
        subcommands: [
            FilesTabsCommand.self,
            FilesOpenCommand.self,
            FilesCloseCommand.self,
            FilesListCommand.self,
            FilesInfoCommand.self,
            FilesRepoInfoCommand.self,
            FilesReadCommand.self,
            FilesDownloadCommand.self,
            FilesSaveMarkdownCommand.self,
            FilesUploadCommand.self,
            FilesSearchCommand.self,
        ]
    )
}

/// Resolves a path parameter for the target Host: expands locally ONLY when
/// targeting the local Host; preserves remote Host paths verbatim so local
/// `~` or relative CWD expansion never corrupts a remote Mac's path.
func hostPathParameter(_ path: String, options: GlobalOptions) -> String {
    options.remoteHostID == nil ? localCLIPath(path) : path
}

struct FilesTabsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "tabs", abstract: "List open Host File Tabs")
    @OptionGroup var options: GlobalOptions

    func run() throws {
        var params: [String: JSONValue] = [:]
        if let room = options.room, !room.isEmpty {
            params["room"] = .string(room)
        }
        let response = try executeRequest(method: "files.tabs", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json, method: "files.tabs")
    }
}

struct FilesOpenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "open", abstract: "Open or focus a Host File Tab for a Room or pane")
    @Argument(help: "Optional initial directory path on the target Host") var positionalPath: String?
    @Option(name: .long, help: "Optional initial directory path on the target Host") var path: String?
    @Flag(name: .long, help: "Open a new File Tab even if one already exists") var new = false
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        let resolvedRawPath: String?
        if let positionalPath, !positionalPath.isEmpty, let path, !path.isEmpty {
            guard positionalPath == path else {
                throw ValidationError("Specify the path either positionally or with --path, not both.")
            }
            resolvedRawPath = path
        } else {
            resolvedRawPath = (path?.isEmpty == false ? path : nil) ?? (positionalPath?.isEmpty == false ? positionalPath : nil)
        }
        var params: [String: JSONValue] = [:]
        if let room = options.room, !room.isEmpty {
            params["room"] = .string(room)
        } else if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        if let resolvedRawPath {
            params["path"] = .string(hostPathParameter(resolvedRawPath, options: options))
        }
        if new {
            params["new"] = .bool(true)
        }
        return params
    }

    func run() throws {
        let params = try parameters()
        let response = try executeRequest(method: "files.open", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct FilesCloseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "close", abstract: "Close a Host File Tab by UUID")
    @Argument(help: "File Tab UUID from `ctrlx files tabs`") var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard UUID(uuidString: id) != nil else { throw ValidationError("Expected a File Tab UUID.") }
        let response = try executeRequest(method: "files.close", params: ["id": .string(id)], options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct FilesListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List directory entries on the target Host")
    @Argument(help: "Directory path on the target Host (omit for room/pane CWD or Home)") var path: String?
    @Option(name: .long, help: "Pagination offset") var offset = 0
    @Flag(name: .customLong("hidden"), help: "Include hidden dotfiles") var includeHidden = false
    @OptionGroup var options: GlobalOptions

    func validate() throws {
        guard offset >= 0 else { throw ValidationError("--offset must be nonnegative.") }
        if options.room != nil, options.pane != nil {
            throw ValidationError("Choose --room or --pane, not both.")
        }
    }

    func run() throws {
        var params: [String: JSONValue] = ["offset": .int(offset)]
        if let path, !path.isEmpty {
            params["path"] = .string(hostPathParameter(path, options: options))
        }
        if includeHidden {
            params["include_hidden"] = .bool(true)
        }
        if let room = options.room, !room.isEmpty {
            params["room"] = .string(room)
        } else if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(method: "files.list", params: params, options: options, timeoutSeconds: 30, responseLimit: 2 * 1_024 * 1_024)
        printResponse(response, json: options.json, method: "files.list")
    }
}

struct FilesInfoCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "info", abstract: "Inspect file metadata and revision on the target Host")
    @Argument(help: "File or directory path on the target Host") var path: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        var params: [String: JSONValue] = ["path": .string(hostPathParameter(path, options: options))]
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(method: "files.info", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct FilesRepoInfoCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "repo-info", abstract: "Inspect repository/worktree file metadata on the target Host")
    @Argument(help: "Workspace-relative file path inside the repository on the target Host") var path: String
    @Option(name: .customLong("project-dir"), help: "Optional project directory on the target Host") var projectDir: String?
    @OptionGroup var options: GlobalOptions

    func parameters() -> [String: JSONValue] {
        // Repository links require a workspace-relative path (never expand `path`
        // into an absolute local path, R58). Expand only `--project-dir` locally.
        var params: [String: JSONValue] = ["path": .string(path)]
        if let projectDir, !projectDir.isEmpty {
            params["project_directory"] = .string(hostPathParameter(projectDir, options: options))
            if let explicitPane = options.pane, !explicitPane.isEmpty {
                params["pane_id"] = .string(explicitPane)
            }
        } else if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        } else if options.remoteHostID == nil {
            params["project_directory"] = .string(localCLIPath("."))
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "files.repo_info", params: parameters(), options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct FilesReadCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "read", abstract: "Read a file chunk from the target Host")
    @Argument(help: "File path on the target Host") var path: String
    @Option(name: .long, help: "Byte offset (default 0)") var offset = 0
    @Option(name: .long, help: "Optional expected revision token from `files info`") var revision: String?
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard offset >= 0 else { throw ValidationError("--offset must be nonnegative.") }
        var params: [String: JSONValue] = [
            "path": .string(hostPathParameter(path, options: options)),
            "offset": .int(offset),
        ]
        if let revision, !revision.isEmpty {
            params["revision"] = .string(revision)
        }
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(method: "files.read", params: params, options: options, timeoutSeconds: 30, responseLimit: 16 * 1_024 * 1_024)
        if options.json {
            printResponse(response, json: true)
        } else if let text = response.result?["text"]?.stringValue {
            print(text, terminator: "")
        } else {
            printResponse(response, json: true)
        }
    }
}

struct FilesDownloadCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "download", abstract: "Download a file from the target Host to a local output path")
    @Argument(help: "File path on the target Host") var path: String
    @Option(name: .long, help: "Local destination file path") var output: String
    @Option(name: .long, help: "Optional expected revision token") var revision: String?
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let destPath = localCLIPath(output)
        let destURL = URL(fileURLWithPath: destPath)
        try FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var collected = Data()
        var offset = 0
        var activeRevision = revision
        var expectedSize: Int?
        var resolvedPath = hostPathParameter(path, options: options)

        while true {
            var params: [String: JSONValue] = [
                "path": .string(resolvedPath),
                "offset": .int(offset),
            ]
            if let activeRevision, !activeRevision.isEmpty {
                params["revision"] = .string(activeRevision)
            }
            if let pane = options.pane ?? options.callingPaneId {
                params["pane_id"] = .string(pane)
            }
            let response = try executeRequest(method: "files.download", params: params, options: options, timeoutSeconds: 60, responseLimit: 16 * 1_024 * 1_024)
            guard
                let result = response.result,
                let encoded = result["data_base64"]?.stringValue,
                let chunk = Data(base64Encoded: encoded) else {
                throw ValidationError("Host returned an invalid download chunk.")
            }
            if let rev = result["revision"]?.stringValue {
                activeRevision = rev
            }
            if let p = result["path"]?.stringValue {
                resolvedPath = p
            }
            if let size = result["size"]?.intValue {
                expectedSize = size
            }
            collected.append(chunk)
            offset += chunk.count
            if chunk.isEmpty || (expectedSize != nil && offset >= expectedSize!) {
                break
            }
        }
        try collected.write(to: destURL, options: .atomic)
        if options.json {
            printResponse(.init(id: UUID().uuidString, result: [
                "path": .string(resolvedPath),
                "output": .string(destPath),
                "bytes": .int(collected.count),
                "revision": activeRevision.map(JSONValue.string) ?? .null,
            ]), json: true)
        } else {
            print("Downloaded \(collected.count) bytes to \(destPath)")
        }
    }
}

struct FilesSaveMarkdownCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "save-markdown", abstract: "Atomically save UTF-8 Markdown content to a target Host file with revision check")
    @Argument(help: "Markdown path on the target Host") var path: String
    @Option(name: .long, help: "Expected revision token from `files info`") var revision: String
    @Option(name: .long, help: "Inline Markdown text") var text: String?
    @Option(name: .customLong("file"), help: "Local file containing Markdown text") var localFile: String?
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard (text != nil) != (localFile != nil) else {
            throw ValidationError("Specify exactly one of --text or --file.")
        }
        var params: [String: JSONValue] = [
            "path": .string(hostPathParameter(path, options: options)),
            "revision": .string(revision),
        ]
        if let localFile {
            let localPath = localCLIPath(localFile)
            if options.remoteHostID != nil {
                // Read locally and send inline UTF-8 text when targeting a remote Host.
                let data = try Data(contentsOf: URL(fileURLWithPath: localPath))
                guard let content = String(data: data, encoding: .utf8) else {
                    throw ValidationError("--file must be valid UTF-8 Markdown.")
                }
                params["text"] = .string(content)
            } else {
                params["local_file"] = .string(localPath)
            }
        } else if let text {
            params["text"] = .string(text)
        }
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(method: "files.save_markdown", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct FilesUploadCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "upload", abstract: "Upload a local file to a directory or file path on the target Host")
    @Argument(help: "Local file path to upload") var localFile: String
    @Option(name: .long, help: "Destination directory or new file path on the target Host") var to: String
    @Option(name: .long, help: "Optional destination filename when --to is a directory (defaults to local basename)") var name: String?
    @Option(name: .customLong("idle-timeout"), help: "Per-chunk progress timeout in seconds (default 60)") var idleTimeout = 60.0
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard idleTimeout > 0 else { throw ValidationError("--idle-timeout must be positive.") }
        let localPath = localCLIPath(localFile)
        // Preserve explicit trailing-slash directory intent even after local path
        // standardization so nonexistent `/dir/` is never rewritten to file `/dir` (R46).
        let explicitDirectoryIntent = to.hasSuffix("/")
        var resolvedTo = hostPathParameter(to, options: options)
        if explicitDirectoryIntent, !resolvedTo.hasSuffix("/") {
            resolvedTo += "/"
        }
        var params: [String: JSONValue] = [
            "local_file": .string(localPath),
            "to": .string(resolvedTo),
        ]
        if explicitDirectoryIntent {
            params["to_is_directory"] = .bool(true)
        }
        if let name, !name.isEmpty {
            params["name"] = .string(name)
        }
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        if let remoteHost = options.remoteHostID {
            params["host"] = .string(remoteHost)
        }
        return params
    }

    func run() throws {
        let params = try parameters()
        let requestID = UUID().uuidString
        let streamRequest = JSONRPCRequest(id: requestID, method: "files.upload.stream", params: params)
        var fallbackToUnary = false
        var completedResult: [String: JSONValue]?
        var uploadError: (code: String, message: String)?

        let termination: SocketClient.StreamTermination
        do {
            termination = try SocketClient.stream(
                streamRequest,
                socketPath: options.socket,
                handshakeTimeoutSeconds: max(30, idleTimeout),
                idleTimeoutSeconds: idleTimeout,
                onHandshake: { response in
                    if !response.ok {
                        if response.error?.code == "method_not_found" {
                            fallbackToUnary = true
                            return false
                        }
                        try emitCLIError(
                            id: response.id,
                            code: response.error?.code ?? "upload_failed",
                            message: response.error?.message ?? "File upload failed.",
                            json: options.json
                        )
                    }
                    return true
                },
                onEvent: { event in
                    switch event.event {
                    case "upload.complete":
                        completedResult = event.data
                    case "upload.error":
                        uploadError = (
                            event.data?["code"]?.stringValue ?? "upload_failed",
                            event.data?["message"]?.stringValue ?? "File upload failed."
                        )
                    default:
                        break
                    }
                    return true
                }
            )
        } catch CLIError.responseTimeout {
            try emitCLIError(
                id: requestID,
                code: "timeout",
                message: "File upload stalled without progress for \(Int(idleTimeout))s.",
                json: options.json
            )
        } catch let exitCode as ExitCode {
            throw exitCode
        } catch {
            if options.json {
                let message = (error as? CLIError)?.description ?? error.localizedDescription
                try emitCLIError(id: requestID, code: "transport_error", message: message, json: true)
            }
            throw error
        }

        if fallbackToUnary {
            let response = try executeRequest(method: "files.upload", params: params, options: options, timeoutSeconds: nil)
            printResponse(response, json: options.json)
            return
        }

        if let uploadError {
            try emitCLIError(id: requestID, code: uploadError.code, message: uploadError.message, json: options.json)
        }
        guard termination == .ended(reason: "completed"), let completedResult else {
            let message = switch termination {
            case .unexpectedEOF: "File upload disconnected unexpectedly before completion."
            case let .ended(reason): "File upload ended abnormally: \(reason ?? "unknown")."
            default: "File upload did not receive completion confirmation."
            }
            try emitCLIError(id: requestID, code: "upload_incomplete", message: message, json: options.json)
        }
        printResponse(.init(id: requestID, result: completedResult), json: options.json)
    }
}

struct FilesSearchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "search", abstract: "Search files by name or content on the target Host")
    @Argument(help: "Search query (with --path <dir>) or root directory path (two-argument `<dir> <query>` form)") var first: String
    @Argument(help: "Search query (when using two-argument `<dir> <query>` form)") var second: String?
    @Option(name: .long, help: "Root directory path on the target Host") var path: String?
    @Option(name: .long, help: "Search mode: name (default) or content") var mode = "name"
    @Flag(name: .customLong("hidden"), help: "Include hidden files") var includeHidden = false
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard mode == "name" || mode == "content" else {
            throw ValidationError("--mode must be 'name' or 'content'.")
        }
        let rootPath: String
        let query: String
        if let explicitPath = path, !explicitPath.isEmpty {
            guard second == nil else {
                throw ValidationError("Specify either `<query> --path <dir>` or `<dir> <query>`, not both.")
            }
            rootPath = explicitPath
            query = first
        } else if let positionalQuery = second, !positionalQuery.isEmpty {
            rootPath = first
            query = positionalQuery
        } else {
            throw ValidationError("Provide --path <dir> with `<query>`, or pass `<dir> <query>` positionally.")
        }
        var params: [String: JSONValue] = [
            "path": .string(hostPathParameter(rootPath, options: options)),
            "query": .string(query),
            "mode": .string(mode),
        ]
        if includeHidden {
            params["include_hidden"] = .bool(true)
        }
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        return params
    }

    func run() throws {
        let params = try parameters()
        let response = try executeRequest(method: "files.search", params: params, options: options, timeoutSeconds: 60, responseLimit: 2 * 1_024 * 1_024)
        printResponse(response, json: options.json)
    }
}
