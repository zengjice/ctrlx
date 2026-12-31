import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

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

    @Test("Corroborated mid-word intent punctuation is deterministically repaired by surrounding context, not fixed index")
    func corroboratedMidWordPunctuationRepair() {
        // Mirrors Mac log #14 where "又不能" starts at different character offsets in live vs primary.
        let live = "我觉得在本地部署模型，你不可能说利用云端的一种去控制你本机的这个 computer use，然后又不能让他看到内容是好像压力就不可能。"
        let primary = "我觉得在本地部署模型策略，你不可能说利用云端的 A卷去控制你本机的这个 computer use，然后又不。能让他看到内容是好像压力就不可能呃 ，"
        let result = VoiceRecognitionResult(primaryTranscript: primary, liveTranscript: live)

        #expect(!result.prefersLiveTranscript)
        #expect(result.primaryTranscript == primary)
        #expect(result.liveTranscript == live)
        #expect(result.bestAvailableTranscript.contains("然后又不能让他看到内容"))
        #expect(!result.bestAvailableTranscript.contains("又不。能"))
        #expect(result.bestAvailableTranscript.contains("模型策略"))
        #expect(result.withLocale("zh-Hans-CN").bestAvailableTranscript == result.bestAvailableTranscript)
        #expect(result.withFallbackError("timeout").bestAvailableTranscript == result.bestAvailableTranscript)
    }

    @Test("Punctuation-only alternative still corroborates mid-word repair before CandidateKey deduplication")
    func punctuationOnlyAlternativeCorroboratesRepair() {
        let result = VoiceRecognitionResult(
            primaryTranscript: "检查自定义配置时，然后又不。能直接跳过。",
            alternativeTranscripts: ["检查自定义配置时，然后又不能直接跳过。"]
        )
        #expect(result.primaryTranscript == "检查自定义配置时，然后又不。能直接跳过。")
        #expect(result.alternativeTranscripts.isEmpty)
        #expect(result.bestAvailableTranscript == "检查自定义配置时，然后又不能直接跳过。")
        #expect(result.withLocale("zh-Hans-CN").bestAvailableTranscript == "检查自定义配置时，然后又不能直接跳过。")

        var accumulator = VoiceRecognitionCandidateAccumulator()
        accumulator.append(
            primary: "先不要修改，然后又不。能直接跳过。",
            alternatives: ["先不要修改，然后又不能直接跳过。"]
        )
        let accumulated = accumulator.makeResult(liveTranscript: "", diagnosticID: "accum")
        #expect(accumulated.primaryTranscript == "先不要修改，然后又不。能直接跳过。")
        #expect(accumulated.bestAvailableTranscript == "先不要修改，然后又不能直接跳过。")
        #expect(accumulated.alternativeTranscripts.isEmpty)
    }

    @Test("Uncorroborated splits, distant occurrences and backtick literals are never merged")
    func uncorroboratedSplitsStayProtected() {
        let uncorroborated = VoiceRecognitionResult(
            primaryTranscript: "这不，能用了。",
            liveTranscript: "这不，能用了。"
        )
        #expect(uncorroborated.bestAvailableTranscript == "这不，能用了。")
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate("这不能用了。", for: uncorroborated, contextualTerms: [])
                == .rejected(.changedIntent)
        )

        // Another "不能" earlier in the same sentence must never corroborate an unrelated "不，能".
        let distant = VoiceRecognitionResult(
            primaryTranscript: "这里不能改，那里不，能改吗？",
            liveTranscript: "这里不能改，那里不，能改嘛？"
        )
        #expect(distant.bestAvailableTranscript == "这里不能改，那里不，能改吗？")

        // Repeated identical surroundings without a net increase in contiguous count stay unmerged.
        let equalCount = VoiceRecognitionResult(
            primaryTranscript: "这里不能改，这里不，能改",
            liveTranscript: "这里不能改，这里不，能改。"
        )
        #expect(equalCount.bestAvailableTranscript == "这里不能改，这里不，能改")

        // P1-1 regression: a negation in a different clause must never corroborate merging an earlier comma.
        let differentClause = VoiceRecognitionResult(
            primaryTranscript: "不，要提交的是测试版，正式版先别提交。",
            alternativeTranscripts: ["不，要提交的是测试版，正式版不要提交。"],
            liveTranscript: "不，要提交的是测试版，正式版先别提交。"
        )
        #expect(differentClause.bestAvailableTranscript == "不，要提交的是测试版，正式版先别提交。")

        // P1-1 round 2 regression: repeated phrases with ambiguous LCS alignments or
        // verbatim preserved split sentences must never flip intent.
        var repeatedAccumulator = VoiceRecognitionCandidateAccumulator()
        repeatedAccumulator.append(
            primary: "不，要删除旧文件。",
            alternatives: ["不要删除新文件。不，要删除旧文件。"]
        )
        let repeatedResult = repeatedAccumulator.makeResult(
            liveTranscript: "不，要删除旧文件。",
            diagnosticID: "repeated-ambiguity"
        )
        #expect(repeatedResult.bestAvailableTranscript == "不，要删除旧文件。")

        let repeatedNearDuplicate = VoiceRecognitionResult(
            primaryTranscript: "不，要删除旧文件。",
            alternativeTranscripts: ["不要删除新文件。不，要删除老文件。"],
            liveTranscript: "不，要删除旧文件。"
        )
        #expect(repeatedNearDuplicate.bestAvailableTranscript == "不，要删除旧文件。")

        // P1-1 round 3 regression: shared preceding sentence must not bypass split-clause
        // preservation or leak across sentence/clause boundaries.
        var sharedPrefixAccumulator = VoiceRecognitionCandidateAccumulator()
        sharedPrefixAccumulator.append(
            primary: "先确认一下。不，要删除旧文件。",
            alternatives: ["先确认一下。不要删除新文件。不，要删除旧文件。"]
        )
        let sharedPrefixResult = sharedPrefixAccumulator.makeResult(
            liveTranscript: "先确认一下。不，要删除旧文件。",
            diagnosticID: "shared-prefix-ambiguity"
        )
        #expect(sharedPrefixResult.bestAvailableTranscript == "先确认一下。不，要删除旧文件。")

        let sharedPrefixNearDuplicate = VoiceRecognitionResult(
            primaryTranscript: "先确认一下。不，要删除旧文件。",
            alternativeTranscripts: ["先确认一下。不要删除新文件。不，要删除老文件。"],
            liveTranscript: "先确认一下。不，要删除旧文件。"
        )
        #expect(sharedPrefixNearDuplicate.bestAvailableTranscript == "先确认一下。不，要删除旧文件。")

        let sharedPrefixEditedVerb = VoiceRecognitionResult(
            primaryTranscript: "先确认一下。不，要删除旧文件。",
            alternativeTranscripts: ["先确认一下。不要删除新文件。不，要删掉旧文件。"],
            liveTranscript: "先确认一下。不，要删除旧文件。"
        )
        #expect(sharedPrefixEditedVerb.bestAvailableTranscript == "先确认一下。不，要删除旧文件。")

        let sharedCommaPrefix = VoiceRecognitionResult(
            primaryTranscript: "先确认一下，不，要删除旧文件。",
            alternativeTranscripts: ["先确认一下，不要删除新文件，不，要删除旧文件。"],
            liveTranscript: "先确认一下，不，要删除旧文件。"
        )
        #expect(sharedCommaPrefix.bestAvailableTranscript == "先确认一下，不，要删除旧文件。")

        let sharedPrefixGenuineRepair = VoiceRecognitionResult(
            primaryTranscript: "先确认一下。不，要删除旧文件。",
            liveTranscript: "先确认一下。不要删除旧文件。"
        )
        #expect(sharedPrefixGenuineRepair.bestAvailableTranscript == "先确认一下。不要删除旧文件。")

        // Severely truncated drafts cannot corroborate rewriting a much longer utterance.
        let truncated = VoiceRecognitionResult(
            primaryTranscript: "不，要提交的是测试版，正式版先别提交。",
            alternativeTranscripts: ["不要提交。"]
        )
        #expect(truncated.bestAvailableTranscript == "不，要提交的是测试版，正式版先别提交。")

        // Genuine start-of-utterance and end-of-utterance corroborated repairs remain supported.
        let startRepair = VoiceRecognitionResult(
            primaryTranscript: "不。能提交这个版本",
            liveTranscript: "不能提交这个版本"
        )
        #expect(startRepair.bestAvailableTranscript == "不能提交这个版本")
        let endRepair = VoiceRecognitionResult(
            primaryTranscript: "这个改动真的不。能",
            liveTranscript: "这个改动真的不能"
        )
        #expect(endRepair.bestAvailableTranscript == "这个改动真的不能")

        // Backtick code literals are never altered by corroborated repair (even via an alternative).
        #expect(
            VoiceTranscriptFidelity.repairCorroboratedIntentPunctuation(
                "检查 `不。能` 标记",
                corroboratedBy: ["检查 `不能` 标记"]
            ) == "检查 `不。能` 标记"
        )
        let backtick = VoiceRecognitionResult(
            primaryTranscript: "检查 `不。能` 标记",
            alternativeTranscripts: ["检查 `不能` 标记"]
        )
        #expect(backtick.primaryTranscript == "检查 `不。能` 标记")
        #expect(backtick.bestAvailableTranscript == "检查 `不。能` 标记")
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
