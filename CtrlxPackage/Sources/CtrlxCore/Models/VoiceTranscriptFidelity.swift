import Foundation

/// Conservative checks, not a semantic judge. Uncertain corrections keep the source.
package enum VoiceTranscriptFidelity {
    private static let intentPattern = try! NSRegularExpression(
        pattern: #"不要|不得|不能|不必|不用|无需|无须|禁止|没有|沒有|还没|還沒|尚未|没|沒|未|除非|否则|只有|只要|如果|仅仅|仅|只|不|\b(?i:not|never|no|only|unless|if|without|[a-z]+n['’]t|cannot)\b"#
    )
    private static let restrictedActionPattern = try! NSRegularExpression(
        pattern: #"(?:不要|不得|不能|禁止|只|仅)(?:自动)?(?:提交|发布|推送|删除|发送|部署|检查|修改|安装)|[没沒]\s*(?:工作[区區]|分支)"#
    )
    private static let splitIntentPattern = compileRegex(
        #"(?:不[\s，。！？,!?；;、]+(?:要|得|能|必|用)|无[\s，。！？,!?；;、]+(?:需|须)|禁[\s，。！？,!?；;、]+止|没[\s，。！？,!?；;、]+有|沒[\s，。！？,!?；;、]+有|还[\s，。！？,!?；;、]+没|還[\s，。！？,!?；;、]+沒|尚[\s，。！？,!?；;、]+未|除[\s，。！？,!?；;、]+非|否[\s，。！？,!?；;、]+则|只[\s，。！？,!?；;、]+(?:有|要)|如[\s，。！？,!?；;、]+果|仅[\s，。！？,!?；;、]+仅)"#
    )

    private static func compileRegex(_ pattern: String) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern)
        } catch {
            preconditionFailure("Invalid regular expression pattern: \(error)")
        }
    }

    /// Removes stray punctuation splitting a two-character Chinese intent marker
    /// only when an independent recognition draft aligns 1-to-1 to that exact
    /// utterance position (via normalized character diff), keeps both characters
    /// strictly contiguous with matching immediate neighbors/boundaries, and shows
    /// a net increase in contiguous matches for that local context.
    package static func repairCorroboratedIntentPunctuation(
        _ source: String,
        corroboratedBy drafts: [String]
    ) -> String {
        guard !source.isEmpty else { return source }
        let fullRange = NSRange(source.startIndex..., in: source)
        guard splitIntentPattern.firstMatch(in: source, range: fullRange) != nil else { return source }
        let otherDrafts = drafts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != source }
        guard !otherDrafts.isEmpty else { return source }

        let draftData = otherDrafts.map { draft in
            (text: draft, entries: normalizedEntries(in: draft))
        }

        var current = source
        var searchStart = current.startIndex
        while searchStart < current.endIndex {
            let searchRange = NSRange(searchStart..<current.endIndex, in: current)
            guard
                let match = splitIntentPattern.firstMatch(in: current, range: searchRange),
                let range = Range(match.range, in: current) else { break }
            let matched = current[range]
            guard let first = matched.first, let last = matched.last else {
                searchStart = current.index(after: range.lowerBound)
                continue
            }
            let marker = String([first, last])
            let currentEntries = normalizedEntries(in: current)
            let lastIndex = current.index(before: range.upperBound)
            guard
                let firstPos = currentEntries.firstIndex(where: { $0.index == range.lowerBound }),
                let lastPos = currentEntries.firstIndex(where: { $0.index == lastIndex }),
                lastPos == firstPos + 1 else {
                searchStart = current.index(after: range.lowerBound)
                continue
            }

            let localLeft = clauseBoundedNeighbors(in: current, before: range.lowerBound, limit: 2)
            let localRight = clauseBoundedNeighbors(in: current, after: range.upperBound, limit: 2)
            let splitClause = splitClauseText(in: current, containing: range)
            let sourceMarkerStats = localAnchorStats(
                in: current,
                entries: currentEntries,
                left: [],
                marker: (first, last),
                right: [],
                requireStartBoundary: false,
                requireEndBoundary: false
            )
            let sourceStats = localAnchorStats(
                in: current,
                entries: currentEntries,
                left: localLeft,
                marker: (first, last),
                right: localRight,
                requireStartBoundary: firstPos == 0,
                requireEndBoundary: lastPos == currentEntries.count - 1
            )
            let isCorroborated = draftData.contains { draft in
                corroboratesSplitAtPosition(
                    source: current,
                    splitClause: splitClause,
                    firstPos: firstPos,
                    lastPos: lastPos,
                    marker: (first, last),
                    localLeft: localLeft,
                    localRight: localRight,
                    sourceMarkerStats: sourceMarkerStats,
                    sourceStats: sourceStats,
                    sourceEntries: currentEntries,
                    draft: draft.text,
                    draftEntries: draft.entries
                )
            }
            if isCorroborated {
                let candidate = current.replacingCharacters(in: range, with: marker)
                if VoiceTranscriptCorrectionPolicy.preservesLiterals(candidate, from: current) {
                    let prefixLength = current.distance(from: current.startIndex, to: range.lowerBound)
                    current = candidate
                    searchStart = current.index(current.startIndex, offsetBy: prefixLength + marker.count)
                    continue
                }
            }
            searchStart = current.index(after: range.lowerBound)
        }
        return current
    }

    private static let clausePunctuation: Set<Character> = ["，", "。", "！", "？", ",", "!", "?", "；", ";", "\n", "\r"]

    private static func isBoundaryPeriod(at index: String.Index, in text: String) -> Bool {
        guard text[index] == "." else { return false }
        guard index > text.startIndex else { return true }
        let next = text.index(after: index)
        guard next < text.endIndex else { return true }
        let prevChar = text[text.index(before: index)]
        let nextChar = text[next]
        let prevIsIdent = prevChar.isASCII && (prevChar.isLetter || prevChar.isNumber)
        let nextIsIdent = nextChar.isASCII && (nextChar.isLetter || nextChar.isNumber)
        return !(prevIsIdent && nextIsIdent)
    }

    private static func clauseBoundedNeighbors(
        in text: String,
        before index: String.Index,
        limit: Int
    ) -> [Character] {
        var chars: [Character] = []
        var cursor = index
        while cursor > text.startIndex, chars.count < limit {
            cursor = text.index(before: cursor)
            let ch = text[cursor]
            if clausePunctuation.contains(ch) || isBoundaryPeriod(at: cursor, in: text) {
                break
            }
            if ch.isLetter || ch.isNumber {
                chars.append(contentsOf: ch.lowercased())
            }
        }
        chars.reverse()
        return chars.count > limit ? Array(chars.suffix(limit)) : chars
    }

    private static func clauseBoundedNeighbors(
        in text: String,
        after index: String.Index,
        limit: Int
    ) -> [Character] {
        var chars: [Character] = []
        var cursor = index
        while cursor < text.endIndex, chars.count < limit {
            let ch = text[cursor]
            if clausePunctuation.contains(ch) || isBoundaryPeriod(at: cursor, in: text) {
                break
            }
            if ch.isLetter || ch.isNumber {
                chars.append(contentsOf: ch.lowercased())
            }
            cursor = text.index(after: cursor)
        }
        return chars.count > limit ? Array(chars.prefix(limit)) : chars
    }

    private static func splitClauseText(in text: String, containing range: Range<String.Index>) -> String {
        var start = range.lowerBound
        while start > text.startIndex {
            let prev = text.index(before: start)
            if clausePunctuation.contains(text[prev]) || isBoundaryPeriod(at: prev, in: text) {
                break
            }
            start = prev
        }
        var end = range.upperBound
        while end < text.endIndex {
            if clausePunctuation.contains(text[end]) || isBoundaryPeriod(at: end, in: text) {
                break
            }
            end = text.index(after: end)
        }
        return String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func occurrenceCount(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var cursor = haystack.startIndex
        while let found = haystack.range(of: needle, range: cursor..<haystack.endIndex) {
            count += 1
            cursor = haystack.index(after: found.lowerBound)
        }
        return count
    }

    private struct NormalizedEntry {
        package let char: Character
        package let index: String.Index
    }

    private struct LocalAnchorStats {
        package let total: Int
        package let contiguous: Int
        package var split: Int {
            total - contiguous
        }
    }

    private static func normalizedEntries(in text: String) -> [NormalizedEntry] {
        var entries: [NormalizedEntry] = []
        entries.reserveCapacity(text.count)
        for index in text.indices {
            let character = text[index]
            guard character.isLetter || character.isNumber else { continue }
            for lowered in character.lowercased() {
                entries.append(NormalizedEntry(char: lowered, index: index))
            }
        }
        return entries
    }

    private static func alignPositions(
        from sourceChars: [Character],
        to draftChars: [Character]
    ) -> [Int?] {
        let diff = draftChars.difference(from: sourceChars)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in diff {
            switch change {
            case let .remove(offset, _, _):
                removed.insert(offset)
            case let .insert(offset, _, _):
                inserted.insert(offset)
            }
        }

        var mapping: [Int?] = Array(repeating: nil, count: sourceChars.count)
        var draftCursor = 0
        for sourceIndex in 0..<sourceChars.count where !removed.contains(sourceIndex) {
            while draftCursor < draftChars.count, inserted.contains(draftCursor) {
                draftCursor += 1
            }
            guard draftCursor < draftChars.count else { break }
            mapping[sourceIndex] = draftCursor
            draftCursor += 1
        }
        return mapping
    }

    private static func localAnchorStats(
        in text: String,
        entries: [NormalizedEntry],
        left: [Character],
        marker: (Character, Character),
        right: [Character],
        requireStartBoundary: Bool,
        requireEndBoundary: Bool
    ) -> LocalAnchorStats {
        let pattern = left + [marker.0, marker.1] + right
        guard !pattern.isEmpty, entries.count >= pattern.count else {
            return LocalAnchorStats(total: 0, contiguous: 0)
        }
        var total = 0
        var contiguous = 0
        let lastStart = entries.count - pattern.count
        for start in 0...lastStart {
            var matched = true
            for offset in 0..<pattern.count where entries[start + offset].char != pattern[offset] {
                matched = false
                break
            }
            guard matched else { continue }
            let markerFirstPos = start + left.count
            let markerLastPos = markerFirstPos + 1
            if requireStartBoundary && markerFirstPos != 0 {
                // Count non-boundary copies too so duplicated phrases anywhere in the draft
                // (e.g. "不要删除新文件。不，要删除旧文件。") increase `total` and signal ambiguity.
                total += 1
                continue
            }
            if requireEndBoundary && markerLastPos != entries.count - 1 {
                total += 1
                continue
            }
            total += 1
            let firstIndex = entries[markerFirstPos].index
            let lastIndex = entries[markerLastPos].index
            if firstIndex < lastIndex, text.index(after: firstIndex) == lastIndex {
                contiguous += 1
            }
        }
        return LocalAnchorStats(total: total, contiguous: contiguous)
    }

    private static func corroboratesSplitAtPosition(
        source: String,
        splitClause: String,
        firstPos: Int,
        lastPos: Int,
        marker: (Character, Character),
        localLeft: [Character],
        localRight: [Character],
        sourceMarkerStats: LocalAnchorStats,
        sourceStats: LocalAnchorStats,
        sourceEntries: [NormalizedEntry],
        draft: String,
        draftEntries: [NormalizedEntry]
    ) -> Bool {
        // If the draft still preserves the split clause (or full source) verbatim as many
        // times as the source, it did not resolve this split (e.g. a shared prefix followed
        // by an inserted extra negation clause before the intact original split clause).
        let coreSource = source.trimmingCharacters(in: CharacterSet(charactersIn: "。！？.!?"))
        guard coreSource.isEmpty || !draft.contains(coreSource) else { return false }
        if !splitClause.isEmpty {
            let sourceClauseCount = occurrenceCount(of: splitClause, in: source)
            if occurrenceCount(of: splitClause, in: draft) >= sourceClauseCount {
                return false
            }
        }

        // Never let a severely truncated draft rewrite a much longer utterance.
        guard draftEntries.count * 4 >= sourceEntries.count * 3 else { return false }

        // Reject drafts that introduce extra copies of this intent marker anywhere
        // (e.g. prepending a new negation clause while keeping a lightly edited split clause).
        let draftMarkerStats = localAnchorStats(
            in: draft,
            entries: draftEntries,
            left: [],
            marker: marker,
            right: [],
            requireStartBoundary: false,
            requireEndBoundary: false
        )
        guard
            draftMarkerStats.total == sourceMarkerStats.total,
            draftMarkerStats.contiguous > sourceMarkerStats.contiguous,
            draftMarkerStats.split < sourceMarkerStats.split else { return false }

        // Reject ambiguous phrase duplication: the draft must have the exact same number of
        // clause-bounded anchor occurrences as the source, with strictly fewer split and
        // strictly more contiguous occurrences (proving a split was resolved, not duplicated).
        let draftStats = localAnchorStats(
            in: draft,
            entries: draftEntries,
            left: localLeft,
            marker: marker,
            right: localRight,
            requireStartBoundary: firstPos == 0,
            requireEndBoundary: lastPos == sourceEntries.count - 1
        )
        guard
            draftStats.total == sourceStats.total,
            draftStats.contiguous > sourceStats.contiguous,
            draftStats.split < sourceStats.split else { return false }

        let sourceChars = sourceEntries.map(\.char)
        let draftChars = draftEntries.map(\.char)
        let forward = alignPositions(from: sourceChars, to: draftChars)

        // The split's exact two characters must align 1-to-1 and sit strictly
        // adjacent in the raw draft string (no punctuation or whitespace between them).
        guard
            let draftFirstPos = forward[firstPos],
            let draftLastPos = forward[lastPos],
            draftLastPos == draftFirstPos + 1 else { return false }
        let draftFirstIndex = draftEntries[draftFirstPos].index
        let draftLastIndex = draftEntries[draftLastPos].index
        guard draftFirstIndex < draftLastIndex, draft.index(after: draftFirstIndex) == draftLastIndex else {
            return false
        }

        // Require exact boundary or immediate aligned neighbor correspondence on both sides.
        let leftAnchorCount = min(2, firstPos)
        if leftAnchorCount == 0 {
            guard draftFirstPos == 0 else { return false }
        } else {
            for offset in 1...leftAnchorCount {
                guard forward[firstPos - offset] == draftFirstPos - offset else { return false }
            }
        }

        let rightAnchorCount = min(2, sourceChars.count - 1 - lastPos)
        if rightAnchorCount == 0 {
            guard draftLastPos == draftChars.count - 1 else { return false }
        } else {
            for offset in 1...rightAnchorCount {
                guard forward[lastPos + offset] == draftLastPos + offset else { return false }
            }
        }

        return true
    }

    package static func normalized(_ text: String) -> [Character] {
        Array(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    package static func compactSpacing(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?<![A-Za-z0-9])\s+|\s+(?![A-Za-z0-9])"#, with: "", options: .regularExpression)
    }

    package static func isSubstantiallyShorter(_ candidate: String, than source: String) -> Bool {
        let originalCount = normalized(source).count
        let candidateCount = normalized(candidate).count
        return originalCount - candidateCount >= 8 && candidateCount * 4 < originalCount * 3
    }

    package static func preservesIntentMarkers(_ candidate: String, from source: String) -> Bool {
        matches(intentPattern, in: candidate) == matches(intentPattern, in: source)
            && matches(restrictedActionPattern, in: candidate) == matches(restrictedActionPattern, in: source)
    }

    /// A shorter accurate pass may legitimately remove repetitions. Fall back only
    /// when it also omits source clauses, or loses an explicit intent constraint.
    package static func shouldPreferLive(_ live: String, over final: String) -> Bool {
        guard !live.isEmpty else { return false }
        guard !final.isEmpty else { return true }
        if !matches(intentPattern, in: live).isEmpty, !preservesIntentMarkers(final, from: live) {
            return true
        }
        guard isSubstantiallyShorter(final, than: live) else { return false }
        let finalText = String(normalized(final))
        let clauses = live.components(separatedBy: CharacterSet(charactersIn: "，。；！？,.!?;\n"))
            .map { String(normalized($0)) }.filter { $0.count >= 4 }
        let sharesContent = String(normalized(live)).contains(finalText)
            || clauses.contains { finalText.contains($0) }
        return sharesContent && Set(clauses).contains { !finalText.contains($0) }
    }

    private static func matches(_ pattern: NSRegularExpression, in text: String) -> [String] {
        pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).map {
            (text as NSString).substring(with: $0.range).lowercased().replacingOccurrences(of: "’", with: "'")
                .filter { !$0.isWhitespace }
        }
    }
}

/// A lone 没 before a Git subject can be the sound of "main". Require another
/// recognition of the same utterance, never just a branch name in terminal output.
package struct VoiceMainBranchEvidence {
    private static let subject = try! NSRegularExpression(
        pattern: #"(?:^|[，。！？,!?]|现在|現在|目前|本地)\s*([没沒])\s*(?:工作[区區]|分支)\s*(?:已[经經]?|刚刚?|剛剛?)\s*(?:提交|合入|合[并併]|推送)"#
    )
    private static let merge = try! NSRegularExpression(
        pattern: #"[将將把]\s*(?:本地\s*)?([没沒])\s*(?:工作[区區]|分支)\s*(?:合入|合[并併])"#
    )
    package let spellings: [String]
    private let expected: String

    package init?(source: String, drafts: [String]) {
        guard source.contains("没") || source.contains("沒") else { return nil }
        let fullRange = NSRange(source.startIndex..., in: source)
        guard
            let match = Self.subject.firstMatch(in: source, range: fullRange) ?? Self.merge.firstMatch(in: source, range: fullRange),
            let range = Range(match.range(at: 1), in: source) else { return nil }
        let expected = source.replacingCharacters(in: range, with: "main")
        guard VoiceTranscriptCorrectionPolicy.preservesLiterals(expected, from: source) else { return nil }
        // ASR capitalization can vary. Only fold the evidence, not the proposed edit.
        let variants = Set(drafts.map { Self.comparable($0).lowercased() })
        let spellings = ["main", "may", "ma"].filter { word in
            variants.contains(Self.comparable(source.replacingCharacters(in: range, with: word)).lowercased())
        }
        guard !spellings.isEmpty else { return nil }
        self.spellings = spellings
        self.expected = expected
    }

    /// Only the disputed word can change. Keep other negations, actions and
    /// literals protected even when the accurate recognizer supplies "main".
    package func matchesMain(_ text: String) -> Bool {
        Self.matches(text, reference: expected)
    }

    package func permits(_ text: String, replacing original: String, allowRestoration: Bool) -> Bool {
        Self.matches(text, reference: original) || (allowRestoration && matchesMain(text))
    }

    private static func matches(_ text: String, reference: String) -> Bool {
        comparable(text) == comparable(reference)
            && VoiceTranscriptFidelity.preservesIntentMarkers(text, from: reference)
            && VoiceTranscriptCorrectionPolicy.preservesLiterals(text, from: reference)
    }

    private static func comparable(_ text: String) -> String {
        VoiceTranscriptFidelity.compactSpacing(text.trimmingCharacters(in: CharacterSet(charactersIn: "。！？.!?")))
            .replacingOccurrences(of: #"(?<=\p{Han})[，,](?=\p{Han})"#, with: "", options: .regularExpression)
    }
}
