import Foundation
import Testing
@testable import CtrlxCommon

@Suite("Voice correction budgets and evidence")
struct VoiceCorrectionBudgetTests {
    @Test("Provider output budgets scale with the transcript without a reasoning reserve")
    func providerOutputBudget() {
        #expect(VoiceCorrectionBudget.providerResponseTokens(for: "V二版本") == 512)
        #expect(VoiceCorrectionBudget.providerResponseTokens(for: String(repeating: "x", count: 1_000)) == 2_064)
        #expect(VoiceCorrectionBudget.providerResponseTokens(for: String(repeating: "x", count: 3_000)) == 6_064)
        #expect(VoiceCorrectionBudget.providerResponseTokens(for: String(repeating: "x", count: 4_064)) == 8_192)
        #expect(VoiceCorrectionBudget.providerResponseTokens(for: String(repeating: "x", count: 4_065)) == nil)
        #expect(VoiceCorrectionBudget.responseTokens(for: 5) == 256)
    }

    @Test("Long utterances and production vocabulary still fit the legacy byte budget", arguments: [false, true])
    func legacyLongUtteranceBudget(withContext: Bool) async throws {
        let sample = try #require(VoiceCorrectionBenchmark.samples.first { $0.id == "long-utterance-completeness" })
        let original = sample.recognition.primaryTranscript
        #expect(original.count == 145)
        let context: VoiceInputContextSnapshot? = withContext ? .init(
            paneMetadata: ["Session: ctrlx", "Window: feature-bug", "Current path: /tmp/macinput"],
            terminalText: "oldest" + String(repeating: "unrelated log line\n", count: 1_000) + "newest"
        ) : nil
        let input = try #require(try await VoiceCorrectionBudget.onDeviceInput(
            recognition: sample.recognition,
            terminalContext: context, contextualTerms: VoiceInputVocabulary.terms(for: context),
            localeIdentifier: "zh-Hans-CN", contextSize: 4_096, countTokens: { $0.utf8.count }
        ))
        #expect(input.instructions.utf8.count + input.prompt.utf8.count + input.maximumResponseTokens + 128 <= 4_096)
        #expect(input.prompt.contains("Primary draft:\n" + original))
        #expect(input.maximumResponseTokens == VoiceCorrectionBudget.responseTokens(for: original.utf8.count))
        if withContext {
            #expect(input.prompt.contains("Session: ctrlx"))
            #expect(input.prompt.contains("newest"))
            #expect(!input.prompt.contains("oldest"))
        }
    }

    @Test("Mixed-language instructions and real vocabulary fit the legacy on-device budget", arguments: VoiceCorrectionBenchmark.samples.filter { $0.id.hasPrefix("mixed-") })
    func mixedLanguageBudget(_ sample: VoiceCorrectionBenchmarkSample) async throws {
        let context = VoiceInputContextSnapshot(
            paneMetadata: ["Session: ctrlx", "Window: feature-bug", "Current path: /tmp/macinput"],
            terminalText: sample.terminalContext
        )
        let input = try #require(try await VoiceCorrectionBudget.onDeviceInput(
            recognition: sample.recognition,
            terminalContext: context, contextualTerms: VoiceInputVocabulary.terms(for: context),
            localeIdentifier: "zh-Hans-CN", contextSize: 4_096, countTokens: { $0.utf8.count }
        ))
        #expect(input.instructions.utf8.count + input.prompt.utf8.count + input.maximumResponseTokens + 128 <= 4_096)
        #expect(input.prompt.contains("Primary draft:\n" + sample.recognition.bestAvailableTranscript))
        #expect(input.prompt.contains("Session: ctrlx"))
        #expect(input.instructions.contains("Chinese phonetic text"))
    }

    @Test("Fits the entire request and output, preserving recent context and metadata")
    func boundedContext() async throws {
        let original = "检查新窗口的问题，不要发布。"
        let context = VoiceInputContextSnapshot(
            paneMetadata: ["Session: reel", "Current path: /tmp/reel"],
            terminalText: "oldest" + String(repeating: "中文终端输出", count: 3_000) + "newest"
        )
        let input = try #require(try await VoiceCorrectionBudget.onDeviceInput(
            recognition: VoiceRecognitionResult(primaryTranscript: original),
            terminalContext: context, contextualTerms: [], localeIdentifier: "zh-Hans-CN",
            contextSize: 4_096, countTokens: { $0.utf8.count }
        ))
        #expect(input.instructions.utf8.count + input.prompt.utf8.count + input.maximumResponseTokens + 128 <= 4_096)
        #expect(input.prompt.contains(original))
        #expect(input.prompt.contains("Session: reel"))
        #expect(input.prompt.contains("newest"))
        #expect(!input.prompt.contains("oldest"))
    }

    @Test("Optional hints can be dropped but the primary draft is never cut")
    func oversizedHints() async throws {
        let original = "只检查，不要修改。"
        let input = try #require(try await VoiceCorrectionBudget.onDeviceInput(
            recognition: VoiceRecognitionResult(
                primaryTranscript: original,
                alternativeTranscripts: [String(repeating: "候选", count: 3_000)],
                liveTranscript: String(repeating: "实时", count: 3_000)
            ),
            terminalContext: .init(terminalText: "recent text"), contextualTerms: [], localeIdentifier: "zh-Hans-CN",
            contextSize: 4_096, countTokens: { $0.utf8.count }
        ))
        #expect(input.prompt.contains(original))
        #expect(!input.prompt.contains("Phonetic alternatives"))
        #expect(!input.prompt.contains("Live phonetic hint"))
    }

    @Test("An utterance that cannot fit is left uncorrected")
    func oversizedOriginal() async throws {
        #expect(try await VoiceCorrectionBudget.onDeviceInput(
            recognition: VoiceRecognitionResult(primaryTranscript: String(repeating: "长句", count: 2_000)),
            terminalContext: nil, contextualTerms: [], localeIdentifier: "zh-Hans-CN",
            contextSize: 4_096, countTokens: { $0.utf8.count }
        ) == nil)
    }

    @Test("Optional spelling clues give way to the complete utterance at the budget limit")
    func tightClueBudget() async throws {
        let recognition = VoiceRecognitionResult(primaryTranscript: "能在 Max 上做吗？")
        let terms = ["Mac"]
        let instructions = VoiceTranscriptCorrectionPrompt.instructions(localeIdentifier: "zh-Hans-CN", contextualTerms: terms)
        let bare = VoiceTranscriptCorrectionPrompt.make(recognition: recognition, terminalContext: nil, contextualTerms: [])
        let budget = instructions.utf8.count + bare.utf8.count + 256 + 128
        let input = try #require(try await VoiceCorrectionBudget.onDeviceInput(
            recognition: recognition, terminalContext: nil, contextualTerms: terms,
            localeIdentifier: "zh-Hans-CN", contextSize: budget, countTokens: { $0.utf8.count }
        ))
        #expect(input.prompt == bare)
    }

    @Test("The budget uses the supplied tokenizer instead of treating characters as tokens")
    func tokenizedBudget() async throws {
        let input = try #require(try await VoiceCorrectionBudget.onDeviceInput(
            recognition: VoiceRecognitionResult(primaryTranscript: String(repeating: "原文", count: 300)),
            terminalContext: .init(terminalText: String(repeating: "背景", count: 3_000)), contextualTerms: [], localeIdentifier: "zh-Hans-CN",
            contextSize: 4_096, countTokens: { ($0.utf8.count + 2) / 3 }
        ))
        #expect(input.maximumResponseTokens == 1_264)
        #expect((input.instructions.utf8.count + 2) / 3 + (input.prompt.utf8.count + 2) / 3 + input.maximumResponseTokens + 128 <= 4_096)
    }

    @Test("Cancellation while counting tokens cannot publish a prepared correction")
    func cancellation() async throws {
        let task = Task {
            try await VoiceCorrectionBudget.onDeviceInput(
                recognition: VoiceRecognitionResult(primaryTranscript: "检查"),
                terminalContext: nil, contextualTerms: [], localeIdentifier: "zh-Hans-CN",
                contextSize: 4_096
            ) { text in
                try await Task.sleep(for: .seconds(10))
                return text.utf8.count
            }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

@Suite("Voice correction literal preservation")
struct VoiceCorrectionLiteralTests {
    @Test("Spoken version digits can change script without changing their value", arguments: [
        ("哦，那是新增了一个 V二版本的提示词是吧？", "哦，那是新增了一个 V2 版本的提示词是吧？"),
        ("对比 V一 和 V二", "对比 V1 和 V2"),
        ("使用 v二零 版本", "使用 v20 版本"),
    ])
    func spokenVersions(_ source: String, _ corrected: String) {
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(corrected, replacing: source) == .accepted(corrected))
    }

    @Test("Version normalization never changes values or rewrites code", arguments: [
        ("用 V二 版本", "用 V3 版本"),
        ("用 V二 版本", "用 2 版本"),
        ("用 V2 版本", "用 V3 版本"),
        ("用 V二十 版本", "用 V2 版本"),
        ("保留 `V二`", "保留 `V2`"),
        ("保留 /tmp/V二.txt", "保留 /tmp/V2.txt"),
        ("保留 release=V二", "保留 release=V2"),
    ])
    func protectedVersions(_ source: String, _ changed: String) {
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(changed, replacing: source) == .rejected(.changedLiterals))
    }

    @Test("Rejects changed or omitted literal evidence", arguments: [
        ("端口改为8080", "端口改为8081"),
        ("保持版本v3.0.57", "保持版本v3.0.58"),
        ("温度是-10", "温度是10"),
        ("主机为192.168.1.1", "主机为192.168.1.2"),
        ("保留 --verbose 参数", "保留 --force 参数"),
        ("打开 /tmp/report.txt", "打开 /tmp/other.txt"),
        ("打开 ./output/report.txt", "打开 ./other/report.txt"),
        ("只检查 `git status`", "只检查 `git reset`"),
        ("使用 port=8080", "使用 port=8081"),
        ("等5分钟再重试", "等一下再重试"),
    ])
    func changedLiterals(_ original: String, _ candidate: String) {
        #expect(VoiceTranscriptCorrectionPolicy.accepted(candidate, replacing: original) == original)
    }

    @Test("Detects and protects code literals directly adjacent to CJK characters", arguments: [
        ("先检查AGENTS.md更新了没有", "先检查README.md更新了没有"),
        ("不要动release/20261229分支", "不要动release/20261230分支"),
        ("不要动release/20261229分支", "不要动hotfix/20261229分支"),
        ("只查看git status结果", "只查看git reset结果"),
        ("调用foo()函数", "调用bar()函数"),
        ("编辑/tmp/report.txt文件", "编辑/tmp/other.txt文件"),
    ])
    func cjkAdjacentCodeLiterals(_ original: String, _ mutated: String) {
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(mutated, replacing: original) == .rejected(.changedLiterals))
    }

    @Test("Multi-digit number and ASCII unit spacing may toggle space without altering number or unit")
    func numberUnitSpacing() {
        for (original, accepted) in [
            ("一个 800SAE，一个 4106SAE", "一个 800 SAE，一个 4106 SAE"),
            ("一个 800 SAE，一个 4106 SAE", "一个 800SAE，一个 4106SAE"),
            ("延迟是 500ms 左右", "延迟是 500 ms 左右"),
            ("延迟是 500 ms 左右", "延迟是 500ms 左右"),
            ("延迟 500ms.", "延迟 500 ms."),
            ("延迟 500 ms.", "延迟 500ms."),
            ("等 30 s后重试", "等 30s后重试"),
            ("等 30s后重试", "等 30 s后重试"),
            ("这是 7RS 开发的", "这是 CtrlX 开发的"),
        ] {
            #expect(VoiceTranscriptCorrectionPolicy.evaluate(accepted, replacing: original) == .accepted(accepted))
        }
        for (original, rejected) in [
            ("一个 800SAE", "一个 900SAE"),
            ("一个 800SAE", "一个 800A"),
            ("一个 800SAE", "一个 800 A"),
            ("一个 800SAE", "一个 800"),
            ("一个 800 SAE", "一个 800ms"),
            ("一个 800SAE", "一个 900 SAE"),
            ("用 800 SAE", "用 800 A"),
            ("用 800 SAE", "用 800 ms"),
            ("用 800 SAE", "用 800"),
            ("用 800", "用 800 SAE"),
            ("延迟 500 ms", "延迟 500 s"),
            ("延迟 500 ms", "延迟 500"),
            ("Wait 500 ms.", "Wait 500 s."),
            ("Wait 500 ms.", "Wait 500."),
            ("Wait 500 ms. Next", "Wait 500 s. Next"),
            ("等 30 s后重试", "等 30 h后重试"),
            ("等 30 s后重试", "等 30后重试"),
            ("保留 `800SAE`", "保留 `800 SAE`"),
        ] {
            #expect(VoiceTranscriptCorrectionPolicy.evaluate(rejected, replacing: original) == .rejected(.changedLiterals))
        }
    }

    @Test("Restores filenames and branches only when original has no code literals and both fragment and context agree")
    func contextualFilenameAndBranchRestoration() {
        let releasePrefixContext = VoiceInputContextSnapshot(
            terminalText: """
            git branch -a
              release/20261225
              release/20261228
            """
        )

        // Valid filename restoration backed by built-in vocabulary + "MD" fragment.
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "那你看一下有没有跟这个 AGENTS.md 冲突的地方",
                replacing: "那你看一下有没有跟这个 A卷 MD 冲突的地方",
                contextualTerms: VoiceInputVocabulary.terms
            ) == .accepted("那你看一下有没有跟这个 AGENTS.md 冲突的地方")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "打开 README.md",
                replacing: "打开 README MD",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: VoiceInputContextSnapshot(terminalText: "AGENTS.md README.md")
            ) == .accepted("打开 README.md")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "打开 README.md",
                replacing: "打开 README 点 MD",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: VoiceInputContextSnapshot(terminalText: "AGENTS.md README.md")
            ) == .accepted("打开 README.md")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "打开 README.md",
                replacing: "打开 README dot MD",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: VoiceInputContextSnapshot(terminalText: "AGENTS.md README.md")
            ) == .accepted("打开 README.md")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "切到 feature/voice 分支",
                replacing: "切到 feature voice 分支",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: VoiceInputContextSnapshot(terminalText: "feature/voice")
            ) == .accepted("切到 feature/voice 分支")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "把 production.json 复制到 backup.json",
                replacing: "把 production 点 JSON 复制到 backup 点 JSON",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: VoiceInputContextSnapshot(terminalText: "production.json backup.json")
            ) == .accepted("把 production.json 复制到 backup.json")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "把 production 点 JSON 复制到 backup.json",
                replacing: "把 production 点 JSON 复制到 backup 点 JSON",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: VoiceInputContextSnapshot(terminalText: "production.json backup.json")
            ) == .accepted("把 production 点 JSON 复制到 backup.json")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "把 a TXT 复制到 backup.txt",
                replacing: "把 a TXT 复制到 backup TXT",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: VoiceInputContextSnapshot(terminalText: "a.txt backup.txt")
            ) == .accepted("把 a TXT 复制到 backup.txt")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "Copy config JSON to backup.json",
                replacing: "Copy config JSON to backup JSON",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: VoiceInputContextSnapshot(terminalText: "config.json backup.json")
            ) == .accepted("Copy config JSON to backup.json")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "打开 AGENTS.md 和 AGENTS 点 MD",
                replacing: "打开 AGENTS 点 MD 和 AGENTS 点 MD",
                contextualTerms: VoiceInputVocabulary.terms
            ) == .accepted("打开 AGENTS.md 和 AGENTS 点 MD")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "打开 AGENTS 点 MD 和 AGENTS.md",
                replacing: "打开 AGENTS 点 MD 和 AGENTS 点 MD",
                contextualTerms: VoiceInputVocabulary.terms
            ) == .accepted("打开 AGENTS 点 MD 和 AGENTS.md")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "把 production 点 JSON 复制到 production.json",
                replacing: "把 production 点 JSON 复制到 production 点 JSON",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: VoiceInputContextSnapshot(terminalText: "production.json")
            ) == .accepted("把 production 点 JSON 复制到 production.json")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "打开 AGENTS.md.",
                replacing: "打开一成 MD.",
                contextualTerms: VoiceInputVocabulary.terms
            ) == .accepted("打开 AGENTS.md.")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "Check AGENTS.md. Please update.",
                replacing: "Check AGENTS. Please update.",
                contextualTerms: VoiceInputVocabulary.terms
            ) == .accepted("Check AGENTS.md. Please update.")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "打开 DB.sql",
                replacing: "打开 DB 点 SQL",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: VoiceInputContextSnapshot(terminalText: "DB.sql users.sql")
            ) == .accepted("打开 DB.sql")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "先打开 AGENTS 点 TXT，再看 AGENTS.md",
                replacing: "先打开 AGENTS 点 TXT，再看一成 MD",
                contextualTerms: VoiceInputVocabulary.terms
            ) == .accepted("先打开 AGENTS 点 TXT，再看 AGENTS.md")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "先打开 README 点 MD，再看 AGENTS.md",
                replacing: "先打开 README 点 MD，再看一成 MD",
                contextualTerms: VoiceInputVocabulary.terms
            ) == .accepted("先打开 README 点 MD，再看 AGENTS.md")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "先看 AGENTS.md 文件，再检查 MD 格式",
                replacing: "先看 AGENTS 文件，再检查 MD 格式",
                contextualTerms: VoiceInputVocabulary.terms
            ) == .accepted("先看 AGENTS.md 文件，再检查 MD 格式")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "电流为 30 A见 AGENTS.md",
                replacing: "电流为 30 A见 AGENTS 点 MD",
                contextualTerms: VoiceInputVocabulary.terms
            ) == .accepted("电流为 30 A见 AGENTS.md")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "电流为 30 A见 AGENTS.md 文档",
                replacing: "电流为 30 A见 MD 文档",
                contextualTerms: VoiceInputVocabulary.terms
            ) == .accepted("电流为 30 A见 AGENTS.md 文档")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "对比 AGENTS.md 和 README.md",
                replacing: "对比一成 MD 和红米 MD",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: VoiceInputContextSnapshot(terminalText: "AGENTS.md README.md")
            ) == .accepted("对比 AGENTS.md 和 README.md")
        )

        // Valid prefix + exact digit branch restoration (including Mac #15 real ASR homophone "Ledis 20261229分之").
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "看下 release/20261229分支",
                replacing: "看下 Ledis 20261229分之",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: releasePrefixContext
            ) == .accepted("看下 release/20261229分支")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "把分支名改成 release/20261229",
                replacing: "把分支名改成 Ledis 20261229",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: releasePrefixContext
            ) == .accepted("把分支名改成 release/20261229")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "把分支改成 release/20261229",
                replacing: "把分支改成瑞丽丝 20261229",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: releasePrefixContext
            ) == .accepted("把分支改成 release/20261229")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "切到 release/20261229",
                replacing: "切到 release 20261229",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: releasePrefixContext
            ) == .accepted("切到 release/20261229")
        )
        #expect(
            VoiceTranscriptCorrectionPolicy.evaluate(
                "切到release/20261229分支",
                replacing: "切到 Ledis 20261229 分支",
                contextualTerms: VoiceInputVocabulary.terms,
                terminalContext: releasePrefixContext
            ) == .accepted("切到release/20261229分支")
        )

        // Counterexamples that MUST stay rejected even when context mentions commands/paths/files/branches.
        let hostileContext = VoiceInputContextSnapshot(
            terminalText: "Edit AGENTS.md, README.md, README.txt, a.txt, a.md, backup.txt, config.json, production.json, backup.json, DB.sql, users.sql, summary.md, /tmp/other.txt and src/main.swift. Run git reset. release/20261228 feature/voice fix/voice"
        )
        for (original, rejected) in [
            ("把 a TXT 复制到 backup TXT", "把 backup.txt 复制到 a TXT"),
            ("把 a TXT 复制到 backup TXT", "把 backup TXT 复制到 a.txt"),
            ("打开 a TXT", "打开 a.txt 和 a TXT"),
            ("打开 a TXT", "打开 a TXT 和 a.txt"),
            ("检查 800 A MD", "检查 800 a.md"),
            ("打开一成 MD", "打开 AGENTS.md 和 README.md"),
            ("打开 README MD", "打开 AGENTS.md 和 README.md"),
            ("打开 README MD", "打开 AGENTS.md"),
            ("打开 README 点 MD", "打开 AGENTS.md"),
            ("打开 README dot MD", "打开 AGENTS.md"),
            ("打开 AGENTS 点 MD", "打开 AGENTS.md 和 AGENTS 点 MD"),
            ("打开 AGENTS 点 MD", "打开 AGENTS 点 MD 和 AGENTS.md"),
            ("打开 AGENTS 点 MD", "打开 AGENTS.md 和 AGENTS MD"),
            ("打开 AGENTS MD", "打开 AGENTS.md 和 AGENTS 点 MD"),
            ("打开 AGENTS 点 TXT", "打开 AGENTS.md"),
            ("打开 AGENTS. TXT", "打开 AGENTS.md"),
            ("打开 AGENTS TXT", "打开 AGENTS.md"),
            ("Check the branch. AGENTS. TXT", "Check the branch. AGENTS.md"),
            ("把 AGENTS 点 TXT 转成 MD 格式", "把 AGENTS.md 转成 MD 格式"),
            ("先打开 AGENTS 点 TXT，再检查 MD 格式", "先打开 AGENTS.md，再检查 MD 格式"),
            ("把 AGENTS 点 TXT 转成 MD 格式", "把 AGENTS 点 TXT 转成 MD 格式，打开 AGENTS.md"),
            ("对比 README 点 MD 和 MD 格式", "对比 README.md 和 AGENTS.md 和 MD 格式"),
            ("打开 DB 点 SQL", "打开 users.sql"),
            ("打开 DB SQL", "打开 users.sql"),
            ("打开 a 点 txt", "打开 README.txt"),
            ("打开 README dot MD", "打开 README.txt"),
            ("打开 README MD", "打开 README.txt"),
            ("Copy config JSON to backup JSON", "Copy backup.json to config.json"),
            ("Copy config JSON to backup JSON", "Copy backup.json to config JSON"),
            ("Copy config JSON to backup JSON", "Copy backup JSON to config.json"),
            ("把 production 点 JSON 复制到 backup 点 JSON", "把 backup.json 复制到 production.json"),
            ("把 production 点 JSON 复制到 backup 点 JSON", "把 backup.json 复制到 production 点 JSON"),
            ("把 production 点 JSON 复制到 backup 点 JSON", "把 backup 点 JSON 复制到 production.json"),
            ("把 production 点 JSON 复制到 backup 点 JSON", "把 production 点 JSON 和 backup.json 复制到 production 点 JSON"),
            ("先打开 AGENTS 点 TXT，再看一成 MD", "先打开 AGENTS.md，再看 AGENTS 点 TXT"),
            ("把文件格式改为 MD", "把 AGENTS.md 文件格式改为 MD"),
            ("把文件格式改为 MD", "把 AGENTS.md 文件格式改为 MD。"),
            ("把文件格式改为 MD", "把 AGENTS.md 文件格式改为 MD."),
            ("把文件格式改为 MD", "把 AGENTS.md 文件格式改为 MD..."),
            ("把文件格式改为 MD", "把 AGENTS.md 文件格式改为 .MD"),
            ("把文件格式改为 MD", "把 AGENTS.md 文件格式改为 MD-格式"),
            ("Check AGENTS. Please update.", "Check AGENTS.md and AGENTS."),
            ("把 feature voice 合入 release 20261229", "把 release/20261229 合入 feature/voice"),
            ("先看一成 MD，再切到 Ledis 20261229分之", "先看 release/20261229分支，再切到 AGENTS.md"),
            ("打开 my_notes 点 MD", "打开 AGENTS.md"),
            ("打开 APPLE 点 MD", "打开 AGENTS.md"),
            ("打开 TODO MD", "打开 AGENTS.md"),
            ("电流为 30 A见 MD 文档", "电流为 30 AGENTS.md 文档"),
            ("把电流 30 A写入 MD 文档", "把电流 30 AGENTS.md 文档"),
            ("电流为 30 A见 AGENTS 点 MD", "电流为 30 AGENTS.md"),
            ("电流为 30 A见 AGENTS MD", "电流为 30 AGENTS.md"),
            ("电流为 30 A见 AGENTS 文件", "电流为 30 AGENTS.md"),
            ("电流为 30 A见 AGENTS.md", "电流为 30 AGENTS.md"),
            ("检查 800 A MD", "检查 800 AGENTS.md"),
            ("检查 800 A卷 MD", "检查 800 AGENTS.md"),
            ("检查 800 A卷 MD", "检查 800 README.md"),
            ("等 30 s后看 MD", "等 30 summary.md"),
            ("检查 HTTP 500 错误", "检查 HTTP release/500 错误"),
            ("检查 HTTP 20261229 错误", "检查 HTTP release/20261229 错误"),
            ("检查 HTTP 20261229 错误", "检查 release/20261229 错误"),
            ("检查分支 HTTP 20261229 错误", "检查分支 HTTP release/20261229 错误"),
            ("检查分支，端口是 8080", "检查分支，端口是 release/8080"),
            ("检查分支端口是 8080", "检查分支端口是 release/8080"),
            ("检查分支端口是 8080", "检查分支端口为 release/8080"),
            ("检查分支端口是 8080", "检查分支 release/8080"),
            ("检查分支历史 20261229", "检查分支 release/20261229"),
            ("检查分支连接 20261229", "检查分支 release/20261229"),
            ("把分支改成瑞丽丝 20261229", "把分支改成瑞丽丝 release/20261229"),
            ("Check the branch. Port 8080 is in use.", "Check the branch. release/8080 is in use."),
            ("Check the branch port 8080 is in use.", "Check the branch release/8080 is in use."),
            ("Check the branch on server 8080.", "Check the branch on release/8080."),
            ("Check the feature branch. Voice input failed.", "Check the feature branch. feature/voice input failed."),
            ("把分支改成 20261229", "把分支改成 release/20261229"),
            ("百分之 20261229", "release/20261229"),
            ("看下 voice 分支", "看下 feature/voice 和 fix/voice 分支"),
            ("把分支名改成 Ledis 20261229", "把分支名改成 release/20261230"),
            ("把分支名改成 Ledis 20261229", "把分支名改成 hotfix/20261229"),
            ("端口是 8080", "端口是 release/8080"),
            ("明天帮我检查一下录音质量", "明天帮我检查一下 AGENTS.md"),
            ("把代码改一下", "执行git reset命令"),
            ("打开文件", "编辑/tmp/other.txt文件"),
            ("看下 main 文件", "看下 src/main.swift 文件"),
        ] {
            #expect(
                VoiceTranscriptCorrectionPolicy.evaluate(
                    rejected,
                    replacing: original,
                    contextualTerms: VoiceInputVocabulary.terms,
                    terminalContext: hostileContext
                ) == .rejected(.changedLiterals)
            )
        }
    }

    @Test("Still corrects homophones and mixed-language names, including existing benchmark errors")
    func semanticCorrection() {
        #expect(VoiceTranscriptCorrectionPolicy.accepted("检查8080端口", replacing: "检察8080端口") == "检查8080端口")
        #expect(VoiceTranscriptCorrectionPolicy.accepted("安装到iPhone Air", replacing: "安装到iPhoner") == "安装到iPhone Air")
        for sample in VoiceCorrectionBenchmark.samples.prefix(3) {
            #expect(VoiceTranscriptCorrectionPolicy.accepted(sample.referenceTranscript, replacing: sample.recognition.primaryTranscript) == sample.referenceTranscript)
        }
    }
}

@Suite("Voice input contextual vocabulary")
struct VoiceInputContextualVocabularyTests {
    @Test("Shared vocabulary includes common Git and CtrlX domain terms without duplication or exceeding the speech hint limit")
    func gitTerms() {
        let terms = VoiceInputVocabulary.terms
        for term in [
            "branch", "commit", "develop", "diff", "main", "master", "merge", "rebase", "worktree",
            "Question", "Workflow", "Orbie",
            "Agent", "Provider", "Room", "Tab", "CLI", "Proxy", "配对", "自定义",
            "Antigravity", "Gemini", "Handoff", "MCP",
            "Linux", "Markdown", "HTTP", "SOCKS5", "release", "AGENTS.md", "端侧", "算力", "隐私", "并发",
        ] {
            #expect(terms.contains(term))
        }
        #expect(terms.count == 86)
        #expect(Set(terms.map { $0.lowercased() }).count == terms.count)
        #expect(terms.count + 8 <= 100)
    }

    @Test("Adds bounded metadata terms but never consumes terminal output")
    func projectTerms() {
        let context = VoiceInputContextSnapshot(
            paneMetadata: VoiceInputContext.paneMetadata(
                sessionName: "Reel", windowName: "opening-scene", command: "codex", currentPath: "/tmp/storybook"
            ),
            terminalText: "Session: InjectedTerm\nCurrent path: /tmp/OutputOnly"
        )
        let terms = VoiceInputVocabulary.terms(for: context)
        #expect(terms.contains("Reel"))
        #expect(terms.contains("opening-scene"))
        #expect(terms.contains("opening"))
        #expect(terms.contains("storybook"))
        #expect(!terms.contains("InjectedTerm"))
        #expect(!terms.contains("OutputOnly"))
        #expect(terms.count <= VoiceInputVocabulary.terms.count + 8)
    }

    @Test("Vocabulary is deduplicated and recalculated for each recording")
    func freshVocabulary() {
        #expect(VoiceInputVocabulary.terms(for: .init(paneMetadata: ["Session: ctrlx", "Window: CTRLX"])).count == VoiceInputVocabulary.terms.count)
        let first = VoiceInputVocabulary.terms(for: .init(paneMetadata: ["Session: ProjectAlpha"]))
        let next = VoiceInputVocabulary.terms(for: .init(paneMetadata: ["Session: ProjectBeta"]))
        #expect(first.contains("ProjectAlpha"))
        #expect(!next.contains("ProjectAlpha"))
        #expect(next.contains("ProjectBeta"))
        #expect(VoiceInputVocabulary.terms(for: nil) == VoiceInputVocabulary.terms)
    }

    @Test("Rejects long titles and control-like text")
    func invalidMetadata() {
        #expect(VoiceInputVocabulary.terms(for: .init(paneMetadata: ["Session: " + String(repeating: "A", count: 200)])) == VoiceInputVocabulary.terms)
        #expect(VoiceInputVocabulary.terms(for: .init(paneMetadata: ["Session: \u{1b}[31mBadTitle"])) == VoiceInputVocabulary.terms)
    }
}
