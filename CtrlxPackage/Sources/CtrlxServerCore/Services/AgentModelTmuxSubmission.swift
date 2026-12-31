import CtrlxCore
import CtrlxPluginProtocol
import Foundation

package enum AgentModelTmuxSubmission {
    package static let rejection = "ctrlx-model-input-changed"

    package static func commands(_ command: String, paneID: String, capture: AgentWorkflowTerminalCapture, activeWindow: String? = nil) throws -> [[String]] {
        let bytes = try AgentModelTerminal.commandBytes(command)
        return try pasteCommands(command, bytes: bytes, paneID: paneID, capture: capture, activeWindow: activeWindow)
    }

    package static func escapeTmuxFormatLiteral(_ value: String) -> String {
        value
            .replacingOccurrences(of: "#", with: "##")
            .replacingOccurrences(of: ",", with: "#,")
            .replacingOccurrences(of: "}", with: "#}")
    }

    package static func pasteCommands(
        _ text: String,
        bytes: Data,
        paneID: String,
        capture: AgentWorkflowTerminalCapture,
        activeWindow: String? = nil,
        expectedWindowName: String? = nil
    ) throws -> [[String]] {
        let input: [[String]]
        if capture.bracketedPaste == nil {
            // tmux 3.6a cannot expose bracket_paste_flag, but paste-buffer -p
            // already checks the actual mode before adding paste delimiters.
            // Keep the single-line paste and Return in one guarded command queue.
            let buffer = "ctrlx-model-\(UUID().uuidString)"
            input = [
                ["set-buffer", "-b", buffer, "--", text],
                ["paste-buffer", "-p", "-r", "-d", "-b", buffer, "-t", paneID],
                ["send-keys", "-t", paneID, "Enter"],
            ]
        } else {
            input = [["send-keys", "-t", paneID, "-H"] + bytes.map { String(format: "%02x", $0) }]
        }
        return try guardedCommands(
            input,
            paneID: paneID,
            capture: capture,
            activeWindow: activeWindow,
            expectedWindowName: expectedWindowName
        )
    }

    package static func guardedCommands(
        _ input: [[String]],
        paneID: String,
        capture: AgentWorkflowTerminalCapture,
        activeWindow: String?,
        requireActivePane: Bool = true,
        expectedWindowName: String? = nil
    ) throws -> [[String]] {
        let foreground = capture.foregroundCommand
        guard
            capture.bracketedPaste != false, !foreground.isEmpty, foreground.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }) else { throw AgentModelError("Cannot safely verify the foreground Agent's input mode.") }
        var conditions = [
            capture.bracketedPaste == nil ? "#{==:#{bracket_paste_flag},}" : "#{bracket_paste_flag}",
            "#{==:#{pane_current_command},\(foreground)}", "#{==:#{pane_in_mode},0}",
            "#{==:#{cursor_x},\(capture.cursorX)}", "#{==:#{cursor_y},\(capture.cursorY)}",
            "#{==:#{pane_width},\(capture.width)}", "#{==:#{pane_height},\(capture.height)}",
        ]
        if let activeWindow {
            guard activeWindow.first == "@", UInt64(activeWindow.dropFirst()) != nil else {
                throw AgentModelError("The terminal window could not be verified.")
            }
            conditions.append("#{==:#{window_id},\(activeWindow)}")
            if requireActivePane {
                conditions.append("#{pane_active}")
            }
        }
        if let expectedWindowName {
            conditions.append("#{==:#{window_name},\(escapeTmuxFormatLiteral(expectedWindowName))}")
        }
        let condition = conditions.dropFirst().reduce(conditions[0]) { "#{&&:\($0),\($1)}" }
        let body = input.map { $0.map(\.posixSingleQuoted).joined(separator: " ") }.joined(separator: " ; ")
        return [["if-shell", "-F", "-t", paneID, condition, body, "display-message -p \(rejection)"]]
    }

    /// Guards interactive picker committing keys for window-active-pane callers
    /// without pinning cursor coordinates (which move inside the menu).
    package static func activePaneGuardedCommands(_ input: [[String]], paneID: String, activeWindow: String, requireActivePane: Bool = true) throws -> [[String]] {
        guard activeWindow.first == "@", UInt64(activeWindow.dropFirst()) != nil else {
            throw AgentModelError("The terminal window could not be verified.")
        }
        var conditions = [
            "#{==:#{pane_in_mode},0}",
            "#{==:#{window_id},\(activeWindow)}",
        ]
        if requireActivePane {
            conditions.append("#{pane_active}")
        }
        let condition = conditions.dropFirst().reduce(conditions[0]) { "#{&&:\($0),\($1)}" }
        let body = input.map { $0.map(\.posixSingleQuoted).joined(separator: " ") }.joined(separator: " ; ")
        return [["if-shell", "-F", "-t", paneID, condition, body, "display-message -p \(rejection)"]]
    }
}
