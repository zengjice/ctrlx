import CtrlxNetworking
import Foundation

public struct TerminalFileLink: Sendable, Equatable {
    public struct Span: Sendable, Equatable {
        public let row: Int
        public let columns: Range<Int>
    }

    public let path: String
    public let spans: [Span]

    public func contains(column: Int, row: Int) -> Bool {
        spans.contains { $0.row == row && $0.columns.contains(column) }
    }
}

/// Pure, bounded recognition. Filesystem validation happens only after activation.
public enum TerminalFileLinkDetector {
    public struct Cell: Sendable {
        public let character: Character
        public let column: Int
        public let width: Int
        public let underlined: Bool
        public init(_ character: Character, column: Int, width: Int = 1, underlined: Bool = false) {
            self.character = character
            self.column = column
            self.width = width
            self.underlined = underlined
        }
    }

    public struct Row: Sendable {
        public let number: Int
        public let cells: [Cell]
        public let wrapped: Bool
        public init(number: Int, cells: [Cell], wrapped: Bool = false) {
            self.number = number
            self.cells = cells
            self.wrapped = wrapped
        }
    }

    private struct Unit {
        let character: Character
        let row: Int
        let columns: Range<Int>
        let underlined: Bool

        var isLinkSeparator: Bool {
            character.isWhitespace || ",;()，。；、！？（）".contains(character)
        }

        /// A double-width character wraps even when one cell remains.
        func requiresWrap(for nextWidth: Int, at margin: Int) -> Bool {
            let remaining = margin - columns.upperBound
            return remaining >= 0 && remaining < nextWidth
        }
    }

    public static func links(rows: [Row], columns: Int) -> [TerminalFileLink] {
        guard columns > 0, columns <= 1_024 else { return [] }
        var result: [TerminalFileLink] = []
        var pending: [Row] = []
        var tableColumns: [Range<Int>]?
        func flush() {
            if let tableColumns {
                for range in tableColumns {
                    result += scan(rows: pending.map { row in
                        .init(number: row.number, cells: row.cells.filter { range.contains($0.column) })
                    })
                }
            } else {
                result += scan(rows: pending, columns: columns)
            }
            pending.removeAll(keepingCapacity: true)
        }
        for row in rows.prefix(256) {
            if let ranges = dividerColumns(row, columns: columns) {
                flush()
                tableColumns = ranges
                continue
            }
            if let ranges = tableColumns {
                let content = row.cells.filter { $0.width > 0 && !$0.character.isWhitespace }
                let fits = !row.wrapped && !content.isEmpty && content.allSatisfy { cell in
                    ranges.contains { $0.contains(cell.column) && cell.column + cell.width <= $0.upperBound }
                }
                if !fits {
                    flush()
                    tableColumns = nil
                }
            }
            pending.append(row)
        }
        flush()
        return result.sorted {
            ($0.spans[0].row, $0.spans[0].columns.lowerBound) < ($1.spans[0].row, $1.spans[0].columns.lowerBound)
        }
    }

    /// Codex renders borderless tables with separated horizontal rules. Only
    /// those explicit column bounds permit joining fragments past adjacent text.
    private static func dividerColumns(_ row: Row, columns: Int) -> [Range<Int>]? {
        guard !row.wrapped else { return nil }
        var ranges: [Range<Int>] = []
        for cell in row.cells where cell.width > 0 && !cell.character.isWhitespace {
            guard
                cell.width == 1, cell.column >= 0, cell.column < columns,
                cell.character == "─" || cell.character == "━" || cell.character == "-" else { return nil }
            if let last = ranges.last, last.upperBound == cell.column {
                ranges[ranges.count - 1] = last.lowerBound..<(cell.column + 1)
            } else {
                ranges.append(cell.column..<(cell.column + 1))
            }
        }
        guard ranges.count >= 2, ranges.allSatisfy({ $0.count >= 3 }) else { return nil }
        return ranges
    }

    private static let webPrefixes = [Array("https://"), Array("http://"), Array("ftp://")]

    private static func startsWebURL(_ units: [Unit], at index: Int) -> Bool {
        guard units[index].character == "h" || units[index].character == "f" else { return false }
        return webPrefixes.contains { units[index...].starts(with: $0, by: { $0.character == $1 }) }
    }

    private static func scan(rows: [Row], columns: Int? = nil) -> [TerminalFileLink] {
        var units: [Unit] = []
        for (index, row) in rows.enumerated() {
            if !units.isEmpty, !row.wrapped {
                units.append(.init(character: "\n", row: row.number, columns: 0..<0, underlined: false))
            }
            // SwiftTerm already removed unused cells at soft wraps. Keep actual
            // separators on either side of the margin, including after a resize.
            let wrappedAtMargin = if row.wrapped, let columns, let previous = units.last, let first = row.cells.first {
                previous.requiresWrap(for: first.width, at: columns)
            } else {
                false
            }
            let wrapsToNext = index + 1 < rows.count && rows[index + 1].wrapped
            let cells = row.cells.drop(while: { !wrappedAtMargin && !$0.underlined && $0.character.isWhitespace })
            let end = cells.lastIndex(where: { wrapsToNext || $0.underlined || !$0.character.isWhitespace })
            guard let end else { continue }
            for cell in cells[...end] where cell.width > 0 {
                units.append(.init(
                    character: cell.character,
                    row: row.number,
                    columns: cell.column..<(cell.column + cell.width),
                    underlined: cell.underlined
                ))
            }
        }
        var result: [TerminalFileLink] = []
        var index = 0
        while index < units.count {
            // A web URL owns its entire token, including parentheses and embedded URIs.
            if startsWebURL(units, at: index) {
                while index < units.count, !units[index].character.isWhitespace {
                    index += 1
                }
                continue
            }
            if
                units[index].underlined, units[index].character == "r", let columns,
                let target = underlinedTarget(in: units, at: index, columns: columns) {
                result.append(link(path: target.path, units: units[index..<target.end]))
                index = target.end
                continue
            }
            let parenthesized = units[index].character == "("
            guard units[index].character == "<" || parenthesized else {
                index += 1
                continue
            }
            let prefix = parenthesized ? "(repo:" : RepositoryFileLink.prefix
            let closing: Character = parenthesized ? ")" : ">"
            var length = 0
            var marker = ""
            var cursor = index
            var matched = false
            while cursor < units.count, length < RepositoryFileLink.maximumLength {
                let unit = units[cursor]
                if unit.character == "\n" {
                    // Only layout breaks may disappear; literal filename spaces must be encoded.
                    if cursor > index, units[cursor - 1].character == "\n" {
                        break
                    }
                    cursor += 1
                    continue
                }
                // Let agy's separate underline delimit the target, not the surrounding prose.
                if parenthesized, length == 1, columns != nil, !units[index].underlined, unit.underlined {
                    break
                }
                guard !unit.character.isWhitespace else { break }
                marker.append(unit.character)
                length += 1
                cursor += 1
                if length <= prefix.count, !prefix.hasPrefix(marker) {
                    break
                }
                if unit.character == closing {
                    let path = parenthesized
                        ? RepositoryFileLink.path(linkTarget: String(marker.dropFirst().dropLast()))
                        : RepositoryFileLink.path(marker)
                    if let path {
                        result.append(link(path: path, units: units[index..<cursor]))
                        matched = true
                    }
                    break
                }
            }
            index = matched ? cursor : index + 1
        }
        return result
    }

    /// agy renders Markdown autolinks as an SGR underline without OSC 8 or brackets.
    /// Only the complete styled run can supply the missing delimiters.
    private static func underlinedTarget(in units: [Unit], at start: Int, columns: Int) -> (path: String, end: Int)? {
        if start > 0 {
            let preceding = units[start - 1]
            guard !preceding.underlined, preceding.isLinkSeparator || ":：".contains(preceding.character) else { return nil }
        }
        var end = start
        var target = ""
        while end < units.count {
            guard end - start < RepositoryFileLink.maximumLength else { return nil }
            let unit = units[end]
            if unit.character == "\n" {
                // agy hard-wraps at a three-cell right margin with two cells of indent.
                let next = end + 1
                guard
                    next < units.count, units[next].underlined, units[next].columns.lowerBound == 2,
                    units[next].row == units[end - 1].row + 1,
                    !startsWebURL(units, at: next),
                    !units[next...].starts(with: "repo:", by: { $0.character == $1 }) else { break }
                // After a resize, old hard breaks can remain. Never open a prefix.
                guard units[end - 1].requiresWrap(for: units[next].columns.count, at: columns - 3) else { return nil }
            } else {
                guard unit.underlined else { break }
                target.append(unit.character)
            }
            end += 1
        }
        if end == units.count {
            // A bounded viewport can stop in the middle of a hard-wrapped path.
            guard units[end - 1].columns.upperBound < columns - 4 else { return nil }
        } else {
            let following = units[end]
            // A sentence can end here, but a partial extension, query or ellipsis cannot.
            let sentenceEnd = ".!?".contains(following.character)
                && (end + 1 == units.count || units[end + 1].character.isWhitespace)
            guard !following.underlined, following.isLinkSeparator || sentenceEnd else { return nil }
        }
        if start > 0, units[start - 1].character == "(", !closesParenthesis(in: units, from: end, columns: columns) {
            return nil
        }
        guard
            !target.contains("…"), !target.hasSuffix("..."),
            let path = RepositoryFileLink.path(linkTarget: target) else { return nil }
        return (path, end)
    }

    /// A literal "(repo:" still needs a closing delimiter, possibly after wrapped prose.
    private static func closesParenthesis(in units: [Unit], from end: Int, columns: Int) -> Bool {
        for index in end..<units.count {
            let unit = units[index]
            switch unit.character {
            case ")": return !unit.underlined
            case "(": return false
            case "\n":
                // Agy drops the space before a word that did not fit at the right margin.
                let next = index + 1
                guard
                    next < units.count, units[next].columns.lowerBound == 2,
                    let last = units[next...].prefix(while: { !$0.character.isWhitespace }).last else { return false }
                let wordWidth = last.columns.upperBound - units[next].columns.lowerBound
                guard units[index - 1].requiresWrap(for: wordWidth + 1, at: columns - 3) else { return false }
            default: continue
            }
        }
        return false
    }

    private static func link(path: String, units: ArraySlice<Unit>) -> TerminalFileLink {
        var spans: [TerminalFileLink.Span] = []
        for item in units where item.character != "\n" {
            if let last = spans.last, last.row == item.row, last.columns.upperBound == item.columns.lowerBound {
                spans[spans.count - 1] = .init(row: last.row, columns: last.columns.lowerBound..<item.columns.upperBound)
            } else {
                spans.append(.init(row: item.row, columns: item.columns))
            }
        }
        return .init(path: path, spans: spans)
    }
}

#if canImport(SwiftTerm)
    import SwiftTerm

    public extension TerminalFileLinkDetector {
        /// Rows/spans use buffer-relative UI coordinates; payload lookups use SwiftTerm's invariant rows.
        @MainActor
        static func links(terminal: Terminal, rows: Range<Int>, cellPayload: (Int, Int) -> String?) -> [TerminalFileLink] {
            let trimmed = terminal.buffer.totalLinesTrimmed
            func bufferLine(at row: Int) -> BufferLine? {
                terminal.getScrollInvariantLine(row: row + trimmed)
            }
            func payloadAt(_ column: Int, row: Int) -> String? {
                (bufferLine(at: row)?[column].getPayload() as? String) ?? cellPayload(column, row + trimmed)
            }
            // SwiftTerm does not expose the live buffer origin. Locate its end only
            // if it is near these rows; history-only scans cannot contain live input.
            var lower = max(0, rows.lowerBound)
            var upper = max(lower, rows.upperBound) + terminal.rows
            let liveEndNearby = bufferLine(at: upper) == nil
            while liveEndNearby, lower < upper {
                let middle = lower + (upper - lower) / 2
                if bufferLine(at: middle) == nil {
                    upper = middle
                } else {
                    lower = middle + 1
                }
            }
            let cursorRow = liveEndNearby ? max(0, lower - terminal.rows) + terminal.buffer.y : -1
            var inputStart = cursorRow
            var inputEnd = cursorRow
            while
                inputStart > 0, cursorRow - inputStart < 16,
                bufferLine(at: inputStart)?.isWrapped == true {
                inputStart -= 1
            }
            while
                liveEndNearby, inputEnd - cursorRow < 16,
                bufferLine(at: inputEnd + 1)?.isWrapped == true {
                inputEnd += 1
            }
            // Codex redraws its multiline composer with hard line breaks on a
            // distinct background. Keep those rows available for cursor editing.
            if liveEndNearby, terminal.mouseMode != .off, let cursorLine = bufferLine(at: cursorRow) {
                let background = cursorLine[min(max(0, terminal.buffer.x), terminal.cols - 1)].attribute.bg
                if background != .defaultColor, background != .defaultInvertedColor {
                    func isComposerRow(_ row: Int) -> Bool {
                        guard let line = bufferLine(at: row) else { return false }
                        return (min(2, terminal.cols)..<terminal.cols).allSatisfy {
                            line[$0].attribute.bg == background && !line[$0].attribute.style.contains(.inverse)
                        }
                    }
                    while inputStart > 0, cursorRow - inputStart < 16, isComposerRow(inputStart - 1) {
                        inputStart -= 1
                    }
                    while inputEnd - cursorRow < 16, isComposerRow(inputEnd + 1) {
                        inputEnd += 1
                    }
                }
            }
            let excluded = liveEndNearby ? inputStart...inputEnd : -1 ... -1
            var inputRows: [Row] = []
            var payloadLinks: [TerminalFileLink] = []
            for row in rows.prefix(256) {
                guard let line = bufferLine(at: row) else { continue }
                var cells: [Cell] = []
                var col = 0
                while col < terminal.cols {
                    let data = line[col]
                    if let payload = payloadAt(col, row: row), payload.contains(";") {
                        let start = col
                        while col < terminal.cols, payloadAt(col, row: row) == payload {
                            col += 1
                        }
                        if
                            let separator = payload.firstIndex(of: ";"),
                            let path = RepositoryFileLink.path(linkTarget: String(payload[payload.index(after: separator)...])) {
                            // SwiftTerm/tmux can extend a payload onto empty trailing cells.
                            var end = start
                            for column in start..<col where line[column].width > 0 {
                                let character = terminal.getCharacter(for: line[column])
                                if character != "\0", !character.isWhitespace {
                                    end = min(col, column + Int(line[column].width))
                                }
                            }
                            if end > start {
                                payloadLinks.append(.init(path: path, spans: [.init(row: row, columns: start..<end)]))
                            }
                        }
                        cells.append(.init(" ", column: start, width: col - start))
                        continue
                    }
                    if data.width > 0 {
                        let character = terminal.getCharacter(for: data)
                        cells.append(.init(
                            character == "\0" ? " " : character,
                            column: col,
                            width: Int(data.width),
                            underlined: data.attribute.style.contains(.underline)
                        ))
                    } else if data.getCharacter() == "\0", col == 0 || line[col - 1].width < 2 {
                        cells.append(.init(" ", column: col))
                    }
                    col += 1
                }
                // Preserve full-width soft wraps; hard breaks trim unused terminal cells.
                if bufferLine(at: row + 1)?.isWrapped != true {
                    while cells.last?.character.isWhitespace == true {
                        cells.removeLast()
                    }
                } else {
                    // A wide character can wrap with one unused cell left on the preceding row.
                    while let last = cells.last, last.character.isWhitespace, line[last.column].getCharacter() == "\0" {
                        cells.removeLast()
                    }
                }
                inputRows.append(.init(number: row, cells: cells, wrapped: line.isWrapped))
            }
            if let last = inputRows.last, bufferLine(at: last.number + 1)?.isWrapped == true {
                while inputRows.last?.wrapped == true {
                    inputRows.removeLast()
                }
                if !inputRows.isEmpty {
                    inputRows.removeLast()
                }
            }
            return (links(rows: inputRows, columns: terminal.cols) + payloadLinks).filter { link in
                !link.spans.contains { excluded.contains($0.row) }
            }.sorted {
                ($0.spans[0].row, $0.spans[0].columns.lowerBound) < ($1.spans[0].row, $1.spans[0].columns.lowerBound)
            }
        }
    }
#endif
