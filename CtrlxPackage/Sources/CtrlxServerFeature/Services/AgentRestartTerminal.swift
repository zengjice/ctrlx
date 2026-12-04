import CtrlxCommon
import CtrlxNetworking
import Foundation

@MainActor
enum AgentRestartTerminal {
    static let rejection = "ctrlx-agent-restart-target-changed"
    static let success = "ctrlx-agent-resumed"
    static let format = "#{pane_pid}\u{1f}#{pane_tty}\u{1f}#{pane_dead}\u{1f}#{pane_current_command}"

    static func process(loginShell: String?, invocation: String, prefix: String?, shellCommand: String) -> [String] {
        let line = prefix.map { "\($0); \(invocation)" } ?? invocation
        // Return to a shell even if Resume reports a CLI error, preserving this tab.
        let shell = loginShell.map { [$0, "-l", "-i"] } ?? ["/bin/sh"]
        return shell + ["-c", line + "; exec /bin/sh -c " + shellCommand.posixSingleQuoted]
    }

    static func environment(from data: Data) throws -> [String: String] {
        guard data.last == 0 else { throw AgentRestartError("Could not read the Resume shell environment. The Agent was kept running.") }
        var environment: [String: String] = [:]
        for entry in data.split(separator: 0) {
            guard let text = String(data: entry, encoding: .utf8), let equals = text.firstIndex(of: "=") else { continue }
            let key = String(text[..<equals])
            environment[key] = String(text[text.index(after: equals)...])
        }
        return environment
    }

    static func loginEnvironment(shell: String, prefix: String?, directory: String, environment: [String: String], runner: ProcessRunner) async throws -> (variables: [String: String], fileCreationMask: String) {
        let marker = "CTRLX_RESUME_\(UUID().uuidString)="
        let printEnvironment = "printf '\\n%s' '\(marker)'; command umask; exec /bin/sh -c '/usr/bin/env -0 | /usr/bin/base64'"
        let command = prefix.map { "\($0); \(printEnvironment)" } ?? printEnvironment
        // Give startup scripts a terminal, while keeping their output off the
        // original Agent's pane and separate from the environment data.
        let arguments = ["-qe", "/dev/null", "/usr/bin/env", "-C", directory, shell, "-l", "-i", "-c", command]
        let result = try await runner.runWithExactEnvironment("/usr/bin/script", arguments, environment, 8, 1_048_576, Data())
        let output = result.stdoutString
        let lines = output.range(of: marker, options: .backwards).map { output[$0.upperBound...].split(whereSeparator: \.isNewline) } ?? []
        guard
            result.isSuccess, !result.outputTruncated, lines.count >= 2,
            lines[0].range(of: #"^[0-7]{1,4}$"#, options: .regularExpression) != nil,
            let data = Data(base64Encoded: String(lines[1])) else {
            throw AgentRestartError("Could not read the Resume shell environment. The Agent was kept running.")
        }
        // Replay ordinary exports, leaving the new shell to supply its own
        // readonly process metadata.
        let readonly: Set = ["BASH_VERSINFO", "EUID", "PPID", "SHELLOPTS", "UID"]
        let variables = try Self.environment(from: data).filter { key, _ in
            !readonly.contains(key) && key.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil
        }
        return (variables, String(lines[0]))
    }

    struct Snapshot: Sendable {
        let processID: String
        let tty: String
        let isDead: Bool
        let command: String
        let remainOnExit: String?

        init(output: String) throws {
            let lines = output.components(separatedBy: "\n")
            let fields = (lines.first ?? "").components(separatedBy: "\u{1f}")
            let value = lines.dropFirst().first(where: { !$0.isEmpty })?.components(separatedBy: " ").last
            guard
                fields.count == 4, Int32(fields[0]).map({ $0 > 1 }) == true,
                fields[1].hasPrefix("/dev/tty"), ["0", "1"].contains(fields[2]),
                value == nil || ["on", "off", "failed"].contains(value) else {
                throw AgentRestartError("The Agent terminal could not be inspected.")
            }
            self.processID = fields[0]
            self.tty = fields[1]
            self.isDead = fields[2] == "1"
            self.command = fields[3]
            self.remainOnExit = value
        }
    }

    static func restoreCommands(paneID: String, snapshot: Snapshot) -> [[String]] {
        if let value = snapshot.remainOnExit {
            [["set-option", "-p", "-t", paneID, "remain-on-exit", value]]
        } else {
            [["set-option", "-pu", "-t", paneID, "remain-on-exit"]]
        }
    }

    static func guardedCommands(paneID: String, snapshot: Snapshot, commands: [[String]]) -> [[String]] {
        let condition = "#{&&:#{==:#{pane_pid},\(snapshot.processID)},#{&&:#{==:#{pane_dead},\(snapshot.isDead ? 1 : 0)},#{==:#{pane_current_command},\(snapshot.command)}}}"
        let body = commands.map { $0.map(\.posixSingleQuoted).joined(separator: " ") }.joined(separator: " ; ")
        return [["if-shell", "-F", "-t", paneID, condition, body, "display-message -p \(rejection)"]]
    }

    static func launchCommands(paneID: String, original: Snapshot, ready: Snapshot, directory: String, process: [String], environment: [String], payload: String?, roleResumeID: UUID? = nil) throws -> [[String]] {
        guard
            original.processID == ready.processID, original.tty == ready.tty,
            ready.isDead || TmuxService.knownShells.contains(ready.command),
            ready.command.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 47, 95].contains($0) }) else {
            throw AgentRestartError("Another process is using this terminal. Check it before resuming manually.")
        }
        var commands: [[String]] = []
        if let payload {
            commands.append(["set-option", "-p", "-t", paneID, RoomLaunchPreparation.launchPayloadOption, payload])
        }
        commands.append(["respawn-pane", "-k", "-t", paneID, "-c", directory] + environment.flatMap { ["-e", $0] } + process)
        if let roleResumeID {
            commands.append(["set-option", "-p", "-t", paneID, AgentRoleRecovery.launchTokenOption, roleResumeID.uuidString])
        }
        commands += restoreCommands(paneID: paneID, snapshot: original)
        commands.append(["display-message", "-p", success])
        return guardedCommands(paneID: paneID, snapshot: ready, commands: commands)
    }

    static func validateStopped(_ snapshot: Snapshot, occupants: ProcessResult) throws {
        let pids = Set(occupants.stdoutString.split(whereSeparator: \.isWhitespace).map(String.init))
        guard occupants.isSuccess || (occupants.exitCode == 1 && pids.isEmpty) else {
            throw AgentRestartError("Could not inspect the terminal processes. Nothing was restarted.")
        }
        guard snapshot.isDead ? pids.isEmpty : (pids == [snapshot.processID] && TmuxService.knownShells.contains(snapshot.command)) else {
            throw AgentRestartError("A program is still using this terminal. Exit it before resuming the saved conversation.")
        }
    }
}
