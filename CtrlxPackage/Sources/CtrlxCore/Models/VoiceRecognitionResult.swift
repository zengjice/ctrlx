import CtrlxNetworking
import Foundation

package struct VoiceRecognitionResult: Sendable {
    package let primaryTranscript: String
    package let alternativeTranscripts: [String]
    package let liveTranscript: String
    package let bestAvailableTranscript: String
    package let prefersLiveTranscript: Bool
    package let mainBranchEvidence: VoiceMainBranchEvidence?
    package let diagnosticID: String
    package let localeIdentifier: String
    package let accurateFallbackError: String?

    package init(
        primaryTranscript: String,
        alternativeTranscripts: [String] = [],
        liveTranscript: String = "",
        diagnosticID: String = UUID().uuidString,
        localeIdentifier: String = VoiceInputLanguage.system.localeIdentifier,
        accurateFallbackError: String? = nil
    ) {
        let trimmedPrimary = primaryTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLive = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAlternatives = alternativeTranscripts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        self.primaryTranscript = trimmedPrimary
        self.alternativeTranscripts = Self.uniqueNonempty(
            rawAlternatives,
            excluding: trimmedPrimary
        )
        self.liveTranscript = trimmedLive

        // Inspect raw alternatives before punctuation-insensitive deduplication so a
        // punctuation-only variant can still corroborate mid-word intent punctuation repair.
        let repairedPrimary = VoiceTranscriptFidelity.repairCorroboratedIntentPunctuation(
            trimmedPrimary,
            corroboratedBy: [trimmedLive] + rawAlternatives
        )
        let repairedLive = VoiceTranscriptFidelity.repairCorroboratedIntentPunctuation(
            trimmedLive,
            corroboratedBy: [trimmedPrimary] + rawAlternatives
        )

        let liveEvidence = VoiceMainBranchEvidence(
            source: repairedLive,
            drafts: [repairedPrimary, trimmedPrimary] + rawAlternatives
        )
        let confirmedMain = liveEvidence?.matchesMain(repairedPrimary) == true
        let prefersLive = !confirmedMain && VoiceTranscriptFidelity.shouldPreferLive(repairedLive, over: repairedPrimary)
        self.prefersLiveTranscript = prefersLive
        self.bestAvailableTranscript = prefersLive ? repairedLive : repairedPrimary
        // Retain the proof after selecting an exact "main", so a later model
        // cannot silently change the branch or reverse the original decision.
        self.mainBranchEvidence = confirmedMain || prefersLive ? liveEvidence : VoiceMainBranchEvidence(
            source: repairedPrimary,
            drafts: [repairedLive, trimmedLive] + rawAlternatives
        )
        self.diagnosticID = diagnosticID
        self.localeIdentifier = localeIdentifier
        self.accurateFallbackError = accurateFallbackError
    }

    private init(
        primaryTranscript: String,
        alternativeTranscripts: [String],
        liveTranscript: String,
        bestAvailableTranscript: String,
        prefersLiveTranscript: Bool,
        mainBranchEvidence: VoiceMainBranchEvidence?,
        diagnosticID: String,
        localeIdentifier: String,
        accurateFallbackError: String?
    ) {
        self.primaryTranscript = primaryTranscript
        self.alternativeTranscripts = alternativeTranscripts
        self.liveTranscript = liveTranscript
        self.bestAvailableTranscript = bestAvailableTranscript
        self.prefersLiveTranscript = prefersLiveTranscript
        self.mainBranchEvidence = mainBranchEvidence
        self.diagnosticID = diagnosticID
        self.localeIdentifier = localeIdentifier
        self.accurateFallbackError = accurateFallbackError
    }

    package func withLocale(_ identifier: String) -> Self {
        Self(
            primaryTranscript: primaryTranscript,
            alternativeTranscripts: alternativeTranscripts,
            liveTranscript: liveTranscript,
            bestAvailableTranscript: bestAvailableTranscript,
            prefersLiveTranscript: prefersLiveTranscript,
            mainBranchEvidence: mainBranchEvidence,
            diagnosticID: diagnosticID,
            localeIdentifier: identifier,
            accurateFallbackError: accurateFallbackError
        )
    }

    package func withFallbackError(_ message: String?) -> Self {
        Self(
            primaryTranscript: primaryTranscript,
            alternativeTranscripts: alternativeTranscripts,
            liveTranscript: liveTranscript,
            bestAvailableTranscript: bestAvailableTranscript,
            prefersLiveTranscript: prefersLiveTranscript,
            mainBranchEvidence: mainBranchEvidence,
            diagnosticID: diagnosticID,
            localeIdentifier: localeIdentifier,
            accurateFallbackError: message
        )
    }

    /// Keep the first presentation of each utterance without merging literal changes.
    package struct CandidateKey: Hashable {
        package let words: String
        package let literals: [String]
        package let code: [String]

        package init(_ text: String) {
            let spoken = text.lowercased()
                .replacingOccurrences(of: #"[，。！？,!?；;、]|\.(?![a-z0-9])"#, with: "", options: .regularExpression)
            self.words = VoiceTranscriptFidelity.compactSpacing(spoken)
            self.literals = VoiceTranscriptCorrectionPolicy.literals(in: text)
            self.code = VoiceTranscriptCorrectionPolicy.codeLiterals(in: text)
        }
    }

    private static func uniqueNonempty(_ values: [String], excluding excluded: String) -> [String] {
        var seen = Set([CandidateKey(excluded)])
        return values.compactMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(CandidateKey(trimmed)).inserted else { return nil }
            return trimmed
        }
    }
}

/// Builds a small N-best list when Speech emits an utterance as multiple result
/// segments. Lower-ranked alternatives are pruned eagerly so correction input
/// stays bounded even for long dictation.
package struct VoiceRecognitionCandidateAccumulator {
    private struct Candidate {
        package var spellings: [String]
        package let rank: Int
    }

    private let maximumCandidateCount: Int
    private var candidates: [Candidate] = [.init(spellings: [""], rank: 0)]

    package init(maximumCandidateCount: Int = 3) {
        self.maximumCandidateCount = max(1, maximumCandidateCount)
    }

    package mutating func append(primary: String, alternatives: [String], isFinal: Bool = true) {
        // Progressive file replay also emits revisions of the same segment.
        guard isFinal else { return }
        let options = uniqueSegmentOptions(primary: primary, alternatives: alternatives)
        guard !options.isEmpty else { return }

        typealias Key = VoiceRecognitionResult.CandidateKey
        var combined: [(key: Key, text: String, rank: Int, spellingRank: Int)] = []
        for prefix in candidates {
            for (spellingIndex, spelling) in prefix.spellings.enumerated() {
                // A later segment can turn "Foo" and "foo" into distinct filenames.
                // Until then they share one rank and one candidate slot.
                var completions: [Key: (rank: Int, count: Int)] = [:]
                for option in options {
                    let text = spelling + option
                    let key = Key(text)
                    let (rank, count) = completions[key] ?? (prefix.rank + completions.count, 0)
                    guard count < maximumCandidateCount else { continue }
                    completions[key] = (rank, count + 1)
                    combined.append((key, text, rank, spellingIndex + count))
                    if completions.count == maximumCandidateCount {
                        break
                    }
                }
            }
        }

        // Rank spelling pairs too, so one prefix's punctuation variants cannot
        // displace every other spelling. Stable sorting preserves ties.
        combined.sort { ($0.rank, $0.spellingRank) < ($1.rank, $1.spellingRank) }
        var indices: [Key: Int] = [:]
        candidates.removeAll(keepingCapacity: true)
        for (key, text, rank, _) in combined {
            if let index = indices[key] {
                if candidates[index].spellings.count < maximumCandidateCount, !candidates[index].spellings.contains(text) {
                    candidates[index].spellings.append(text)
                }
            } else if candidates.count < maximumCandidateCount {
                indices[key] = candidates.count
                candidates.append(Candidate(spellings: [text], rank: rank))
            }
        }
    }

    package func makeResult(liveTranscript: String, diagnosticID: String) -> VoiceRecognitionResult {
        let primary = candidates.first?.spellings.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let alternatives = candidates.enumerated().flatMap { index, candidate in
            index == 0 ? Array(candidate.spellings.dropFirst()) : candidate.spellings
        }.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        return VoiceRecognitionResult(
            primaryTranscript: primary,
            alternativeTranscripts: alternatives,
            liveTranscript: liveTranscript,
            diagnosticID: diagnosticID
        )
    }

    private func uniqueSegmentOptions(primary: String, alternatives: [String]) -> [String] {
        var seen = Set<String>()
        return ([primary] + alternatives).filter { option in
            !option.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && seen.insert(option).inserted
        }
    }
}

public struct VoiceInputPaneMetadata: Equatable, Sendable {
    public let sessionName: String?
    public let windowName: String?
    public let command: String?
    public let currentPath: String?

    public init(
        sessionName: String? = nil,
        windowName: String? = nil,
        command: String? = nil,
        currentPath: String? = nil
    ) {
        self.sessionName = sessionName
        self.windowName = windowName
        self.command = command
        self.currentPath = currentPath
    }

    public init(pane: PaneState) {
        self.init(
            sessionName: pane.sessionName,
            windowName: pane.windowName,
            command: pane.command,
            currentPath: pane.currentPath
        )
    }
}

public enum VoiceInputContext {
    public static let maximumTerminalCharacterCount = 12_000
    package static let terminalHeader = "Recent terminal text:\n"

    public static func paneMetadata(
        sessionName: String?, windowName: String?, command: String?, currentPath: String?
    ) -> [String] {
        [
            ("Session", sessionName),
            ("Window", windowName),
            ("Running command", command ?? ""),
            ("Current path", currentPath ?? ""),
        ]
        .compactMap { label, value in
            guard let value, !value.isEmpty else { return nil }
            return "\(label): \(value)"
        }
    }

    public static func terminalSnapshot(
        pane: VoiceInputPaneMetadata,
        terminalText: String?
    ) -> VoiceInputContextSnapshot {
        VoiceInputContextSnapshot(
            paneMetadata: paneMetadata(
                sessionName: pane.sessionName,
                windowName: pane.windowName,
                command: pane.command,
                currentPath: pane.currentPath
            ),
            terminalText: terminalText
        )
    }

    public static func terminalExcerpt(
        _ text: String?,
        maximumCount: Int = maximumTerminalCharacterCount
    ) -> String? {
        guard maximumCount > 0 else { return nil }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count > maximumCount else { return trimmed }
        guard maximumCount > 1 else { return String(trimmed.suffix(maximumCount)) }
        return "…" + trimmed.suffix(maximumCount - 1)
    }

    /// Formats the active pane metadata and recent terminal text under one
    /// shared budget. Metadata remains intact while older terminal output is
    /// discarded first.
    public static func makeTerminalContext(
        terminalText: String?,
        metadata: [String] = [],
        maximumCount: Int = maximumTerminalCharacterCount
    ) -> String? {
        guard maximumCount > 0 else { return nil }

        let metadataText = metadata
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let terminalText = terminalText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !terminalText.isEmpty else {
            return terminalExcerpt(metadataText, maximumCount: maximumCount)
        }

        let fixedText = metadataText.isEmpty
            ? terminalHeader
            : metadataText + "\n" + terminalHeader
        guard fixedText.count < maximumCount else {
            return terminalExcerpt(metadataText, maximumCount: maximumCount)
        }

        let terminalBudget = maximumCount - fixedText.count
        guard let excerpt = terminalExcerpt(terminalText, maximumCount: terminalBudget) else {
            return terminalExcerpt(metadataText, maximumCount: maximumCount)
        }
        return fixedText + excerpt
    }
}
