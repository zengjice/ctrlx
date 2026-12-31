import CtrlxCore
import CtrlxNetworking
import Foundation

@MainActor
package enum AgentRestartTerminal {
    package static let rejection = "ctrlx-agent-restart-target-changed"
    package static let success = "ctrlx-agent-resumed"
    package static let restored = "ctrlx-agent-exit-setting-restored"
    package static let format = "#{pane_pid}\u{1f}#{pane_tty}\u{1f}#{pane_dead}\u{1f}#{pane_current_command}"

    package static func process(loginShell: String?, invocation: String, prefix: String?, shellCommand: String) -> [String] {
        let line = prefix.map { "\($0); \(invocation)" } ?? invocation
        // Return to a shell even if Resume reports a CLI error, preserving this tab.
        let shell = loginShell.map { [$0, "-l", "-i"] } ?? ["/bin/sh"]
        return shell + ["-c", line + "; exec /bin/sh -c " + shellCommand.posixSingleQuoted]
    }

    package static func environment(from data: Data) throws -> [String: String] {
        guard data.last == 0 else { throw AgentRestartError("Could not read the Resume shell environment. The Agent was kept running.") }
        var environment: [String: String] = [:]
        for entry in data.split(separator: 0) {
            guard let text = String(data: entry, encoding: .utf8), let equals = text.firstIndex(of: "=") else { continue }
            let key = String(text[..<equals])
            environment[key] = String(text[text.index(after: equals)...])
        }
        return environment
    }

    package static func loginEnvironment(shell: String, prefix: String?, directory: String, environment: [String: String], runner: ProcessRunner) async throws -> (variables: [String: String], fileCreationMask: String) {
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

    package struct Snapshot: Equatable, Sendable {
        package let processID: String
        package let tty: String
        package let isDead: Bool
        package let command: String
        package let remainOnExit: String?

        package init(output: String) throws {
            let lines = output.components(separatedBy: "\n")
            let fields = (lines.first ?? "").components(separatedBy: "\u{1f}")
            let value = lines.dropFirst().first(where: { !$0.isEmpty })?.components(separatedBy: " ").last
            guard
                fields.count == 4,
                Int32(fields[0]).map({ $0 > 1 }) == true || (fields[2] == "1" && fields[0].isEmpty),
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

        package func canFollow(_ original: Snapshot) -> Bool {
            // tmux 3.8 clears pane_pid on death. Workspace identity, old runtime
            // exit and tty occupants are verified separately before respawn.
            tty == original.tty && (processID == original.processID || (isDead && processID.isEmpty))
        }
    }

    package static func readExitSetting(paneID: String) -> [String] {
        ["show-options", "-p", "-q", "-t", paneID, "remain-on-exit"]
    }

    private static func restoreCommands(paneID: String, snapshot: Snapshot) -> [[String]] {
        if let value = snapshot.remainOnExit {
            [["set-option", "-p", "-t", paneID, "remain-on-exit", value]]
        } else {
            [["set-option", "-pu", "-t", paneID, "remain-on-exit"]]
        }
    }

    package static func reply(_ result: ProcessResult) -> String? {
        guard result.isSuccess, !result.outputTruncated, result.stderr.isEmpty else { return nil }
        return String(data: result.stdout, encoding: .utf8)?.trimmingCharacters(in: .newlines)
    }

    package static func confirmed(_ reply: String, original: Snapshot, marker: String) -> Bool {
        let setting = original.remainOnExit.map { "remain-on-exit \($0)\n" } ?? ""
        return reply == setting + marker
    }

    private static func terminalCondition(_ snapshot: Snapshot) -> String {
        "#{&&:#{==:#{pane_pid},\(snapshot.processID)},#{==:#{pane_tty},\(snapshot.tty)}}"
    }

    /// Only undo our temporary pane option. The foreground command may still be
    /// changing, but a dead or replaced pane must be left alone.
    package static func guardedRestore(paneID: String, original: Snapshot) -> [[String]] {
        let condition = "#{&&:\(terminalCondition(original)),#{&&:#{==:#{pane_dead},0},#{==:#{remain-on-exit},on}}}"
        let commands = restoreCommands(paneID: paneID, snapshot: original) + [readExitSetting(paneID: paneID), ["display-message", "-p", restored]]
        return guardedCommands(paneID: paneID, condition: condition, commands: commands)
    }

    package static func guardedCommands(paneID: String, snapshot: Snapshot, commands: [[String]]) -> [[String]] {
        let condition = "#{&&:\(terminalCondition(snapshot)),#{&&:#{==:#{pane_dead},\(snapshot.isDead ? 1 : 0)},#{==:#{pane_current_command},\(snapshot.command)}}}"
        return guardedCommands(paneID: paneID, condition: condition, commands: commands)
    }

    private static func guardedCommands(paneID: String, condition: String, commands: [[String]]) -> [[String]] {
        let body = commands.map { $0.map(\.posixSingleQuoted).joined(separator: " ") }.joined(separator: " ; ")
        return [["if-shell", "-F", "-t", paneID, condition, body, "display-message -p \(rejection)"]]
    }

    package static func launchCommands(paneID: String, original: Snapshot, ready: Snapshot, directory: String, process: [String], environment: [String], payload: String?, roleResumeID: UUID? = nil) throws -> [[String]] {
        guard
            ready.canFollow(original),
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
            commands.append(["set-option", "-p", "-t", paneID, AgentLaunchTokens.roleResumeOption, roleResumeID.uuidString])
        }
        commands += restoreCommands(paneID: paneID, snapshot: original)
        if roleResumeID == nil {
            commands.append(readExitSetting(paneID: paneID))
        }
        commands.append(["display-message", "-p", success])
        return guardedCommands(paneID: paneID, snapshot: ready, commands: commands)
    }

    package static func isFree(_ snapshot: Snapshot, occupants: ProcessResult) throws -> Bool {
        // macOS removes the tty when the pane dies. ps then exits 1 with
        // empty stdout and a diagnostic, sometimes before tmux reports death.
        guard
            !occupants.outputTruncated,
            let output = String(data: occupants.stdout, encoding: .utf8),
            (occupants.isSuccess && occupants.stderr.isEmpty) || (occupants.exitCode == 1 && output.isEmpty) else {
            throw AgentRestartError("Could not verify that the Agent terminal is free.")
        }
        let pids = Set(output.split(whereSeparator: \.isWhitespace).map(String.init))
        return snapshot.isDead ? pids.isEmpty : (pids == [snapshot.processID] && TmuxService.knownShells.contains(snapshot.command))
    }

    package static func validateStopped(_ snapshot: Snapshot, occupants: ProcessResult) throws {
        guard try isFree(snapshot, occupants: occupants) else {
            throw AgentRestartError("A program is still using this terminal. Exit it before resuming the saved conversation.")
        }
    }
}
