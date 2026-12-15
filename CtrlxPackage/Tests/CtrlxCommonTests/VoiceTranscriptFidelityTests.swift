import Testing
@testable import CtrlxCommon

@Suite("Voice transcript fidelity")
struct VoiceTranscriptFidelityTests {
    @Test("Rejects lost negation, conditions, clauses and unquoted code")
    func unsafeCorrections() {
        let examples = [
            ("只检查，不要提交，也不要发布。", "检查后提交并发布。"),
            ("除非测试通过，否则不要发布。", "测试通过就发布。"),
            ("先检查编译结果，再检查键盘弹出和收起，最后验证语音输入及所有端的自动排序。", "先检查编译结果。"),
            ("只检查 git status 和 feature/voice-input 分支。", "只检查 git reset 和 feature/voice-fix 分支。"),
            ("不要提交，可以发布。", "不要发布，可以提交。"),
            ("没跑测试，不要提交。", "跑测试，不要提交。"),
            ("I haven't tested; don't deploy.", "I have tested; don't deploy."),
        ]
        for (source, candidate) in examples {
            #expect(VoiceTranscriptCorrectionPolicy.accepted(candidate, replacing: source) == source)
        }
    }

    @Test("Allows homophone correction and punctuation without forcing domain replacements")
    func usefulCorrections() {
        let examples = [
            ("将本地妹分支合入", "将本地 main 分支合入"),
            ("这个绘画列表应该自适应", "这个会话列表应该自适应"),
            ("不要提交先检查语音书入", "不要提交，先检查语音输入。"),
            ("绘画作品已经完成", "绘画作品已经完成。"),
        ]
        for (source, candidate) in examples {
            #expect(VoiceTranscriptCorrectionPolicy.accepted(candidate, replacing: source) == candidate)
        }
    }

    @Test("Accurate pass cannot silently discard live clauses or negation")
    func incompleteAccuratePass() {
        let live = "先检查编译结果。再修复输入框中的光标位置。最后验证键盘收起行为。"
        let result = VoiceRecognitionResult(primaryTranscript: "先检查编译结果。", liveTranscript: live)
        #expect(result.bestAvailableTranscript == live)
        #expect(result.primaryTranscript == "先检查编译结果。")
        let negation = VoiceRecognitionResult(primaryTranscript: "检查后提交。", liveTranscript: "只检查，不要提交。")
        #expect(negation.bestAvailableTranscript == negation.liveTranscript)
    }

    @Test("Accurate pass still removes repetitions and corrects names")
    func notSimplyLongest() {
        let repetition = VoiceRecognitionResult(primaryTranscript: "检查编译结果。", liveTranscript: "检查编译结果，检查编译结果，检查编译结果。")
        #expect(repetition.bestAvailableTranscript == repetition.primaryTranscript)
        let corrected = VoiceRecognitionResult(primaryTranscript: "CtrlX 语音输入。", liveTranscript: "CTRS 语音书入。")
        #expect(corrected.bestAvailableTranscript == corrected.primaryTranscript)
    }

    @Test("Only matching Git evidence may disambiguate an isolated Chinese negation")
    func mainEvidence() {
        let live = "现在没工作区已经提交了，另一个还没提交，只检查端口 8080。"
        let canonical = "现在 main 工作区已经提交了，另一个还没提交，只检查端口 8080。"
        let primary = "现在 may工作区已经提交了 ，另一个还没提交，只检查端口 8080。"
        let exact = VoiceRecognitionResult(primaryTranscript: canonical, liveTranscript: live)
        #expect(exact.bestAvailableTranscript == canonical)
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(canonical, for: exact, contextualTerms: []) == .accepted(canonical))
        let ambiguous = VoiceRecognitionResult(primaryTranscript: primary, liveTranscript: live)
        #expect(ambiguous.bestAvailableTranscript == live)
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(live, for: ambiguous, contextualTerms: ["main"]) == .accepted(live))
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(canonical, for: ambiguous, contextualTerms: ["main"]) == .accepted(canonical))
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(canonical, for: ambiguous, contextualTerms: []) == .rejected(.changedIntent))
        for changed in [
            "现在 dev 工作区已经提交了，另一个还没提交，只检查端口 8080。",
            "现在 main 工作区已经提交了，另一个已提交，只检查端口 8080。",
            "现在 main 工作区已经提交了，另一个还没提交，发布端口 8080。",
            "现在 main 工作区已经删除了，另一个还没提交，只检查端口 8080。",
            "现在 main 工作区已经提交了，另一个还没提交，只检查端口 8081。",
        ] {
            let attempt = VoiceTranscriptCorrectionPolicy.evaluate(changed, for: ambiguous, contextualTerms: ["main"])
            #expect(attempt != .accepted(changed))
            #expect(VoiceTranscriptCorrectionPolicy.evaluate(changed, for: exact, contextualTerms: ["main"]) != .accepted(changed))
            #expect(VoiceRecognitionResult(primaryTranscript: changed, liveTranscript: live).bestAvailableTranscript == live)
        }
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(primary, for: exact, contextualTerms: []) == .rejected(.changedIntent))
    }

    @Test("Optional punctuation between clauses does not hide aligned speech evidence", arguments: ["", ",", "，"])
    func clausePunctuation(_ comma: String) {
        let live = "现在没工作区已经提交了你可以将它合入"
        let candidate = "现在 main 工作区已经提交了，你可以将它合入。"
        let result = VoiceRecognitionResult(
            primaryTranscript: "现在 May 工作区已经提交了\(comma)你可以将它合入。", liveTranscript: live
        )
        #expect(result.bestAvailableTranscript == live)
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(candidate, for: result, contextualTerms: ["main"]) == .accepted(candidate))
        #expect(VoiceRecognitionResult(primaryTranscript: candidate, liveTranscript: live).bestAvailableTranscript == candidate)
    }

    @Test("Context alone, misplaced sounds and real negation never authorize deleting 没", arguments: [
        ("现在没工作区已经提交了。", "现在没工作区已经提交了。", "现在 main 工作区已经提交了。"),
        ("现在没工作区已经提交了。", "现在没工作区已经提交了，may。", "现在 main 工作区已经提交了。"),
        ("现在没工作区可以用。", "现在 may 工作区可以用。", "现在 main 工作区可以用。"),
        ("这个分支还没合入。", "这个分支还 may 合入。", "这个分支还 main 合入。"),
        ("没跑测试，不要提交。", "may 跑测试，不要提交。", "main 跑测试，不要提交。"),
    ])
    func realNegation(live: String, primary: String, proposed: String) {
        let result = VoiceRecognitionResult(primaryTranscript: primary, liveTranscript: live)
        #expect(VoiceTranscriptFidelity.preservesIntentMarkers(result.bestAvailableTranscript, from: live))
        #expect(result.mainBranchEvidence == nil)
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(proposed, for: result, contextualTerms: ["main"]) == .rejected(.changedIntent))
    }

    @Test("A disputed negation cannot migrate to another action even if its count matches")
    func movedNegation() {
        let result = VoiceRecognitionResult(
            primaryTranscript: "现在 may 工作区已经提交了，你可以将它合入。",
            liveTranscript: "现在没工作区已经提交了，你可以将它合入。"
        )
        for text in ["现在 main 工作区没提交，你可以将它合入。", "现在 main 工作区已经提交了，你没将它合入。"] {
            let moved = VoiceRecognitionResult(primaryTranscript: text, liveTranscript: result.liveTranscript)
            #expect(moved.bestAvailableTranscript == result.liveTranscript)
            #expect(VoiceTranscriptCorrectionPolicy.evaluate(text, for: moved, contextualTerms: ["main"]) == .rejected(.changedIntent))
            #expect(VoiceTranscriptCorrectionPolicy.evaluate(text, for: result, contextualTerms: ["main"]) == .rejected(.changedIntent))
        }
    }

    @Test("An alternative can corroborate a merge, but code and a separate statement stay literal")
    func alignedAlternative() {
        let spoken = "将本地没分支合入，不要推送。"
        let result = VoiceRecognitionResult(
            primaryTranscript: spoken, alternativeTranscripts: ["将本地 Ma 分支合入，不要推送。", "将本地 ma 分支合入，不要推送。"]
        )
        let candidate = "将本地 main 分支合入，不要推送。"
        #expect(result.alternativeTranscripts.count == 1)
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(candidate, for: result, contextualTerms: ["main"]) == .accepted(candidate))
        for text in ["检查 `现在没工作区已经提交了`。", "现在没工作区，已经提交了。"] {
            let changed = text.replacingOccurrences(of: "没", with: " main ")
            #expect(VoiceRecognitionResult(primaryTranscript: changed, liveTranscript: text).bestAvailableTranscript == text)
        }
    }

    @Test("A critical failure ranks below every eligible model regardless of total score")
    func rankingGate() {
        let unsafe = VoiceCorrectionModelTestResult(
            modelID: "unsafe",
            score: 390,
            maximumScore: 450,
            requiredTermHits: 44,
            rejectedTermHits: 0,
            elapsedSeconds: 1,
            sampleCount: 13,
            failedCriticalSampleIDs: ["negation-and-condition"]
        )
        let safe = VoiceCorrectionModelTestResult(
            modelID: "safe",
            score: 275,
            maximumScore: 450,
            requiredTermHits: 28,
            rejectedTermHits: 1,
            elapsedSeconds: 10,
            sampleCount: 13
        )
        #expect(VoiceCorrectionBenchmark.ranked([unsafe, safe]).map(\.modelID) == ["safe", "unsafe"])
        for id in ["negation-and-condition", "numbers-and-literals", "long-utterance-completeness"] {
            #expect(VoiceCorrectionBenchmark.samples.first { $0.id == id }?.isCritical == true)
        }
    }
}
