import ArgumentParser
import Darwin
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
            RenameRoomCommand.self,
            SelectRoomCommand.self,
            CurrentRoomCommand.self,
            CloseRoomCommand.self,
            RoomStateCommand.self,
            SetTitleCommand.self,
            SetColorCommand.self,
            SetEmojiCommand.self,
            SetPinnedCommand.self,
            SetEnvCommand.self,
            TabLayoutCommand.self,
            WorkbenchCommand.self,
            FindEmojiCommand.self,
            // Windows
            ListWindowsCommand.self,
            NewWindowCommand.self,
            SelectWindowCommand.self,
            RenameWindowCommand.self,
            MoveTabCommand.self,
            ReorderWindowsCommand.self,
            CloseWindowCommand.self,
            // Panes
            ListPanesCommand.self,
            SplitPaneCommand.self,
            SelectPaneCommand.self,
            CapturePaneCommand.self,
            SetLayoutCommand.self,
            ResizePaneCommand.self,
            PaneProcessesCommand.self,
            SetProgressCommand.self,
            // Input
            SendCommand.self,
            SendKeyCommand.self,
            PasteCommand.self,
            SendRawCommand.self,
            DropFilesCommand.self,
            // Notifications
            NotifyCommand.self,
            // Editor
            EditCommand.self,
            // Projects
            ListProjectsCommand.self,
            StartProjectCommand.self,
            // Plugins & Agents
            PluginCommand.self,
            AgentPluginCommand.self,
            AgentCommand.self,
            AccountCommand.self,
            VaultCommand.self,
            HostsCommand.self,
            WorkflowCommand.self,
            ScheduleCommand.self,
            TimerCommand.self,
            OrbiterCommand.self,
            FilesCommand.self,
            ResourcesCommand.self,
            DashboardCommand.self,
            AppCommand.self,
            PairingCommand.self,
            LicenseCommand.self,
            FeishuCommand.self,
            ContextCommand.self,
            OrbieCommand.self,
            NotesCommand.self,
            CacheCommand.self,
            RelayCommand.self,
            // Layouts
            ApplyCommand.self,
            // Streaming & Wait
            EventsCommand.self,
            WaitCommand.self,
            StreamCommand.self,
            // Utility
            PingCommand.self,
            VersionCommand.self,
            DoctorCommand.self,
            WaitReadyCommand.self,
            CapabilitiesCommand.self,
            IdentifyCommand.self,
            CompletionCommand.self,
            BrowserCommand.self,
            SimulatorCommand.self,
            BuildCommand.self,
        ]
    )

    static func main() async {
        let rawArguments = Array(CommandLine.arguments.dropFirst())
        let normalized = normalizeLeadingGlobalOptions(rawArguments)
        let wantsJSON = argumentsBeforePassthrough(normalized).contains("--json")
        do {
            var command = try parseAsRoot(normalized)
            if var asyncCommand = command as? AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        } catch let exitCode as ExitCode {
            Darwin.exit(exitCode.rawValue)
        } catch let cleanExit as CleanExit {
            Self.exit(withError: cleanExit)
        } catch {
            let code = Self.exitCode(for: error)
            if wantsJSON {
                let message = readableCLIErrorMessage(for: error)
                let errorCode = code.rawValue == EX_USAGE ? "validation_error" : "cli_error"
                printResponse(.init(id: UUID().uuidString, error: .init(code: errorCode, message: message)), json: true)
                Darwin.exit(code.rawValue)
            }
            Self.exit(withError: error)
        }
    }

    /// Rewrites leading global options (`--host`, `--socket`, `--json`) written
    /// before the subcommand (e.g. `ctrlx --host PAIR_ID dashboard --json`) to
    /// appear right before any `--` passthrough delimiter so ArgumentParser binds
    /// them to the subcommand's `@OptionGroup var options: GlobalOptions`.
    static func normalizeLeadingGlobalOptions(_ arguments: [String]) -> [String] {
        var leading: [String] = []
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" {
                break
            }
            if arg == "--json" {
                leading.append(arg)
                idx += 1
            } else if arg == "--host" || arg == "--socket" {
                guard idx + 1 < arguments.count else { break }
                leading.append(arg)
                leading.append(arguments[idx + 1])
                idx += 2
            } else if arg.hasPrefix("--host=") || arg.hasPrefix("--socket=") {
                leading.append(arg)
                idx += 1
            } else {
                break
            }
        }
        guard !leading.isEmpty, idx < arguments.count else {
            return arguments
        }
        let remainder = Array(arguments[idx...])
        if let passthrough = remainder.firstIndex(of: "--") {
            return Array(remainder[..<passthrough]) + leading + Array(remainder[passthrough...])
        }
        return remainder + leading
    }

    static func parseNormalized(_ arguments: [String]) throws -> ParsableCommand {
        try parseAsRoot(normalizeLeadingGlobalOptions(arguments))
    }

    static func argumentsBeforePassthrough(_ arguments: [String]) -> ArraySlice<String> {
        if let delimiter = arguments.firstIndex(of: "--") {
            return arguments[..<delimiter]
        }
        return arguments[...]
    }

    static func readableCLIErrorMessage(for error: any Error) -> String {
        if let validation = error as? ValidationError {
            return validation.message
        }
        let parserMessage = Self.message(for: error).trimmingCharacters(in: .whitespacesAndNewlines)
        if !parserMessage.isEmpty {
            return parserMessage
        }
        if let cliError = error as? CLIError {
            return cliError.description
        }
        if let localized = error as? LocalizedError, let description = localized.errorDescription, !description.isEmpty {
            return description
        }
        return error.localizedDescription
    }
}

/// Global options shared across all commands.
struct GlobalOptions: ParsableArguments {
    @Option(name: .long, help: "Custom socket path") var socket: String?

    @Option(name: .long, help: "Target Host: local (default) or a pair ID from hosts list") var host: String?

    @Flag(name: .long, help: "Output as JSON") var json = false

    @Option(name: .long, help: "Target specific pane") var pane: String?

    @Option(name: [.long, .customLong("session")], help: "Target a specific room") var room: String?

    @Option(name: .long, help: "Target specific window") var window: String?

    /// Non-nil when targeting a paired remote Host (`--host <pairID>`).
    var remoteHostID: String? {
        guard let host, !host.isEmpty, host != "local" else { return nil }
        return host
    }

    /// The pane ID for the calling shell, derived from `$TMUX_PANE`.
    ///
    /// Returns `nil` when running outside tmux. Each command decides whether
    /// to fall back to this value based on which targeting flags it actually
    /// consumes — irrelevant flags should not suppress the fallback.
    var callingPaneId: String? {
        // Never infer local `$TMUX_PANE` as a pane target on a remote Host.
        guard remoteHostID == nil else { return nil }
        let envPane = ProcessInfo.processInfo.environment["TMUX_PANE"]
        return envPane?.isEmpty == false ? envPane : nil
    }
}

/// RPC methods that are strictly local-Host only and must reject `--host`
/// client-side before touching the Unix socket.
let localOnlyRPCMethods: Set = [
    "system.ping",
    "system.identify",
    "system.set_env",
    "session.current",
    "pane.set_layout",
    "pane.set_progress",
    "editor.open",
    "notify.send",
    "layout.apply",
    "plugin.list",
    "plugin.info",
    "plugin.enable",
    "plugin.disable",
    "plugin.logs",
    "plugin.logs.stream",
    "plugin.call",
    "plugin.install",
    "plugin.remove",
    "plugin.update",
    "host.list",
    "host.workspace",
    "host.reconnect",
    "app.update.check",
    "app.update.install",
    "pairing.status",
    "pairing.code",
    "pairing.unpair",
    "license.status",
    "feishu.status",
    "cache.inspect",
    "cache.clear",
    "relay.diagnose",
    "context.read",
    "emoji.search",
    "doctor",
    "agent.current",
    "agent.receipt",
    "agent.fork",
    "workflow.status",
    "workflow.attachments",
    "workflow.completeStep",
    "workflow.exitLoop",
    "workflow.returnToLoop",
    "workflow.finish",
    "events.subscribe",
    "terminal.stream",
]

func isLocalOnlyRPCMethod(_ method: String) -> Bool {
    localOnlyRPCMethods.contains(method)
        || method.hasPrefix("orbie.")
        || method.hasPrefix("plugin.")
        || method.hasPrefix("agent.plugin.")
        || method.hasPrefix("build.")
}

func rejectRemoteHost(_ options: GlobalOptions, command: String) throws {
    guard options.remoteHostID == nil else {
        throw ValidationError("`ctrlx \(command)` is local-Host only and does not support --host.")
    }
}

/// Emits a structured JSON error envelope when `--json` is active, or writes a
/// concise human message to stderr, then throws `exitCode`.
func emitCLIError(
    id: String = UUID().uuidString,
    code: String,
    message: String,
    json: Bool,
    exitCode: ExitCode = .failure
) throws -> Never {
    if json {
        printResponse(.init(id: id, error: .init(code: code, message: message)), json: true)
    } else {
        FileHandle.standardError.write(Data("Error: \(message)\n".utf8))
    }
    throw exitCode
}

/// Helper to send a request and handle common error reporting.
func executeRequest(
    method: String,
    params: [String: JSONValue] = [:],
    options: GlobalOptions,
    timeoutSeconds: TimeInterval? = nil,
    responseLimit: Int? = nil
) throws -> JSONRPCResponse {
    if options.remoteHostID != nil, isLocalOnlyRPCMethod(method) {
        throw ValidationError("Method '\(method)' is local-Host only and does not support --host.")
    }
    var effectiveParams = params
    if let remoteHost = options.remoteHostID, effectiveParams["host"] == nil {
        effectiveParams["host"] = .string(remoteHost)
    }
    let request = JSONRPCRequest(
        id: UUID().uuidString,
        method: method,
        params: effectiveParams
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

/// Prints a response as JSON (when `json == true`) or as human-readable TSV /
/// key-value text for known query methods (falling back to JSON only for
/// generic mutation payloads without a dedicated formatter).
func printResponse(_ response: JSONRPCResponse, json: Bool, method: String? = nil) {
    if json {
        if
            let data = try? JSONEncoder().encode(response),
            let str = String(data: data, encoding: .utf8) {
            print(str)
        }
        return
    }
    guard let result = response.result else { return }
    if let formatted = formatHumanResult(result, method: method) {
        if !formatted.isEmpty {
            print(formatted)
        }
        return
    }
    if
        let data = try? JSONEncoder().encode(result),
        let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

/// Formats query results cleanly as TSV tables or key-value blocks for human
/// terminal output (non-`--json` mode). Returns `nil` when no specialized
/// formatter applies.
func formatHumanResult(_ result: [String: JSONValue], method: String?) -> String? {
    switch method {
    case "agent.inspect":
        var lines: [String] = []
        func appendKV(_ label: String, _ value: String?) {
            if let value, !value.isEmpty {
                lines.append("\(label): \(value)")
            }
        }
        appendKV("pane", result["pane_id"]?.stringValue)
        appendKV("room", result["room"]?.stringValue)
        appendKV("window", [result["window_id"]?.stringValue, result["window_name"]?.stringValue].compactMap { $0 }.joined(separator: " "))
        appendKV("plugin", result["plugin_id"]?.stringValue ?? "none")
        appendKV("provider", result["provider_id"]?.stringValue)
        appendKV("account", result["account_alias"]?.stringValue)
        appendKV("state", result["agent_state"]?.stringValue ?? "none")
        appendKV("runtime", result["runtime_id"]?.stringValue)
        appendKV("conversation", result["effective_conversation_id"]?.stringValue ?? result["conversation_id"]?.stringValue)
        if let yolo = result["yolo_mode"]?.boolValue {
            appendKV("yolo", yolo ? "on" : "off")
        }
        if case let .object(wf) = result["workflow"] {
            let wfName = wf["name"]?.stringValue ?? "?"
            let wfStatus = wf["status"]?.stringValue ?? "?"
            let wfRun = wf["run_id"]?.stringValue ?? "?"
            appendKV("workflow", "\(wfName) [\(wfStatus)] (\(wfRun))")
        }
        if case let .object(form) = result["open_form"] {
            let kind = form["kind"]?.stringValue ?? "form"
            let reqID = form["request_id"]?.stringValue ?? "?"
            appendKV("open_form", "\(kind) (\(reqID))")
        }
        if case let .object(shortcuts) = result["model_shortcuts"] {
            let hm = shortcuts["hidden_models"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let he = shortcuts["hidden_efforts"]?.arrayValue?.compactMap(\.stringValue) ?? []
            if !hm.isEmpty || !he.isEmpty {
                appendKV("hidden_shortcuts", "models=[\(hm.joined(separator: ","))] efforts=[\(he.joined(separator: ","))]")
            }
        }
        return lines.joined(separator: "\n")

    case "agent.model.list":
        var lines: [String] = []
        if case let .object(sel) = result["selection"], let model = sel["model"]?.stringValue {
            let effort = sel["effort"]?.stringValue.map { " effort=\($0)" } ?? ""
            lines.append("current: \(model)\(effort)")
        }
        if let transport = result["control_transport"]?.stringValue {
            lines.append("transport: \(transport)")
        }
        if let conv = result["conversation_id"]?.stringValue {
            lines.append("conversation: \(conv)")
        }
        if let rt = result["runtime_id"]?.stringValue {
            lines.append("runtime: \(rt)")
        }
        if case let .array(models) = result["models"] {
            for item in models {
                guard case let .object(m) = item else { continue }
                let id = m["id"]?.stringValue ?? "?"
                let name = m["name"]?.stringValue ?? id
                let efforts = m["efforts"]?.arrayValue?.compactMap(\.stringValue).joined(separator: ",") ?? ""
                lines.append("\(id)\t\(name)\t\(efforts)")
            }
        }
        return lines.joined(separator: "\n")

    case "notes.rooms":
        guard case let .array(rooms) = result["rooms"] else { return nil }
        return rooms.compactMap { item -> String? in
            guard case let .object(r) = item else { return nil }
            return "\(r["id"]?.stringValue ?? "?")\t\(r["name"]?.stringValue ?? "")"
        }.joined(separator: "\n")

    case "notes.list":
        guard case let .array(notes) = result["notes"] else { return nil }
        return notes.compactMap { item -> String? in
            guard case let .object(n) = item else { return nil }
            let id = n["id"]?.stringValue ?? "?"
            let status = n["status"]?.stringValue ?? "active"
            let reminder = n["reminder_date"]?.stringValue ?? "-"
            let imgs = n["image_count"]?.intValue ?? 0
            let text = (n["text"]?.stringValue ?? "").replacingOccurrences(of: "\n", with: " ")
            return "\(id)\t\(status)\t\(reminder)\t\(imgs)img\t\(text)"
        }.joined(separator: "\n")

    case "host.list":
        guard case let .array(hosts) = result["hosts"] else { return nil }
        return hosts.compactMap { item -> String? in
            guard case let .object(h) = item else { return nil }
            let id = h["id"]?.stringValue ?? h["pair_id"]?.stringValue ?? "?"
            let name = h["name"]?.stringValue ?? h["display_name"]?.stringValue ?? ""
            let kind = h["kind"]?.stringValue?.lowercased()
            let state: String
            if kind == "local" || h["is_local"]?.boolValue == true {
                state = "local"
            } else if h["host_connected"]?.boolValue == true || h["connected"]?.boolValue == true {
                state = "connected"
            } else if h["relay_connected"]?.boolValue == true {
                state = "relay_only"
            } else {
                state = "offline"
            }
            let detail = h["connection"]?.stringValue.map { "\t\($0)" } ?? ""
            return "\(id)\t\(state)\t\(name)\(detail)"
        }.joined(separator: "\n")

    case "host.dashboard":
        var lines: [String] = []
        if let name = result["hostName"]?.stringValue ?? result["host_name"]?.stringValue {
            lines.append("host: \(name)")
        }
        if case let .array(rooms) = result["rooms"] {
            lines.append("rooms: \(rooms.count)")
        }
        if case let .array(agents) = result["agents"] {
            lines.append("agents: \(agents.count)")
        }
        if case let .object(summary) = result["summary"] {
            for key in summary.keys.sorted() {
                if let s = summary[key]?.stringValue {
                    lines.append("\(key): \(s)")
                } else if let i = summary[key]?.intValue {
                    lines.append("\(key): \(i)")
                }
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")

    case "workflow.list":
        guard case let .object(page) = result["definitions"], case let .array(items) = page["items"] else { return nil }
        return items.compactMap { item -> String? in
            guard case let .object(d) = item else { return nil }
            let id = d["id"]?.stringValue ?? "?"
            let rev = d["revision"]?.intValue.map(String.init) ?? "?"
            let nodes = d["nodeCount"]?.intValue.map(String.init) ?? "?"
            let name = d["name"]?.stringValue ?? ""
            let tags = d["tags"]?.arrayValue?.compactMap(\.stringValue).joined(separator: ",") ?? ""
            return "\(id)\trev:\(rev)\t\(nodes)nodes\t\(name)\t\(tags)"
        }.joined(separator: "\n")

    case "workflow.runs":
        let items: [JSONValue]? = if case let .object(page) = result["runs"], case let .array(arr) = page["items"] {
            arr
        } else if case let .array(arr) = result["runs"] {
            arr
        } else {
            nil
        }
        guard let items else { return nil }
        return items.compactMap { item -> String? in
            guard case let .object(r) = item else { return nil }
            let id = r["id"]?.stringValue ?? "?"
            let status = r["status"]?.stringValue ?? "?"
            let rev = r["revision"]?.intValue.map(String.init) ?? "?"
            let round = r["round"]?.intValue.map(String.init) ?? "?"
            let name = r["name"]?.stringValue ?? ""
            let issue = r["issue"]?.stringValue ?? ""
            return "\(id)\t\(status)\trev:\(rev)\tr:\(round)\t\(name)\t\(issue)"
        }.joined(separator: "\n")

    case "workflow.approvals":
        guard case let .array(items) = result["approvals"] else { return nil }
        return items.compactMap { item -> String? in
            guard case let .object(a) = item else { return nil }
            let runID = a["run_id"]?.stringValue ?? "?"
            let invID = a["invocation_id"]?.stringValue ?? "?"
            let rev = a["run_revision"]?.intValue.map(String.init) ?? "?"
            let wf = a["workflow_name"]?.stringValue ?? ""
            let action = a["action_node_name"]?.stringValue ?? ""
            let target = a["target_agent"]?.stringValue ?? ""
            let verified = a["artifacts_verified"]?.boolValue.map { $0 ? "verified" : "unverified" } ?? "n/a"
            return "\(runID)\t\(invID)\trev:\(rev)\t\(wf)\t\(action)\t\(target)\t\(verified)"
        }.joined(separator: "\n")

    case "orbiter.list",
         "orbiter.directory":
        guard case let .object(dir) = result["directory"], case let .array(bots) = dir["bots"] else { return nil }
        return bots.compactMap { item -> String? in
            guard case let .object(b) = item else { return nil }
            let id = b["id"]?.stringValue ?? "?"
            let state = b["state"]?.stringValue ?? "active"
            let title = b["title"]?.stringValue ?? ""
            return "\(id)\t\(state)\t\(title)"
        }.joined(separator: "\n")

    case "files.list":
        let listing: [String: JSONValue]? = if case let .object(wrapped) = result["listing"], case let .object(inner) = wrapped["_0"] {
            inner
        } else if case let .object(direct) = result["listing"] {
            direct
        } else {
            result
        }
        guard let listing, case let .array(entries) = listing["entries"] else { return nil }
        return entries.compactMap { item -> String? in
            guard case let .object(e) = item else { return nil }
            let kind = e["kind"]?.stringValue ?? "?"
            let size = e["size"]?.intValue.map(String.init) ?? "0"
            let name = e["name"]?.stringValue ?? ""
            let path = e["path"]?.stringValue ?? ""
            return "\(kind)\t\(size)\t\(name)\t\(path)"
        }.joined(separator: "\n")

    case "files.tabs":
        guard case let .array(tabs) = result["tabs"] else { return nil }
        return tabs.compactMap { item -> String? in
            guard case let .object(t) = item else { return nil }
            let id = t["id"]?.stringValue ?? "?"
            let room = t["sessionName"]?.stringValue ?? ""
            let dir = t["initialDirectory"]?.stringValue ?? ""
            return "\(id)\t\(room)\t\(dir)"
        }.joined(separator: "\n")

    case "workflow.show":
        guard case let .object(def) = result["definition"] else { return nil }
        var lines: [String] = []
        if let id = def["id"]?.stringValue {
            lines.append("id: \(id)")
        }
        if let name = def["name"]?.stringValue {
            lines.append("name: \(name)")
        }
        if let rev = def["revision"]?.intValue {
            lines.append("revision: \(rev)")
        }
        if let limit = def["roundLimit"]?.intValue {
            lines.append("round_limit: \(limit)")
        }
        if let entry = def["entryNodeID"]?.stringValue {
            lines.append("entry_node: \(entry)")
        }
        if case let .array(nodes) = def["nodes"] {
            lines.append("nodes: \(nodes.count)")
        }
        if case let .array(edges) = def["edges"] {
            lines.append("edges: \(edges.count)")
        }
        if case let .array(tags) = def["tags"], !tags.isEmpty {
            let joined = tags.compactMap(\.stringValue).joined(separator: ", ")
            if !joined.isEmpty {
                lines.append("tags: \(joined)")
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")

    case "workflow.invocations":
        guard case let .object(page) = result["invocations"], case let .array(items) = page["items"] else { return nil }
        var rows = items.compactMap { item -> String? in
            guard case let .object(inv) = item else { return nil }
            let id = inv["id"]?.stringValue ?? "?"
            let node = inv["nodeID"]?.stringValue ?? "?"
            let round = inv["round"]?.intValue.map { "r\($0)" } ?? "-"
            let status = inv["status"]?.stringValue ?? "?"
            let completed = inv["completedAt"]?.stringValue ?? ""
            return "\(id)\t\(node)\t\(round)\t\(status)\t\(completed)"
        }
        if let nextOffset = page["nextOffset"]?.intValue {
            rows.append("next_offset: \(nextOffset)")
        }
        return rows.joined(separator: "\n")

    case "workflow.run":
        guard case let .object(runObj) = result["run"], case let .object(summary) = runObj["summary"] else { return nil }
        var lines: [String] = []
        if let id = summary["id"]?.stringValue {
            lines.append("id: \(id)")
        }
        if let name = summary["name"]?.stringValue {
            lines.append("name: \(name)")
        }
        if let status = summary["status"]?.stringValue {
            lines.append("status: \(status)")
        }
        if let rev = summary["revision"]?.intValue {
            lines.append("revision: \(rev)")
        }
        if let round = summary["round"]?.intValue, let limit = summary["roundLimit"]?.intValue {
            lines.append("round: \(round)/\(limit)")
        }
        if let approval = summary["pendingApprovalID"]?.stringValue {
            lines.append("pending_approval: \(approval)")
        }
        if let issue = summary["issue"]?.stringValue, !issue.isEmpty {
            lines.append("issue: \(issue)")
        }
        if case let .array(nodes) = runObj["nodes"] {
            lines.append("nodes: \(nodes.count)")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")

    case "orbiter.show":
        guard case let .object(bot) = result["bot"] else { return nil }
        var lines: [String] = []
        let rawBotID = bot["id"]?.stringValue
        let conversationID = result["conversation_id"]?.stringValue
            ?? bot["conversationID"]?.stringValue
            ?? rawBotID.map { $0.hasPrefix("bot/") ? $0 : "bot/\($0)" }
        if let conversationID {
            lines.append("id: \(conversationID)")
        }
        if let rawBotID, rawBotID != conversationID {
            lines.append("bot_id: \(rawBotID)")
        }
        if let name = bot["name"]?.stringValue {
            lines.append("name: \(name)")
        }
        if let state = bot["state"]?.stringValue {
            lines.append("state: \(state)")
        }
        if let rev = bot["revision"]?.intValue {
            lines.append("revision: \(rev)")
        }
        if let dir = bot["directory"]?.stringValue, !dir.isEmpty {
            lines.append("directory: \(dir)")
        }
        if let instr = bot["instructions"]?.stringValue, !instr.isEmpty {
            let preview = instr.replacingOccurrences(of: "\n", with: " ").prefix(120)
            lines.append("instructions: \(preview)")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")

    case "cache.info":
        var lines: [String] = []
        if case let .object(files) = result["files"] {
            let path = files["path"]?.stringValue ?? "-"
            let disk = files["disk_bytes"]?.intValue ?? 0
            let reclaim = files["reclaimable_bytes"]?.intValue ?? 0
            let maxBytes = files["maximum_bytes"]?.intValue ?? 0
            lines.append("files: \(disk) B (reclaimable \(reclaim) B / max \(maxBytes) B) [\(path)]")
        }
        if case let .object(net) = result["network"] {
            let disk = net["disk_bytes"]?.intValue ?? 0
            let mem = net["memory_bytes"]?.intValue ?? 0
            lines.append("network: disk \(disk) B, memory \(mem) B")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")

    case "relay.speedTest":
        var lines: [String] = []
        if let conn = result["connection_ms"]?.doubleValue {
            lines.append(String(format: "connection: %.1f ms", conn))
        }
        if let lat = result["latency_ms"]?.doubleValue {
            lines.append(String(format: "latency: %.1f ms", lat))
        }
        if let jit = result["jitter_ms"]?.doubleValue {
            lines.append(String(format: "jitter: %.1f ms", jit))
        }
        if let up = result["upload_mbps"]?.doubleValue {
            lines.append(String(format: "upload: %.2f Mbps", up))
        }
        if let down = result["download_mbps"]?.doubleValue {
            lines.append(String(format: "download: %.2f Mbps", down))
        }
        if let measured = result["measured_at"]?.stringValue {
            lines.append("measured_at: \(measured)")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")

    case "system.diagnostics":
        var lines: [String] = []
        if case let .object(cli) = result["cli"] {
            let ver = cli["version"]?.stringValue ?? "?"
            let sock = cli["socket"]?.stringValue ?? ""
            lines.append("cli: \(ver)\(sock.isEmpty ? "" : " (\(sock))")")
        }
        if case let .object(host) = result["host"] {
            let ver = host["app_version"]?.stringValue ?? host["version"]?.stringValue ?? "?"
            let api = host["api_version"]?.intValue.map(String.init) ?? host["api_version"]?.stringValue ?? "?"
            lines.append("host: \(ver) (api v\(api))")
        }
        if case let .object(plugin) = result["agent_plugin"] {
            let id = plugin["id"]?.stringValue ?? "?"
            let status = plugin["status"]?.stringValue ?? (plugin["installed"]?.boolValue == true ? "installed" : "not_installed")
            lines.append("agent_plugin: \(id) (\(status))")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")

    case "resources.list":
        guard case let .array(tabs) = result["resource_tabs"] else { return nil }
        return tabs.compactMap { item -> String? in
            guard case let .object(t) = item else { return nil }
            let kind = t["kind"]?.stringValue ?? "?"
            let id = t["id"]?.stringValue ?? "?"
            let room = t["room"]?.stringValue ?? t["session_name"]?.stringValue ?? ""
            let label = t["title"]?.stringValue ?? t["directory"]?.stringValue ?? t["url"]?.stringValue ?? ""
            return "\(kind)\t\(id)\t\(room)\t\(label)"
        }.joined(separator: "\n")

    default:
        return nil
    }
}
