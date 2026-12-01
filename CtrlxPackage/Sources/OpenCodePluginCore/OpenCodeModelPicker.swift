import CtrlxPluginProtocol
import Foundation
import SwiftTerm

extension OpenCodePluginCore {
    final private class PickerDelegate: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) { }
    }

    /// OpenCode 1.18 renders only the active option in bold on a highlighted
    /// background. Bound the scan to the actual dialog, excluding its query,
    /// title and the conversation visible behind it.
    static func selectedPickerOption(_ screen: AgentModelTerminal.Screen, title: String, query: String, choices: Set<String>) -> String? {
        guard (20...4_096).contains(screen.width), title.count < screen.width - 4, (6...512).contains(screen.height) else { return nil }
        let rows = screen.ansi.components(separatedBy: "\n")
        guard rows.count >= screen.height else { return nil }
        let delegate = PickerDelegate()
        defer { withExtendedLifetime(delegate) { } }
        let terminal = Terminal(delegate: delegate, options: .init(cols: screen.width, rows: screen.height))
        for row in 0..<screen.height {
            terminal.feed(text: "\u{1b}[\(row + 1);1H\(rows[row])")
        }
        func text(_ row: Int, _ start: Int = 0, _ end: Int = -1) -> String {
            terminal.getLine(row: row)?.translateToString(trimRight: true, startCol: start, endCol: end, skipNullCellsFollowingWide: true, characterProvider: {
                let value = terminal.getCharacter(for: $0)
                return value == "\0" ? " " : value
            }) ?? ""
        }
        for header in 0..<(screen.height - 4) {
            guard let cells = terminal.getLine(row: header) else { continue }
            for column in 4..<(screen.width - title.count) where cells[column].attribute.style.contains(.bold) {
                guard text(header, column, column + title.count) == title else { continue }
                let left = column - 4
                guard column + title.count < screen.width - 6 else { continue }
                guard let escape = ((column + title.count)..<(screen.width - 6)).first(where: { text(header, $0, $0 + 3) == "esc" }) else { continue }
                let right = escape + 7
                guard text(header + 2, column, right - 4).trimmingCharacters(in: .whitespaces) == query else { continue }
                let background = cells[left].attribute.bg
                var selected: [String] = []
                var endFound = false
                for row in (header + 4)..<screen.height {
                    guard let line = terminal.getLine(row: row), line[left].attribute.bg == background else {
                        endFound = true
                        break
                    }
                    var start = left
                    while start < right {
                        guard line[start].attribute.style.contains(.bold), line[start].attribute.bg != background else {
                            start += 1
                            continue
                        }
                        var end = start + 1
                        while end < right, line[end].attribute.style.contains(.bold) {
                            end += 1
                        }
                        let label = text(row, start, end).trimmingCharacters(in: .whitespaces)
                        var labels = choices.contains(label) ? [label] : []
                        let favorite = " (Favorite)"
                        if title == "Select model", label.hasSuffix(favorite) {
                            let name = String(label.dropLast(favorite.count))
                            if choices.contains(name) {
                                labels.append(name)
                            }
                        }
                        selected += labels
                        start = end
                    }
                }
                if endFound, selected.count == 1 {
                    return selected[0]
                }
            }
        }
        return nil
    }

    private func waitForPicker(_ title: String, query: String, choices: Set<String>, terminal: AgentModelTerminal, matching: (String) -> Bool = { _ in true }) async throws -> String {
        var previous: String?
        for _ in 0..<20 {
            try Task.checkCancellation()
            guard let screen = try await terminal.readScreen() else { throw AgentModelError("OpenCode needs a styled terminal snapshot to verify its selected model.") }
            let item = Self.selectedPickerOption(screen, title: title, query: query, choices: choices)
            if let item, matching(item), item == previous {
                return item
            }
            // The query can paint before its filtered options. Require the
            // highlighted option to survive a second rendered snapshot.
            previous = item
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AgentModelError("OpenCode's selected option could not be verified. No model choice was confirmed.")
    }

    func pick(_ title: String, value: String, choices: Set<String>, terminal: AgentModelTerminal) async throws {
        _ = try await terminal.wait { $0.contains(where: { $0.contains(title) }) ? true : nil }
        try await terminal.send([.ctrl("u"), .text(value)])
        var current = try await waitForPicker(title, query: value, choices: choices, terminal: terminal)
        var visited = Set<String>()
        while current != value {
            guard visited.insert(current).inserted else { throw AgentModelError("The requested OpenCode option was not found. No model choice was confirmed.") }
            try await terminal.send([.down])
            let previous = current
            current = try await waitForPicker(title, query: value, choices: choices, terminal: terminal, matching: { $0 != previous })
        }
        _ = try await waitForPicker(title, query: value, choices: choices, terminal: terminal, matching: { $0 == value })
        try await terminal.send([.enter])
    }
}
