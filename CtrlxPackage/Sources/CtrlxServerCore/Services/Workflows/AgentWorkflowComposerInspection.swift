import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import SwiftTerm

package struct AgentWorkflowTerminalCapture: Equatable, Sendable {
    package let ansi: String
    package let width: Int
    package let height: Int
    package let cursorX: Int
    package let cursorY: Int
    package let cursorVisible: Bool
    /// Nil when the tmux server cannot report this mode.
    package let bracketedPaste: Bool?
    package let inCopyMode: Bool
    package let foregroundCommand: String

    package static func parse(_ output: String) throws -> Self {
        guard let newline = output.firstIndex(of: "\n") else { throw AgentWorkflowError("The terminal snapshot is incomplete.") }
        let values = output[..<newline].components(separatedBy: "\u{1f}")
        guard
            values.count == 8,
            let width = Int(values[0]), let height = Int(values[1]), let x = Int(values[2]), let y = Int(values[3]),
            [values[4], values[6]].allSatisfy({ $0 == "0" || $0 == "1" }),
            ["", "0", "1"].contains(values[5]) else {
            throw AgentWorkflowError("Cannot inspect this tmux terminal's input mode.")
        }
        return .init(
            ansi: String(output[output.index(after: newline)...]), width: width, height: height, cursorX: x, cursorY: y,
            cursorVisible: values[4] == "1", bracketedPaste: values[5].isEmpty ? nil : values[5] == "1",
            inCopyMode: values[6] == "1", foregroundCommand: values[7]
        )
    }

    package var plainLines: [String] {
        ansi.replacingOccurrences(of: "\u{1b}\\]8;[^\r\n\u{1b}\u{7}]*(?:\u{1b}\\\\|\u{7})", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{1b}\\[[0-9;:]*m", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{a0}", with: " ")
            .components(separatedBy: "\n")
    }
}

package enum AgentWorkflowComposerInspection {
    final private class Delegate: TerminalDelegate {
        package func send(source: Terminal, data: ArraySlice<UInt8>) { }
    }

    package static func questionScreen(_ capture: AgentWorkflowTerminalCapture) -> PluginQuestionTerminal.Screen {
        let delegate = Delegate()
        defer { withExtendedLifetime(delegate) { } }
        let terminal = Terminal(delegate: delegate, options: .init(cols: capture.width, rows: capture.height))
        for (row, text) in capture.ansi.components(separatedBy: "\n").prefix(capture.height).enumerated() {
            terminal.feed(text: "\u{1b}[\(row + 1);1H\(text)")
        }
        var dimmed = false
        if let line = terminal.getLine(row: capture.cursorY), capture.cursorVisible {
            let textCells = (capture.cursorX..<capture.width).filter {
                let character = terminal.getCharacter(for: line[$0])
                return character != "\0" && character != " "
            }
            dimmed = !textCells.isEmpty && textCells.allSatisfy { line[$0].attribute.style.contains(.dim) }
        }
        let lines = (0..<capture.height).map { row in
            terminal.getLine(row: row)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true, characterProvider: {
                let character = terminal.getCharacter(for: $0)
                return character == "\0" || character == "\u{a0}" ? " " : character
            }) ?? ""
        }
        let surface = questionInputSurface(terminal: terminal, lines: lines, capture: capture)
        return .init(lines: lines, cursorX: capture.cursorX, cursorY: capture.cursorY, inputSurface: surface, dimmedInput: dimmed, cursorVisible: capture.cursorVisible)
    }

    private static func questionInputSurface(
        terminal: Terminal,
        lines: [String],
        capture: AgentWorkflowTerminalCapture
    ) -> Range<Int>? {
        guard capture.height > 0, !lines.isEmpty else { return nil }

        func isShadedRow(_ row: Int) -> Bool {
            guard capture.width >= 3, row >= 0, row < capture.height, let line = terminal.getLine(row: row) else { return false }
            let background = line[1].attribute.bg
            return background != .defaultColor && background != .defaultInvertedColor && line[capture.width - 2].attribute.bg == background
        }

        var shadedSurface: Range<Int>?
        if
            let anchor = (0..<capture.height).reversed().first(where: isShadedRow),
            let line = terminal.getLine(row: anchor) {
            let background = line[1].attribute.bg
            func matches(_ row: Int) -> Bool {
                guard let line = terminal.getLine(row: row) else { return false }
                return [1, capture.width - 2].allSatisfy { line[$0].attribute.bg == background }
            }
            var first = anchor, last = anchor
            while first > 0, matches(first - 1) {
                first -= 1
            }
            while last + 1 < capture.height, matches(last + 1) {
                last += 1
            }
            shadedSurface = first..<(last + 1)
        }

        if capture.cursorVisible, let shadedSurface, shadedSurface.contains(capture.cursorY) {
            return shadedSurface
        }

        let trimmed = lines.map { $0.trimmingCharacters(in: .whitespaces) }

        func isRule(_ row: Int) -> Bool {
            guard row >= 0, row < lines.count else { return false }
            let value = lines[row]
            return value.count >= max(20, capture.width - 1) && value.allSatisfy { $0 == "─" }
        }

        func footerKind(in range: Range<Int>) -> (synchronous: Bool, footerRow: Int)? {
            guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= trimmed.count else { return nil }
            guard let lastNonEmpty = trimmed[range].lastIndex(where: { !$0.isEmpty }) else { return nil }
            let tailStart = max(range.lowerBound, lastNonEmpty - 3)
            let tail = trimmed[tailStart...lastNonEmpty]
            let footer = tail.joined(separator: " ")
            let hints = tail.flatMap { $0.components(separatedBy: "|") }.map { $0.trimmingCharacters(in: .whitespaces) }
            let synchronous = hints.contains("enter to submit answer") || hints.contains("enter to submit all")
            let asynchronous = tail.contains { $0 == "enter submit" || $0.hasPrefix("enter submit ") }
                && footer.contains("skip")
                && (footer.contains("main prompt") || footer.contains("prev question"))
            guard synchronous || asynchronous else { return nil }
            guard let footerRow = (tailStart...lastNonEmpty).last(where: {
                trimmed[$0].contains(synchronous ? "to submit" : " submit")
            }) else { return nil }
            return (synchronous, footerRow)
        }

        func isSyncQuestionProgress(_ row: Int) -> Bool {
            guard !lines[row].hasPrefix("   ") else { return false }
            let words = trimmed[row].split(separator: " ")
            guard words.count >= 2, words[0] == "Question" else { return false }
            let numbers = words[1].split(separator: "/")
            guard
                numbers.count == 2,
                numbers.allSatisfy({ $0.first != "0" && $0.utf8.allSatisfy { (48...57).contains($0) } }),
                let current = Int(numbers[0]), let total = Int(numbers[1]),
                current > 0, current <= total else { return false }
            return true
        }

        func isSelectedOption(_ line: String) -> Bool {
            guard line.hasPrefix("› ") else { return false }
            let value = line.dropFirst(2)
            guard let dot = value.range(of: ". ") else { return false }
            let digits = value[..<dot.lowerBound]
            return !digits.isEmpty && digits.first != "0" && digits.utf8.allSatisfy { (48...57).contains($0) }
        }

        func asyncHeaderEndRow(before anchorRow: Int) -> Int? {
            var scanFloor = 0
            for row in stride(from: anchorRow - 1, through: 0, by: -1) {
                if isShadedRow(row) || isRule(row) {
                    scanFloor = row + 1
                    break
                }
            }
            for endRow in stride(from: anchorRow - 1, through: scanFloor, by: -1) {
                guard !trimmed[endRow].isEmpty else { continue }
                let minStart = max(scanFloor, endRow - 2)
                for startRow in stride(from: endRow, through: minStart, by: -1) {
                    guard !trimmed[startRow].isEmpty else { break }
                    guard lines[startRow].first?.isWhitespace == false else { continue }
                    var words = trimmed[startRow...endRow].joined(separator: " ").split(whereSeparator: \.isWhitespace)
                    if words.first == "•" {
                        words.removeFirst()
                    }
                    if words == ["Queued", "follow-up", "inputs"] {
                        return endRow
                    }
                }
            }
            return nil
        }

        // Detached terminals (e.g. Orbie) do not answer Codex's OSC 11 query,
        // so Codex draws expanded questions unshaded and wraps the collapsed
        // composer in full-width horizontal rules. Earlier user message bubbles
        // can still be shaded above, so unshaded detection never crosses a
        // shaded row or horizontal rule.
        if let lastNonEmpty = trimmed.lastIndex(where: { !$0.isEmpty }) {
            let end = lastNonEmpty + 1
            if let (synchronous, footerRow) = footerKind(in: 0..<end), (footerRow..<end).allSatisfy({ !isShadedRow($0) && !isRule($0) }) {
                let anchorRow: Int?
                if capture.cursorVisible {
                    let validCursor = capture.cursorY >= 0 && capture.cursorY < footerRow && capture.cursorX >= 2
                        && (capture.cursorY..<footerRow).allSatisfy { !isShadedRow($0) && !isRule($0) }
                    anchorRow = validCursor ? capture.cursorY : nil
                } else {
                    var selectedRow: Int?
                    for row in stride(from: footerRow - 1, through: 0, by: -1) {
                        if isShadedRow(row) || isRule(row) { break }
                        if isSelectedOption(trimmed[row]) {
                            selectedRow = row
                            break
                        }
                    }
                    anchorRow = selectedRow
                }
                if let anchorRow {
                    let headerEndRow: Int?
                    if synchronous {
                        var found: Int?
                        for row in stride(from: anchorRow - 1, through: 0, by: -1) {
                            if isShadedRow(row) || isRule(row) { break }
                            if isSyncQuestionProgress(row) {
                                found = row
                                break
                            }
                        }
                        headerEndRow = found
                    } else {
                        headerEndRow = asyncHeaderEndRow(before: anchorRow)
                    }
                    if let headerEndRow {
                        let start = synchronous ? headerEndRow : headerEndRow + 1
                        if headerEndRow + 1 < anchorRow, trimmed[(headerEndRow + 1)..<anchorRow].contains(where: { !$0.isEmpty }) {
                            return start..<end
                        }
                    }
                }
            }
        }

        if
            !capture.cursorVisible,
            let shadedSurface,
            trimmed[shadedSurface.upperBound...].allSatisfy(\.isEmpty) || footerKind(in: shadedSurface) != nil {
            return shadedSurface
        }

        if
            capture.cursorVisible,
            isRule(capture.cursorY - 1),
            isRule(capture.cursorY + 1),
            lines[capture.cursorY - 1] == lines[capture.cursorY + 1] {
            return (capture.cursorY - 1)..<(capture.cursorY + 2)
        }

        return nil
    }

    @MainActor
    package static func settledCapture(
        composer: AgentWorkflowComposer,
        capture: @MainActor () async throws -> AgentWorkflowTerminalCapture
    ) async throws -> AgentWorkflowTerminalCapture {
        var current = try await capture()
        // Focusing a tab can Fit it. Codex briefly moves its cursor onto a
        // blank row while redrawing, even though its composer is still empty.
        for _ in 0..<4 {
            guard !current.inCopyMode, readiness(current, composer: composer) == .unavailable else { return current }
            try await Task.sleep(for: .milliseconds(100))
            current = try await capture()
        }
        return current
    }

    /// Off-MainActor settle retry starting from an already-captured screen.
    package static func settleCapture(
        initial: AgentWorkflowTerminalCapture,
        composer: AgentWorkflowComposer,
        capture: @Sendable () async throws -> AgentWorkflowTerminalCapture
    ) async throws -> AgentWorkflowTerminalCapture {
        var current = initial
        for _ in 0..<4 {
            guard !current.inCopyMode, readiness(current, composer: composer) == .unavailable else { return current }
            try await Task.sleep(for: .milliseconds(100))
            current = try await capture()
        }
        return current
    }

    package static func hasImages(_ capture: AgentWorkflowTerminalCapture, composer: AgentWorkflowComposer, count: Int) -> Bool {
        imageNumbers(capture, composer: composer)?.count == count
    }

    package static func imageNumbers(_ capture: AgentWorkflowTerminalCapture, composer: AgentWorkflowComposer) -> [Int]? {
        guard
            capture.bracketedPaste != false, !capture.inCopyMode,
            capture.cursorY >= 0, capture.cursorY < capture.height else { return nil }
        let lines = capture.plainLines
        guard
            lines.count >= capture.height,
            let start = (max(0, capture.cursorY - 16)...capture.cursorY).reversed().first(where: { lines[$0].hasPrefix(composer.prompt) }) else { return nil }
        if composer.usesMediaSummary {
            guard
                start == capture.cursorY,
                capture.cursorX == composer.prompt.count,
                start >= 2 else { return nil }
            let rawBody = lines[start].dropFirst(composer.prompt.count)
            let isEmptyOrPlaceholder: Bool
            if rawBody.allSatisfy(\.isWhitespace) {
                isEmptyOrPlaceholder = true
            } else {
                isEmptyOrPlaceholder = withRenderedTerminal(capture) { terminal in
                    let rendered = rowText(terminal, row: start)
                    let body = String(rendered.dropFirst(composer.prompt.count)).trimmingCharacters(in: .whitespaces)
                    guard !body.isEmpty else { return true }
                    return matchesColoredPlaceholder(
                        body: body,
                        capture: capture,
                        terminal: terminal,
                        row: start,
                        composer: composer
                    )
                } ?? false
            }
            guard
                isEmptyOrPlaceholder,
                case let .counted(count) = Self.attachedMediaState(above: start, text: { lines[$0] }),
                (1...AgentWorkflowWire.maximumAttachments).contains(count) else { return nil }
            return Array(1...count)
        }
        let text = ([String(lines[start].dropFirst(composer.prompt.count))] + Array(lines[(start + 1)..<(capture.cursorY + 1)]))
            .joined().filter { !$0.isWhitespace }
        guard !text.isEmpty, text.replacingOccurrences(of: "\\[Image#[1-9][0-9]*\\]", with: "", options: .regularExpression).isEmpty else { return nil }
        let parts = text.components(separatedBy: "[Image#").dropFirst()
        let numbers = parts.compactMap { Int($0.dropLast()) }
        guard numbers.count == parts.count, Set(numbers).count == numbers.count else { return nil }
        return numbers
    }

    package struct Result: Equatable, Sendable {
        package let readiness: AgentWorkflowReadiness
        package let issue: String?
        /// True only when a plugin's initial empty startup splash skeleton (e.g.
        /// Codex `>_ OpenAI Codex` with blank body and dim placeholder, before any
        /// conversation output) matches `.ready`.
        package let isStartupSplashSkeleton: Bool

        package init(readiness: AgentWorkflowReadiness, issue: String?, isStartupSplashSkeleton: Bool = false) {
            self.readiness = readiness
            self.issue = issue
            self.isStartupSplashSkeleton = isStartupSplashSkeleton
        }
    }

    package static func hasBusyBelowFooter(_ capture: AgentWorkflowTerminalCapture, composer: AgentWorkflowComposer) -> Bool {
        let lines = capture.plainLines
        return hasBusyBelow(row: capture.cursorY, height: lines.count, text: { lines[$0] }, composer: composer)
    }

    private static func hasBusyBelow(
        row: Int,
        height: Int,
        text: (Int) -> String,
        composer: AgentWorkflowComposer
    ) -> Bool {
        guard !composer.busyFooterBelowHints.isEmpty else { return false }
        let start = max(0, min(height, row + 1))
        let end = max(start, min(height, row + 4))
        guard start < end else { return false }
        let hints = composer.busyFooterBelowHints + ["esc to interrupt", "esc to stop"]
        return (start..<end).contains { index in
            let line = text(index)
            return hints.contains { line.localizedCaseInsensitiveContains($0) }
        }
    }

    package static func readiness(
        _ capture: AgentWorkflowTerminalCapture,
        composer: AgentWorkflowComposer,
        allowUnknownBracketedPaste: Bool = true,
        requireIdleFooter: Bool = false
    ) -> AgentWorkflowReadiness {
        inspect(
            capture,
            composer: composer,
            allowUnknownBracketedPaste: allowUnknownBracketedPaste,
            requireIdleFooter: requireIdleFooter
        ).readiness
    }

    package static func apply(_ capture: AgentWorkflowTerminalCapture, composer: AgentWorkflowComposer, to instance: inout AgentWorkflowInstance) {
        let inspection = inspect(capture, composer: composer)
        instance.readiness = inspection.readiness
        instance.inputIssue = inspection.issue
    }

    package static let copyModeIssue = "The terminal is in tmux copy mode. Exit copy mode in the Agent tab, then try again."

    package static func isCopyModeIssue(_ issue: String?) -> Bool {
        issue == Self.copyModeIssue
    }

    package static func inspect(
        _ capture: AgentWorkflowTerminalCapture,
        composer: AgentWorkflowComposer,
        allowUnknownBracketedPaste: Bool = true,
        forNavigation: Bool = false,
        requireIdleFooter: Bool = false
    ) -> Result {
        if capture.inCopyMode {
            return .init(readiness: .unavailable, issue: Self.copyModeIssue)
        }
        guard capture.bracketedPaste == true || (allowUnknownBracketedPaste && capture.bracketedPaste == nil) else {
            return .init(readiness: .unavailable, issue: "The Agent's paste mode could not be verified. Finish startup in its terminal, then try again.")
        }
        guard
            capture.width >= 20, capture.width <= 4_096,
            capture.height > 0, capture.height <= 512,
            capture.cursorY >= 0, capture.cursorY < capture.height else {
            return .init(readiness: .unavailable, issue: "The terminal snapshot has invalid dimensions or cursor coordinates. Open the Agent tab and try again.")
        }
        guard capture.cursorX >= 0, capture.cursorX < capture.width, forNavigation || capture.cursorX == composer.prompt.count || (composer.allowsLeadingWhitespace && capture.cursorX >= composer.prompt.count && capture.cursorX < capture.width) else {
            return .init(readiness: .unavailable, issue: "The cursor is not at the start of the Agent input. Check its tab for an unsent draft or an open dialog.")
        }
        let rows = capture.ansi.components(separatedBy: "\n")
        guard rows.count >= capture.height else {
            return .init(readiness: .unavailable, issue: "The terminal snapshot is incomplete. Open the Agent tab and try again.")
        }
        let delegate = Delegate()
        defer { withExtendedLifetime(delegate) { } }
        let terminal = Terminal(delegate: delegate, options: .init(cols: capture.width, rows: capture.height))
        // tmux preserves SGR across lines. Position each row explicitly so a
        // full-width row cannot introduce a second newline through autowrap.
        for row in 0..<capture.height {
            terminal.feed(text: "\u{1b}[\(row + 1);1H\(rows[row])")
        }
        func text(_ row: Int) -> String {
            terminal.getLine(row: row)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true, characterProvider: {
                let character = terminal.getCharacter(for: $0)
                return character == "\0" || character == "\u{a0}" ? " " : character
            }) ?? ""
        }
        func isRule(_ index: Int) -> Bool {
            guard index >= 0, index < capture.height else { return false }
            let value = text(index)
            return value.count >= capture.width - 1 && value.allSatisfy { $0 == "─" }
        }
        func isContextDividerBottomRule(_ index: Int, topRow: Int?) -> Bool {
            guard composer.allowsContextDividerInBottomRule, index >= 0, index < capture.height else { return false }
            let value = text(index)
            guard value.count >= capture.width - 1 else { return false }
            let leading = value.prefix(while: { $0 == "─" }).count
            let trailing = value.reversed().prefix(while: { $0 == "─" }).count
            guard leading >= 1, trailing >= 1, leading + trailing < value.count else { return false }
            let middle = value.dropFirst(leading).dropLast(trailing)
            guard middle.wholeMatch(of: #/ ctx (?:0|[1-9][0-9]?|100)% /#) != nil else { return false }
            if let topRow {
                let lastColumn = value.count - 1
                guard
                    lastColumn >= 1, lastColumn < capture.width,
                    let top = terminal.getLine(row: topRow),
                    let bottom = terminal.getLine(row: index) else { return false }
                guard
                    terminal.getCharacter(for: top[0]) == "─",
                    [0, lastColumn].allSatisfy({ column in
                        terminal.getCharacter(for: bottom[column]) == "─" && bottom[column].attribute == top[0].attribute
                    }) else { return false }
            }
            return true
        }
        func isBottomRule(_ index: Int, topRow: Int?) -> Bool {
            isRule(index) || isContextDividerBottomRule(index, topRow: topRow)
        }
        let navigationBottom = forNavigation && composer.enclosedByRules
            ? ((capture.cursorY + 1)..<min(capture.height, capture.cursorY + 17)).first(where: { isBottomRule($0, topRow: nil) })
            : nil
        func isTitledTopRule(before row: Int, bottomRow: Int?) -> Bool {
            guard
                composer.allowsTitleInTopRule, row > 0,
                let top = terminal.getLine(row: row - 1), let bottomRow,
                let bottom = terminal.getLine(row: bottomRow) else { return false }
            guard
                [0, capture.width - 1].allSatisfy({ column in
                    terminal.getCharacter(for: top[column]) == "─" && top[column].attribute == bottom[0].attribute
                }) else { return false }
            let value = text(row - 1)
            let leading = value.prefix(while: { $0 == "─" }).count
            let trailing = value.reversed().prefix(while: { $0 == "─" }).count
            let title = value.dropFirst(leading).dropLast(trailing)
            return title.first == " " && title.last == " " && title.contains(where: { !$0.isWhitespace })
        }
        let row: Int
        if forNavigation, composer.enclosedByRules {
            row = (max(0, capture.cursorY - 16)...capture.cursorY).reversed().first { index in
                let value = text(index)
                return (value == composer.prompt.trimmingCharacters(in: .whitespaces) || value.hasPrefix(composer.prompt))
                    && (index..<capture.cursorY).allSatisfy { !isBottomRule($0, topRow: nil) }
                    && navigationBottom != nil
                    && (isRule(index - 1) || isTitledTopRule(before: index, bottomRow: navigationBottom))
            } ?? capture.cursorY
        } else {
            row = capture.cursorY
        }
        let line = text(row)
        if !capture.cursorVisible {
            // Claude draws its caret as an inverse blank instead of showing
            // the terminal cursor. A hidden cursor alone is not readiness.
            guard
                composer.drawsInverseCursor, let cells = terminal.getLine(row: capture.cursorY),
                capture.cursorX < capture.width,
                terminal.getCharacter(for: cells[capture.cursorX]) == " ",
                cells[capture.cursorX].attribute.style.contains(.inverse) else {
                return .init(readiness: .unavailable, issue: "The Agent's input cursor is not visible. Check its tab for startup or an open dialog.")
            }
        }
        let promptColumn = forNavigation ? (composer.allowsLeadingWhitespace ? line.prefix(while: { $0 == " " }).count : 0) + composer.prompt.count : capture.cursorX
        if forNavigation, row == capture.cursorY, capture.cursorX < promptColumn {
            return .init(readiness: .unavailable, issue: "The cursor is outside the Agent input.")
        }
        let prefix = String(line.prefix(promptColumn)).padding(toLength: promptColumn, withPad: " ", startingAt: 0)
        let matchesInset = composer.allowsLeadingWhitespace && prefix.hasSuffix(composer.prompt)
            && prefix.dropLast(composer.prompt.count).allSatisfy { $0 == " " }
        guard matchesInset || (!composer.allowsLeadingWhitespace && (line == composer.prompt.trimmingCharacters(in: .whitespaces) || line.hasPrefix(composer.prompt))) else {
            return .init(readiness: .unavailable, issue: "The Agent's input prompt was not recognized. Open its tab to finish login, setup or any open dialog.")
        }
        for index in max(0, row - 8)..<row {
            if composer.pendingInputHints.contains(where: { text(index).contains($0) }) {
                return .init(readiness: .awaitingHuman, issue: nil)
            }
        }
        if composer.enclosedByRules {
            let bottomRow = forNavigation ? navigationBottom : row + 1
            let topIsPlainRule = isRule(row - 1)
            let hasBottomRule = bottomRow.map { isBottomRule($0, topRow: topIsPlainRule ? row - 1 : nil) } == true
            guard hasBottomRule, topIsPlainRule || isTitledTopRule(before: row, bottomRow: bottomRow) else {
                if !forNavigation, requireIdleFooter {
                    let multilineBottom = ((row + 1)..<capture.height).first {
                        isBottomRule($0, topRow: topIsPlainRule ? row - 1 : nil)
                    }
                    if let multilineBottom {
                        if Self.hasBusyBelow(row: multilineBottom, height: capture.height, text: text, composer: composer) {
                            return .init(readiness: .busy, issue: nil)
                        }
                    } else if !topIsPlainRule, hasBusyBelowFooter(capture, composer: composer) {
                        return .init(readiness: .busy, issue: nil)
                    }
                }
                return .init(readiness: forNavigation ? .unavailable : .draft, issue: nil)
            }
        }
        if requireIdleFooter, !forNavigation, hasBusyBelowFooter(capture, composer: composer) {
            return .init(readiness: .busy, issue: nil)
        }
        if composer.usesMediaSummary, Self.attachedMediaState(above: row, text: text) != .none {
            return .init(readiness: .draft, issue: nil)
        }
        if composer.enclosedByLeftBorder {
            // OpenCode's textarea has padding above/below it, followed by an
            // Agent/model footer. The caret may be on any line of the draft.
            let inset = String(prefix.dropLast(composer.prompt.count))
            let border = inset + composer.prompt.trimmingCharacters(in: .whitespaces)
            var first = row, last = row
            while first > 0, text(first - 1).hasPrefix(border) {
                first -= 1
            }
            while last + 1 < capture.height, text(last + 1).hasPrefix(border) {
                last += 1
            }
            guard
                first > 0, last >= first + 3, last + 1 < capture.height,
                (first + 1..<(last - 1)).contains(row),
                text(first).dropFirst(border.count).trimmingCharacters(in: .whitespaces).isEmpty,
                text(last - 1).dropFirst(border.count).trimmingCharacters(in: .whitespaces).isEmpty,
                text(last).contains(" · "),
                text(last + 1).hasPrefix(inset + "╹"),
                text(last + 1).dropFirst(inset.count + 1).allSatisfy({ $0 == "▀" }) else {
                return .init(readiness: .unavailable, issue: "The full Agent input area could not be verified. Open its tab and try again.")
            }
            // A native empty textarea has one row. Extra rows also preserve
            // long drafts whose text has scrolled above the visible input.
            if last - first != 3 {
                return .init(readiness: .draft, issue: nil)
            }
        }
        if forNavigation, capture.cursorY > row {
            return .init(readiness: .draft, issue: nil)
        }
        let body = String(line.dropFirst(promptColumn)).trimmingCharacters(in: .whitespaces)
        if let placeholder = composer.placeholderPrefix, !body.isEmpty {
            guard body.hasPrefix(placeholder), let color = composer.placeholderForeground, let cells = terminal.getLine(row: row) else { return .init(readiness: .draft, issue: nil) }
            for column in capture.cursorX..<capture.width {
                let character = terminal.getCharacter(for: cells[column])
                guard character != "\0", character != " " else { continue }
                let foreground = cells[column].attribute.fg
                guard foreground == .ansi256(code: color) || (color == 8 && foreground == .trueColor(red: 128, green: 128, blue: 128)) else { return .init(readiness: .draft, issue: nil) }
            }
            return .init(readiness: .ready, issue: nil)
        }
        if composer.allowsAnyDimPlaceholder {
            guard !body.isEmpty, let cells = terminal.getLine(row: row) else { return .init(readiness: .draft, issue: nil) }
            // Traex rotates its suggestions. Only dim text is a placeholder;
            // a typed draft at Home must never become automatic input authority.
            for column in capture.cursorX..<capture.width {
                let character = terminal.getCharacter(for: cells[column])
                if character != "\0", character != " ", !cells[column].attribute.style.contains(.dim) {
                    return .init(readiness: .draft, issue: nil)
                }
            }
            return .init(readiness: .ready, issue: nil)
        }
        if let placeholder = composer.dimPlaceholder {
            guard body == placeholder, let cells = terminal.getLine(row: row) else { return .init(readiness: .draft, issue: nil) }
            for column in capture.cursorX..<(capture.cursorX + placeholder.count) {
                guard column < capture.width, cells[column].attribute.style.contains(.dim) else { return .init(readiness: .draft, issue: nil) }
            }
            switch Self.startupScreenState(composer: composer, before: row, height: capture.height, text: text, isRule: isRule) {
            case .busy:
                return .init(readiness: .unavailable, issue: "The Agent is still starting up. Wait for startup to finish and try again.")
            case .splashSkeleton:
                return .init(readiness: .ready, issue: nil, isStartupSplashSkeleton: true)
            case .normal:
                return .init(readiness: .ready, issue: nil)
            }
        }
        if !composer.coloredPlaceholders.isEmpty, !body.isEmpty {
            return .init(
                readiness: Self.matchesColoredPlaceholder(
                    body: body,
                    capture: capture,
                    terminal: terminal,
                    row: row,
                    composer: composer
                ) ? .ready : .draft,
                issue: nil
            )
        }
        return .init(readiness: body.isEmpty ? .ready : .draft, issue: nil)
    }

    private static func withRenderedTerminal<T>(
        _ capture: AgentWorkflowTerminalCapture,
        _ body: (Terminal) -> T
    ) -> T? {
        guard
            capture.width >= 20, capture.width <= 4_096,
            capture.height > 0, capture.height <= 512 else { return nil }
        let rows = capture.ansi.components(separatedBy: "\n")
        guard rows.count >= capture.height else { return nil }
        let delegate = Delegate()
        defer { withExtendedLifetime(delegate) { } }
        let terminal = Terminal(delegate: delegate, options: .init(cols: capture.width, rows: capture.height))
        for row in 0..<capture.height {
            terminal.feed(text: "\u{1b}[\(row + 1);1H\(rows[row])")
        }
        return body(terminal)
    }

    private static func rowText(_ terminal: Terminal, row: Int) -> String {
        terminal.getLine(row: row)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true, characterProvider: {
            let character = terminal.getCharacter(for: $0)
            return character == "\0" || character == "\u{a0}" ? " " : character
        }) ?? ""
    }

    private static func matchesColoredPlaceholder(
        body: String,
        capture: AgentWorkflowTerminalCapture,
        terminal: Terminal,
        row: Int,
        composer: AgentWorkflowComposer
    ) -> Bool {
        guard !composer.coloredPlaceholders.isEmpty, !body.isEmpty else { return false }
        let matchesPlaceholder = composer.coloredPlaceholders.contains { candidate in
            if body == candidate {
                return true
            }
            guard body.hasSuffix("..."), capture.cursorX + body.count >= capture.width - 2 else { return false }
            let prefix = body.dropLast(3)
            return prefix.count >= 8 && candidate.hasPrefix(prefix)
        }
        guard matchesPlaceholder, let cells = terminal.getLine(row: row) else { return false }
        var placeholderColor: Attribute.Color?
        for column in capture.cursorX..<capture.width {
            let character = terminal.getCharacter(for: cells[column])
            guard character != "\0", character != " " else { continue }
            let foreground = cells[column].attribute.fg
            guard foreground != .defaultColor else { return false }
            if let placeholderColor {
                guard foreground == placeholderColor else { return false }
            } else {
                placeholderColor = foreground
            }
        }
        return placeholderColor != nil
    }

    private enum AttachedMediaState: Equatable {
        case none
        case counted(Int)
        case uncounted
    }

    private static func isTruncatedMediaLabel(_ suffix: Substring, fullLabel: String) -> Bool {
        let trimmed = suffix.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 5, trimmed.count < fullLabel.count else { return false }
        return fullLabel.hasPrefix(trimmed)
    }

    private static func isExpandedCollapseFooter(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 15, trimmed.count <= 20 else { return false }
        return "(ctrl+o to collapse)".hasPrefix(trimmed)
    }

    private static func attachedMediaState(above row: Int, text: (Int) -> String) -> AttachedMediaState {
        guard row >= 2 else { return .none }
        for index in (row - 2)..<row {
            let line = text(index)
            if
                let match = line.firstMatch(of: /^\s*(?:▸\s+)?📎\u{fe0f}?\s+([1-9][0-9]*)\s+media attached\b/),
                let count = Int(match.1) {
                return .counted(count)
            }
            if
                let match = line.firstMatch(of: /^\s*(?:▸\s+)?📎\u{fe0f}?\s+[1-9][0-9]*\s+(\S.*)$/),
                isTruncatedMediaLabel(match.1, fullLabel: "media attached") {
                return .uncounted
            }
        }
        guard let footerIndex = ((row - 2)..<row).reversed().first(where: {
            isExpandedCollapseFooter(text($0))
        }) else { return .none }
        if footerIndex == 0 {
            return .uncounted
        }
        var sawAttachmentItem = false
        var reachedViewportTop = true
        for index in stride(from: footerIndex - 1, through: 0, by: -1) {
            let line = text(index)
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                reachedViewportTop = false
                break
            }
            if
                let match = line.firstMatch(of: /^\s*▾\s+📎\u{fe0f}?\s+([1-9][0-9]*)\s+Media\(s\) attached\b/),
                let count = Int(match.1) {
                return .counted(count)
            }
            if
                let match = line.firstMatch(of: /^\s*▾\s+📎\u{fe0f}?\s+[1-9][0-9]*\s+(\S.*)$/),
                isTruncatedMediaLabel(match.1, fullLabel: "Media(s) attached") {
                return .uncounted
            }
            if line.firstMatch(of: /^\s*[1-9][0-9]*\.\s+/) != nil {
                sawAttachmentItem = true
            }
        }
        return reachedViewportTop && sawAttachmentItem ? .uncounted : .none
    }

    private enum StartupScreenState {
        case normal
        case busy
        case splashSkeleton
    }

    private static func isBrailleSplashArt(_ trimmed: String) -> Bool {
        var hasBraille = false
        for scalar in trimmed.unicodeScalars {
            if (0x2800...0x28FF).contains(scalar.value) {
                hasBraille = true
            } else if scalar != " " {
                return false
            }
        }
        return hasBraille
    }

    private static func startupScreenState(
        composer: AgentWorkflowComposer,
        before row: Int,
        height: Int,
        text: (Int) -> String,
        isRule: (Int) -> Bool
    ) -> StartupScreenState {
        guard
            let bannerPrefix = composer.startupBannerPrefix,
            !bannerPrefix.isEmpty,
            row > 1 else { return .normal }
        guard
            let bannerRow = (0..<(row - 1)).first(where: {
                text($0).trimmingCharacters(in: .whitespaces).hasPrefix(bannerPrefix)
            }) else { return .normal }
        // Only match the initial splash screen; non-empty content above the banner
        // means the session has already scrolled into real conversation output.
        guard (0..<bannerRow).allSatisfy({ text($0).trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return .normal
        }
        let statusLine = text(bannerRow + 1).trimmingCharacters(in: .whitespaces)
        if let busyHeader = composer.startupHeaderBusyLine, statusLine == busyHeader {
            return .busy
        }
        let busyBodySet = Set(composer.startupBodyBusyLines)
        var sawBusyBody = false
        var sawTopRule = false
        for index in (bannerRow + 2)..<row {
            let trimmed = text(index).trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                continue
            }
            if busyBodySet.contains(trimmed) {
                sawBusyBody = true
            } else if index == row - 1, isRule(index) {
                sawTopRule = true
            } else if Self.isBrailleSplashArt(trimmed) {
                continue
            } else {
                return .normal
            }
        }
        if sawBusyBody {
            return .busy
        }
        // Codex 0.180+ draws a framed pre-bootstrap splash (`────` above/below the
        // composer with only `? for shortcuts` underneath) before `thread/start`
        // finishes and inserts the model/workspace or `← for agents` footer.
        if sawTopRule, isRule(row + 1) {
            let footerLines = ((row + 2)..<height)
                .map { text($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if footerLines.isEmpty || footerLines == ["? for shortcuts"] {
                return .busy
            }
        }
        return .splashSkeleton
    }
}
