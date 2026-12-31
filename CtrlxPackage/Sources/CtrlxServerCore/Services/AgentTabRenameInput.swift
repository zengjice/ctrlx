import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

package enum AgentTabRenameInput {
    package static func validTitle(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 200 && name.utf8.count <= 1_000 &&
            !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }

    package static func isDialog(_ capture: AgentWorkflowTerminalCapture, title: String) -> Bool {
        guard !capture.inCopyMode, capture.cursorVisible else { return false }
        return capture.plainLines.enumerated().contains { row, line in
            guard (row + 2...row + 4).contains(capture.cursorY) else { return false }
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.last == "esc" && fields.dropLast().joined(separator: " ") == title
        }
    }

    package static func cursorLine(_ capture: AgentWorkflowTerminalCapture) -> String? {
        let lines = capture.plainLines
        guard lines.indices.contains(capture.cursorY) else { return nil }
        return lines[capture.cursorY].trimmingCharacters(in: .whitespaces)
    }

    @MainActor
    package static func hasBusyFooter(_ capture: AgentWorkflowTerminalCapture, composer: AgentWorkflowComposer? = nil) -> Bool {
        if let composer, !composer.busyFooterBelowHints.isEmpty {
            return AgentWorkflowComposerInspection.hasBusyBelowFooter(capture, composer: composer)
        }
        let lines = capture.plainLines
        let start = max(0, capture.cursorY - 8)
        let end = min(lines.count, capture.cursorY + 4)
        return start < end && lines[start..<end].contains {
            $0.localizedCaseInsensitiveContains("esc to interrupt") || $0.localizedCaseInsensitiveContains("esc to stop")
        }
    }

    package static func isSlashDraft(_ capture: AgentWorkflowTerminalCapture, command: String) -> Bool {
        guard !capture.inCopyMode, capture.cursorVisible else { return false }
        return cursorLine(capture) == "┃  \(command)"
    }

    package static func isFirstSlashOption(_ capture: AgentWorkflowTerminalCapture, command: String, title: String) -> Bool {
        guard isSlashDraft(capture, command: command), capture.cursorY >= 2 else { return false }
        let menu = capture.plainLines[..<(capture.cursorY - 1)].reversed().prefix {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("┃ /") && line.hasSuffix("┃")
        }
        guard let first = menu.last else { return false }
        return first.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased() == "┃ \(command) \(title.lowercased()) ┃"
    }

    @MainActor
    package static func waitForScreen(
        read: @MainActor () async throws -> AgentWorkflowTerminalCapture, matching: (AgentWorkflowTerminalCapture) -> Bool
    ) async throws -> AgentWorkflowTerminalCapture {
        for _ in 0..<15 {
            let capture = try await read()
            if matching(capture) {
                return capture
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AgentWorkflowError("The Agent's rename dialog could not be verified. Check the terminal before trying again.")
    }
}
