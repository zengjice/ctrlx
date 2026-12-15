import Foundation

/// Conservative checks, not a semantic judge. Uncertain corrections keep the source.
enum VoiceTranscriptFidelity {
    private static let intentPattern = try! NSRegularExpression(
        pattern: #"不要|不得|不能|不必|不用|无需|无须|禁止|没有|沒有|还没|還沒|尚未|没|沒|未|除非|否则|只有|只要|如果|仅仅|仅|只|不|\b(?i:not|never|no|only|unless|if|without|[a-z]+n['’]t|cannot)\b"#
    )
    private static let restrictedActionPattern = try! NSRegularExpression(
        pattern: #"(?:不要|不得|不能|禁止|只|仅)(?:自动)?(?:提交|发布|推送|删除|发送|部署|检查|修改|安装)|[没沒]\s*(?:工作[区區]|分支)"#
    )

    static func normalized(_ text: String) -> [Character] {
        Array(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    static func compactSpacing(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?<![A-Za-z0-9])\s+|\s+(?![A-Za-z0-9])"#, with: "", options: .regularExpression)
    }

    static func isSubstantiallyShorter(_ candidate: String, than source: String) -> Bool {
        let originalCount = normalized(source).count
        let candidateCount = normalized(candidate).count
        return originalCount - candidateCount >= 8 && candidateCount * 4 < originalCount * 3
    }

    static func preservesIntentMarkers(_ candidate: String, from source: String) -> Bool {
        matches(intentPattern, in: candidate) == matches(intentPattern, in: source)
            && matches(restrictedActionPattern, in: candidate) == matches(restrictedActionPattern, in: source)
    }

    /// A shorter accurate pass may legitimately remove repetitions. Fall back only
    /// when it also omits source clauses, or loses an explicit intent constraint.
    static func shouldPreferLive(_ live: String, over final: String) -> Bool {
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
struct VoiceMainBranchEvidence {
    private static let subject = try! NSRegularExpression(
        pattern: #"(?:^|[，。！？,!?]|现在|現在|目前|本地)\s*([没沒])\s*(?:工作[区區]|分支)\s*(?:已[经經]?|刚刚?|剛剛?)\s*(?:提交|合入|合[并併]|推送)"#
    )
    private static let merge = try! NSRegularExpression(
        pattern: #"[将將把]\s*(?:本地\s*)?([没沒])\s*(?:工作[区區]|分支)\s*(?:合入|合[并併])"#
    )
    let spellings: [String]
    private let expected: String

    init?(source: String, drafts: [String]) {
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
    func matchesMain(_ text: String) -> Bool {
        Self.matches(text, reference: expected)
    }

    func permits(_ text: String, replacing original: String, allowRestoration: Bool) -> Bool {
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
