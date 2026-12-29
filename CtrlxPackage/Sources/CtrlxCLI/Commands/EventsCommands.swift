import ArgumentParser
import Darwin
import Foundation

struct EventsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "events",
        abstract: "Subscribe to live Host events (agent, workflow, rooms, notes) over NDJSON streaming"
    )

    @Option(
        name: .long,
        parsing: .singleValue,
        help: "Event topic(s) to subscribe to: agent, workflow, rooms, notes (repeatable or comma-separated; defaults to all)"
    ) var topic: [String] = []

    @Option(name: .long, help: "Optional maximum duration in seconds before stopping") var timeout: Double?

    @OptionGroup var options: GlobalOptions

    func resolvedTopics() throws -> [String] {
        let allowed: Set = ["agent", "workflow", "rooms", "notes"]
        let split = topic
            .flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } }
            .filter { !$0.isEmpty }
        guard !split.isEmpty else { return [] }
        let invalid = Set(split).subtracting(allowed)
        guard invalid.isEmpty else {
            throw ValidationError("Unsupported --topic: \(invalid.sorted().joined(separator: ", ")). Use agent, workflow, rooms, or notes.")
        }
        var seen = Set<String>()
        return split.filter { seen.insert($0).inserted }
    }

    func run() throws {
        try rejectRemoteHost(options, command: "events")
        let topics = try resolvedTopics()
        var params: [String: JSONValue] = [:]
        if !topics.isEmpty {
            params["topics"] = .array(topics.map(JSONValue.string))
        }
        if let pane = options.pane {
            params["pane_id"] = .string(pane)
        }
        if let room = options.room {
            params["room"] = .string(room)
        }

        let request = JSONRPCRequest(id: UUID().uuidString, method: "events.subscribe", params: params)
        let encoder = JSONEncoder()
        let termination: SocketClient.StreamTermination

        do {
            termination = try SocketClient.stream(
                request,
                socketPath: options.socket,
                totalTimeoutSeconds: timeout,
                onHandshake: { response in
                    if !response.ok {
                        if options.json {
                            printResponse(response, json: true)
                        } else if let error = response.error {
                            FileHandle.standardError.write(Data("Error: \(error.message)\n".utf8))
                        }
                        throw ExitCode.failure
                    }
                    if options.json {
                        printResponse(response, json: true)
                        fflush(stdout)
                    }
                    return true
                },
                onEvent: { event in
                    if options.json {
                        if let data = try? encoder.encode(event), let str = String(data: data, encoding: .utf8) {
                            print(str)
                            fflush(stdout)
                        }
                    } else if event.event != "heartbeat" {
                        let summary = Self.formatHumanEvent(event)
                        print(summary)
                        fflush(stdout)
                    }
                    return true
                }
            )
        } catch CLIError.responseTimeout where timeout != nil {
            return
        }
        try verifyCleanStreamTermination(termination, label: "Event stream")
    }

    private static func formatHumanEvent(_ event: JSONRPCStreamEvent) -> String {
        let ts = event.ts ?? ""
        if event.event == "stream.end" {
            return "[\(ts)] stream.end (\(event.reason ?? "closed"))"
        }
        if
            let data = event.data,
            let encoded = try? JSONEncoder().encode(data),
            let str = String(data: encoded, encoding: .utf8) {
            return "[\(ts)] \(event.event) \(str)"
        }
        return "[\(ts)] \(event.event)"
    }
}

struct WaitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wait",
        abstract: "Block until an Agent or Workflow reaches a target state (event-driven, zero polling)",
        subcommands: [WaitAgentCommand.self, WaitWorkflowCommand.self]
    )
}

struct WaitAgentCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent",
        abstract: "Wait until an Agent pane reaches a target state (idle, working, waiting, done, ended, form)"
    )

    @Option(name: .long, help: "Target state: idle, working, waiting, done, ended, or form") var until: String
    @Option(name: .long, help: "Maximum wait time in seconds (default 300)") var timeout: Double = 300
    @OptionGroup var options: GlobalOptions

    static let supportedStates: Set = ["idle", "working", "waiting", "done", "ended", "form"]

    func run() throws {
        try rejectRemoteHost(options, command: "wait agent")
        let normalized = until.lowercased()
        guard Self.supportedStates.contains(normalized) else {
            throw ValidationError("--until must be idle, working, waiting, done, ended, or form.")
        }
        guard timeout > 0 else { throw ValidationError("--timeout must be > 0.") }
        guard let paneID = options.pane ?? options.callingPaneId else {
            throw ValidationError("Specify --pane <id> (or run inside tmux).")
        }

        let request = JSONRPCRequest(
            id: UUID().uuidString,
            method: "events.subscribe",
            params: ["topics": .array([.string("agent")]), "pane_id": .string(paneID)]
        )
        var matchedPayload: [String: JSONValue]?

        func matchesPayload(_ payload: [String: JSONValue]) -> Bool {
            let state = payload["agent_state"]?.stringValue?.lowercased()
            let hasForm = payload["open_form_request_id"]?.stringValue != nil
            switch normalized {
            case "form": return hasForm
            case "waiting": return state == "waiting" || hasForm
            case "working": return state == "working"
            case "done": return state == "done" || state == "idle"
            case "idle": return state == "idle"
            case "ended": return state == nil || state == "ended"
            default: return false
            }
        }

        do {
            try SocketClient.stream(
                request,
                socketPath: options.socket,
                totalTimeoutSeconds: timeout,
                onHandshake: { response in
                    if !response.ok {
                        try emitCLIError(
                            id: response.id,
                            code: response.error?.code ?? "wait_failed",
                            message: response.error?.message ?? "Failed to subscribe to agent events.",
                            json: options.json
                        )
                    }
                    if
                        case let .object(snapshot) = response.result?["snapshot"],
                        case let .object(agents) = snapshot["agents"] {
                        if case let .object(paneState) = agents[paneID] {
                            if matchesPayload(paneState) {
                                var payload = paneState
                                payload["pane_id"] = .string(paneID)
                                matchedPayload = payload
                                return false
                            }
                        } else if normalized == "ended" {
                            matchedPayload = ["pane_id": .string(paneID), "agent_state": .string("ended")]
                            return false
                        }
                    }
                    return true
                },
                onEvent: { event in
                    if matchedPayload != nil {
                        return false
                    }
                    if event.event == "agent.removed", normalized == "ended" {
                        let eventPane = event.data?["pane_id"]?.stringValue
                        if eventPane == nil || eventPane == paneID {
                            matchedPayload = ["pane_id": .string(paneID), "agent_state": .string("ended")]
                            return false
                        }
                    }
                    if let data = event.data, matchesPayload(data) {
                        var payload = data
                        if payload["pane_id"] == nil {
                            payload["pane_id"] = .string(paneID)
                        }
                        matchedPayload = payload
                        return false
                    }
                    return true
                }
            )
        } catch CLIError.responseTimeout {
            try emitCLIError(
                code: "timeout",
                message: "Timed out after \(Int(timeout))s waiting for pane \(paneID) to reach '\(normalized)'.",
                json: options.json,
                exitCode: ExitCode(124)
            )
        }

        if let matchedPayload {
            if options.json {
                printResponse(.init(id: request.id, result: matchedPayload), json: true)
            } else {
                let state = matchedPayload["agent_state"]?.stringValue ?? normalized
                print("Pane \(paneID) reached state: \(state)")
            }
        } else {
            try emitCLIError(
                code: "stream_closed",
                message: "Event stream closed before pane \(paneID) reached '\(normalized)'.",
                json: options.json
            )
        }
    }
}

struct WaitWorkflowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "workflow",
        abstract: "Wait until a Workflow run reaches a target status (completed, failed, ended, paused, approval_required, terminal)"
    )

    @Argument(help: "Workflow run UUID") var runID: String
    @Option(name: .long, help: "Target state: completed, failed, ended, paused, approval_required (or approval), or terminal") var until = "terminal"
    @Option(name: .long, help: "Maximum wait time in seconds (default 600)") var timeout: Double = 600
    @OptionGroup var options: GlobalOptions

    static let supportedStates: Set = ["completed", "failed", "ended", "paused", "approval_required", "approval", "terminal"]

    func run() throws {
        try rejectRemoteHost(options, command: "wait workflow")
        guard let uuid = UUID(uuidString: runID)?.uuidString else {
            throw ValidationError("runID must be a valid UUID.")
        }
        let target = until.lowercased()
        guard Self.supportedStates.contains(target) else {
            throw ValidationError("--until must be completed, failed, ended, paused, approval_required, approval, or terminal.")
        }
        guard timeout > 0 else { throw ValidationError("--timeout must be > 0.") }

        let request = JSONRPCRequest(
            id: UUID().uuidString,
            method: "events.subscribe",
            params: ["topics": .array([.string("workflow")])]
        )
        var matched: [String: JSONValue]?

        func matches(_ payload: [String: JSONValue]) -> Bool {
            let status = payload["status"]?.stringValue?.lowercased() ?? ""
            let hasApproval = payload["pending_approval_id"]?.stringValue != nil
            let hasFailedInvocation = payload["has_failed_invocation"]?.boolValue == true
            switch target {
            case "approval_required",
                 "approval":
                return hasApproval
            case "failed":
                return status == "failed" || hasFailedInvocation
            case "terminal":
                return ["completed", "failed", "ended", "cancelled"].contains(status)
            default:
                return status == target
            }
        }

        do {
            try SocketClient.stream(
                request,
                socketPath: options.socket,
                totalTimeoutSeconds: timeout,
                onHandshake: { response in
                    if !response.ok {
                        try emitCLIError(
                            id: response.id,
                            code: response.error?.code ?? "wait_failed",
                            message: response.error?.message ?? "Failed to subscribe to workflow events.",
                            json: options.json
                        )
                    }
                    if
                        case let .object(snapshot) = response.result?["snapshot"],
                        case let .object(workflows) = snapshot["workflows"],
                        case let .object(runState) = workflows[uuid],
                        matches(runState) {
                        var payload = runState
                        payload["run_id"] = .string(uuid)
                        matched = payload
                        return false
                    }
                    return true
                },
                onEvent: { event in
                    if matched != nil {
                        return false
                    }
                    if let data = event.data, data["run_id"]?.stringValue == uuid, matches(data) {
                        matched = data
                        return false
                    }
                    return true
                }
            )
        } catch CLIError.responseTimeout {
            try emitCLIError(
                code: "timeout",
                message: "Timed out after \(Int(timeout))s waiting for workflow run \(uuid) to reach '\(target)'.",
                json: options.json,
                exitCode: ExitCode(124)
            )
        }

        if let matched {
            if options.json {
                printResponse(.init(id: request.id, result: matched), json: true)
            } else {
                let status = matched["status"]?.stringValue ?? target
                print("Workflow run \(uuid) reached status: \(status)")
            }
        } else {
            try emitCLIError(
                code: "stream_closed",
                message: "Event stream closed before workflow run \(uuid) reached '\(target)'.",
                json: options.json
            )
        }
    }
}

struct StreamCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stream",
        abstract: "Stream live ordered terminal output from a pane (reusing tmux control-mode snapshot + live bytes)"
    )

    @Option(name: .long, help: "Payload encoding for --json: base64 (default) or utf8") var encoding = "base64"
    @Flag(name: .long, help: "Emit raw terminal bytes directly to stdout (default when --json is omitted)") var raw = false
    @Flag(name: .customLong("no-snapshot"), help: "Skip emitting the initial scrollback/screen snapshot") var noSnapshot = false
    @Option(name: .long, help: "Optional maximum stream duration in seconds") var timeout: Double?
    @OptionGroup var options: GlobalOptions

    func validate() throws {
        if raw && options.json {
            throw ValidationError("--raw cannot be combined with --json.")
        }
        guard encoding == "base64" || encoding == "utf8" else {
            throw ValidationError("--encoding must be 'base64' or 'utf8'.")
        }
    }

    func run() throws {
        try rejectRemoteHost(options, command: "stream")
        let emitJSON = options.json && !raw
        var params: [String: JSONValue] = [
            "encoding": .string(emitJSON ? encoding : "base64"),
            "include_snapshot": .bool(!noSnapshot),
        ]
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let request = JSONRPCRequest(id: UUID().uuidString, method: "terminal.stream", params: params)
        let encoder = JSONEncoder()
        let termination: SocketClient.StreamTermination

        do {
            termination = try SocketClient.stream(
                request,
                socketPath: options.socket,
                totalTimeoutSeconds: timeout,
                onHandshake: { response in
                    if !response.ok {
                        try emitCLIError(
                            id: response.id,
                            code: response.error?.code ?? "stream_failed",
                            message: response.error?.message ?? "Failed to open terminal stream.",
                            json: emitJSON
                        )
                    }
                    if emitJSON {
                        printResponse(response, json: true)
                        fflush(stdout)
                    } else if
                        !noSnapshot,
                        let b64 = response.result?["snapshot_base64"]?.stringValue,
                        let bytes = Data(base64Encoded: b64) {
                        FileHandle.standardOutput.write(bytes)
                    }
                    return true
                },
                onEvent: { event in
                    if emitJSON {
                        if let data = try? encoder.encode(event), let str = String(data: data, encoding: .utf8) {
                            print(str)
                            fflush(stdout)
                        }
                    } else if
                        event.event == "terminal.data",
                        let b64 = event.data?["data_base64"]?.stringValue,
                        let bytes = Data(base64Encoded: b64) {
                        FileHandle.standardOutput.write(bytes)
                    }
                    return true
                }
            )
        } catch CLIError.responseTimeout where timeout != nil {
            return
        }

        try verifyCleanStreamTermination(termination, label: "Terminal stream")
    }
}

/// Shared stream-termination check for `events`, `stream`, and `plugin logs -f` (R12).
/// Succeeds only on an explicit `stream.end` with `reason == "completed"` (or callback stop);
/// unexpected EOF and any non-completed end reason write a diagnostic to `stderr` (keeping
/// `stdout` clean for `--raw` and `--json`) and fail non-zero.
func verifyCleanStreamTermination(_ termination: SocketClient.StreamTermination, label: String) throws {
    switch termination {
    case .ended("completed"),
         .stoppedByHandshake,
         .stoppedByEvent,
         .cancelled:
        return
    case let .ended(reason):
        FileHandle.standardError.write(Data("\(label) ended abnormally: \(reason ?? "unknown")\n".utf8))
        throw ExitCode.failure
    case .unexpectedEOF:
        FileHandle.standardError.write(Data("\(label) disconnected unexpectedly before stream.end.\n".utf8))
        throw ExitCode.failure
    }
}
