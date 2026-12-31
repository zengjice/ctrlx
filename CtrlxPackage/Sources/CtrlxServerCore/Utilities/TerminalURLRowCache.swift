#if os(macOS)
    import CtrlxCore
    import SwiftTerm

    /// Caches URL detection for the visible terminal rows. Buffer lines mutate
    /// in place, so identity alone is insufficient; generation detects edits.
    package struct TerminalURLRowCache {
        package struct Entry {
            package let line: BufferLine
            package let generation: UInt64
            package let absoluteRow: Int
            package let cols: Int
            package let urls: [TerminalURLDetector.DetectedURL]
        }

        package private(set) var entries: [Int: Entry] = [:]

        package init() { }

        package var count: Int { entries.count }

        package mutating func urls(
            forViewportRow row: Int,
            absoluteRow: Int,
            line: BufferLine,
            cols: Int,
            detect: () -> [TerminalURLDetector.DetectedURL]
        ) -> [TerminalURLDetector.DetectedURL] {
            if
                let entry = entries[row],
                entry.line === line,
                entry.generation == line.generation,
                entry.absoluteRow == absoluteRow,
                entry.cols == cols {
                return entry.urls
            }

            let urls = detect()
            entries[row] = Entry(
                line: line,
                generation: line.generation,
                absoluteRow: absoluteRow,
                cols: cols,
                urls: urls
            )
            return urls
        }

        package mutating func retainViewportRows(in range: Range<Int>) {
            entries = entries.filter { range.contains($0.key) }
        }
    }
#endif
