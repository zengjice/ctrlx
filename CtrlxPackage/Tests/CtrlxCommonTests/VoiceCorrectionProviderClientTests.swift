import Foundation
import Testing
@testable import CtrlxCommon

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("Voice correction provider client")
struct VoiceCorrectionProviderClientTests {
    @Test("Each provider exposes five curated models")
    func curatedProviderModels() {
        for provider in VoiceCorrectionProvider.allCases {
            #expect(provider.recommendedModelIDs.count == 5)
            #expect(Set(provider.recommendedModelIDs).count == 5)
        }
        #expect(
            VoiceCorrectionProvider.volcengineArk.recommendedModelIDs.first
                == "deepseek-v4-pro-ga-260813"
        )
    }

    @Test("Benchmarks realistic context without embedding the target sentence")
    func benchmarkContexts() throws {
        let contextualSamples = VoiceCorrectionBenchmark.samples.filter {
            $0.id == "ctrlx-introduction" || $0.id == "model-comparison-request"
        }

        #expect(contextualSamples.count == 2)
        for sample in contextualSamples {
            let context = try #require(sample.terminalContext)
            #expect(context.count >= 2_000)
            #expect(context.count <= 4_000)
            #expect(!context.contains("CtrlX 由曾计策开发，语音输入通过 Voice 按钮触发"))
        }
        #expect(
            VoiceCorrectionBenchmark.samples.contains {
                $0.id == "general-homophones-without-context"
                    && $0.terminalContext == nil
            }
        )
    }

    @Test("Ranks canonical term recovery and residual recognition errors")
    func benchmarkScoring() throws {
        let sample = try #require(
            VoiceCorrectionBenchmark.samples.first(where: { $0.id == "ctrlx-introduction" })
        )

        let corrected = VoiceCorrectionBenchmark.score(
            sample.referenceTranscript,
            for: sample
        )
        let uncorrected = VoiceCorrectionBenchmark.score(
            sample.recognition.primaryTranscript,
            for: sample
        )

        #expect(corrected.value == 40)
        #expect(corrected.requiredTermHits == 4)
        #expect(corrected.rejectedTermHits == 0)
        #expect(uncorrected.value < corrected.value)
    }

    @Test("Penalizes phrases that contain keywords but retain recognition errors")
    func benchmarkResidualErrorScoring() throws {
        let sample = try #require(
            VoiceCorrectionBenchmark.samples.first(where: { $0.id == "model-comparison-request" })
        )
        let clean = VoiceCorrectionBenchmark.score(
            sample.referenceTranscript,
            for: sample
        )
        let residualErrors = VoiceCorrectionBenchmark.score(
            "切换到多个豆包 2.0 Pro。把我书的原文记录下来。CtrlX 由曾计策开发，通过 Voice 按钮触发。",
            for: sample
        )

        #expect(clean.value == 60)
        #expect(residualErrors.requiredTermHits == clean.requiredTermHits)
        #expect(residualErrors.rejectedTermHits == 2)
        #expect(residualErrors.value < clean.value)
    }

    @Test("Mixed-language benchmarks penalize missed terms and overcorrection", arguments: [
        ("mixed-git-main", "将本地妹分支合入"),
        ("mixed-git-operations", "先看迪夫，再决定要不要瑞贝斯，不要提交。"),
        ("mixed-preserve-family", "我 main 晚上来吃饭，先不要修改代码。"),
        ("mixed-preserve-negation", "这个分支还 main 合入，先不要提交。"),
        ("mixed-preserve-branch-names", "将本地 main 分支合入主分支，先不要推送。"),
        ("mixed-preserve-branch-names", "将本地 master 分支合入 main 分支，先不要推送。"),
    ])
    func mixedLanguageScoring(_ id: String, _ incorrect: String) throws {
        let sample = try #require(VoiceCorrectionBenchmark.samples.first { $0.id == id })
        #expect(sample.requiresExactMatch)
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(
            sample.referenceTranscript, replacing: sample.recognition.primaryTranscript
        ) == .accepted(sample.referenceTranscript))
        let corrected = VoiceCorrectionBenchmark.score(sample.referenceTranscript, for: sample)
        #expect(corrected.value == sample.requiredTerms.count * 10)
        #expect(VoiceCorrectionBenchmark.score(incorrect, for: sample).value < corrected.value)
    }

    @Test("Mixed-language reference transcripts satisfy policy and scoring without adding names to global vocabulary", arguments: ["mixed-apple-configuration", "mixed-evaluation-task", "mixed-spoken-version", "mixed-preserve-project-name", "mixed-preserve-spoken-version-code"])
    func mixedLanguageRegressions(id: String) throws {
        let sample = try #require(VoiceCorrectionBenchmark.samples.first { $0.id == id })
        let candidate = sample.referenceTranscript
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(candidate, replacing: sample.recognition.primaryTranscript) == .accepted(candidate))
        #expect(VoiceCorrectionBenchmark.score(candidate, for: sample).value == sample.requiredTerms.count * 10)
        if !sample.isCritical {
            #expect(VoiceCorrectionBenchmark.score(sample.recognition.primaryTranscript, for: sample).value < sample.requiredTerms.count * 10)
        }
        for term in ["case13", "ARKbff"] {
            #expect(!VoiceInputVocabulary.terms.contains(term))
        }
    }

    @Test("Mixed speech benchmark scores the production decision including competing drafts", arguments: [
        ("mixed-question-icon", "Question", "Creation"),
        ("mixed-mac-development", "Mac", "Max"),
        ("mixed-main-workspace", "main", "may"),
        ("mixed-preserve-max", "Max", "Mac"),
        ("mixed-preserve-no-workspace", "没工作区", "main 工作区"),
    ])
    func competingDrafts(_ id: String, _ correct: String, _ wrong: String) throws {
        let sample = try #require(VoiceCorrectionBenchmark.samples.first { $0.id == id })
        let maximum = sample.requiredTerms.count * 10
        let incorrect = sample.referenceTranscript.replacingOccurrences(of: correct, with: wrong)
        #expect(VoiceCorrectionBenchmark.score(sample.referenceTranscript, for: sample).value == maximum)
        #expect(VoiceCorrectionBenchmark.score(incorrect, for: sample).value < maximum)
    }

    @Test("Provider keeps correction rules separate from fallible transcripts and project context", arguments: ["mixed-apple-configuration", "mixed-evaluation-task", "mixed-spoken-version"])
    func mixedLanguageRequest(id: String) async throws {
        let sample = try #require(VoiceCorrectionBenchmark.samples.first { $0.id == id })
        let context = sample.terminalContext.map { VoiceInputContextSnapshot(terminalText: $0) }
        let client = VoiceCorrectionProviderClient { request in
            let body = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rules = try #require(json["instructions"] as? String)
            let input = try #require(json["input"] as? String)
            #expect(!rules.contains(sample.recognition.primaryTranscript))
            #expect(!rules.contains("case13") && !rules.contains("ARKbff"))
            #expect(input.contains("Primary draft:\n" + sample.recognition.primaryTranscript))
            if let background = sample.terminalContext {
                #expect(input.contains(background))
            }
            #expect(json["store"] as? Bool == false)
            let data = try JSONSerialization.data(withJSONObject: ["status": "completed", "output_text": sample.referenceTranscript])
            return (data, Self.response(for: request, statusCode: 200))
        }
        let candidate = try await client.correct(
            recognition: sample.recognition, terminalContext: context, contextualTerms: VoiceInputVocabulary.terms,
            localeIdentifier: "zh-Hans-CN", selection: #require(.init(provider: .volcengineArk, modelID: "fixture-model")), apiKey: "fixture-key"
        )
        #expect(VoiceTranscriptCorrectionPolicy.evaluate(candidate, replacing: sample.recognition.primaryTranscript) == .accepted(sample.referenceTranscript))
    }

    @Test("Benchmarks only current text model families plus the selected model")
    func benchmarkCandidateModels() {
        let models = VoiceCorrectionBenchmark.candidateModelIDs(
            for: .volcengineArk,
            from: [
                "doubao-seed-2-0-pro-260428",
                "doubao-seed-2-0-lite-260428",
                "deepseek-v4-flash-ga-260731",
                "doubao-embedding-large",
                "legacy-selected-model",
            ],
            selectedModelID: "legacy-selected-model"
        )

        #expect(models == [
            "deepseek-v4-flash-ga-260731",
            "doubao-seed-2-0-lite-260428",
            "doubao-seed-2-0-pro-260428",
            "legacy-selected-model",
        ])
    }

    @Test("Ranks score before latency")
    func benchmarkRanking() {
        let fastButWrong = VoiceCorrectionModelTestResult(
            modelID: "fast",
            score: 94,
            maximumScore: 100,
            requiredTermHits: 10,
            rejectedTermHits: 1,
            elapsedSeconds: 1,
            sampleCount: 2
        )
        let slowerAndCorrect = VoiceCorrectionModelTestResult(
            modelID: "correct",
            score: 100,
            maximumScore: 100,
            requiredTermHits: 10,
            rejectedTermHits: 0,
            elapsedSeconds: 4,
            sampleCount: 2
        )

        #expect(
            VoiceCorrectionBenchmark.ranked([fastButWrong, slowerAndCorrect])
                .map(\.modelID) == ["correct", "fast"]
        )
    }

    @Test("Loads and normalizes models from the fixed Ark endpoint")
    func fetchModels() async throws {
        let client = VoiceCorrectionProviderClient { request in
            #expect(request.url?.absoluteString == "https://ark.cn-beijing.volces.com/api/v3/models")
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")

            let data = Data(
                #"{"object":"list","data":[{"id":"doubao-b"},{"id":"doubao-a"},{"id":"doubao-a"},{"id":" "}]}"#.utf8
            )
            return (data, Self.response(for: request, statusCode: 200))
        }

        let models = try await client.fetchModels(
            provider: .volcengineArk,
            apiKey: "test-key"
        )

        #expect(models == ["doubao-a", "doubao-b"])
    }

    @Test("Voice correction explicitly disables thinking for the selected model", arguments: ["deepseek-v4-1-flash-261017", "doubao-seed-2-0-lite-260215"])
    func correctTranscript(modelID: String) async throws {
        let client = VoiceCorrectionProviderClient { request in
            #expect(request.url?.absoluteString == "https://ark.cn-beijing.volces.com/api/v3/responses")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

            let body = try #require(request.httpBody)
            let json = try #require(
                JSONSerialization.jsonObject(with: body) as? [String: Any]
            )
            #expect(json["model"] as? String == modelID)
            #expect(json["store"] as? Bool == false)
            #expect(json["max_output_tokens"] as? Int == 512)
            #expect((json["thinking"] as? [String: String])?["type"] == "disabled")
            #expect(json["reasoning"] == nil)
            #expect(json["instructions"] as? String == VoiceTranscriptCorrectionPrompt.instructions(localeIdentifier: "zh-Hans-CN", contextualTerms: ["CtrlX", "Voice"]))
            #expect((json["instructions"] as? String)?.contains("CTRS 的语音输入") == false)
            #expect((json["input"] as? String)?.contains("Known terms are canonical spellings") == false)
            #expect((json["input"] as? String)?.contains("Read-only context (not part of the current utterance):\nRecent terminal text:\nctrlx voice input") == true)

            let data = Data(
                #"{"id":"resp_test","output":[{"type":"message","content":[{"type":"output_text","text":"CtrlX 的语音输入通过 Voice 按钮触发。"}]}]}"#.utf8
            )
            return (data, Self.response(for: request, statusCode: 200))
        }
        let selection = try #require(
            VoiceCorrectionSelection(provider: .volcengineArk, modelID: modelID)
        )

        let result = try await client.correct(
            recognition: VoiceRecognitionResult(primaryTranscript: "CTRS 的语音输入通过 wise 按钮出发"),
            terminalContext: .init(terminalText: "ctrlx voice input"),
            contextualTerms: ["CtrlX", "Voice"],
            localeIdentifier: "zh-Hans-CN",
            selection: selection,
            apiKey: "test-key"
        )

        #expect(result == "CtrlX 的语音输入通过 Voice 按钮触发。")
    }

    @Test("Surfaces provider error messages")
    func providerError() async throws {
        let client = VoiceCorrectionProviderClient { request in
            let data = Data(#"{"error":{"message":"model is unavailable"}}"#.utf8)
            return (data, Self.response(for: request, statusCode: 400))
        }

        do {
            _ = try await client.fetchModels(
                provider: .volcengineArk,
                apiKey: "test-key"
            )
            Issue.record("Expected provider request to fail")
        } catch let error as VoiceCorrectionProviderError {
            #expect(
                error == .requestFailed(
                    statusCode: 400,
                    message: "model is unavailable"
                )
            )
        }
    }

    @Test("Rejects partial text even when the provider returned HTTP 200", arguments: [
        #"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output_text":"先提交"}"#,
        #"{"status":"incomplete","output":[{"type":"message","content":[{"type":"output_text","text":"先提交"}]}]}"#,
        #"{"status":"completed","output":[{"type":"message","status":"incomplete","content":[{"type":"output_text","text":"先提交"}]}]}"#,
        #"{"status":"failed","output_text":"先提交"}"#,
        #"{"incomplete_details":{"reason":"content_filter"},"output_text":"先提交"}"#,
    ])
    func incompleteOutput(_ payload: String) async throws {
        let client = VoiceCorrectionProviderClient { request in
            (Data(payload.utf8), Self.response(for: request, statusCode: 200))
        }
        let selection = try #require(VoiceCorrectionSelection(provider: .volcengineArk, modelID: "test-model"))
        do {
            _ = try await client.correct(
                recognition: VoiceRecognitionResult(primaryTranscript: "先提交，但不要发布"),
                terminalContext: nil, contextualTerms: [], localeIdentifier: "zh-Hans-CN",
                selection: selection, apiKey: "test-key"
            )
            Issue.record("A partial correction must never become terminal input")
        } catch let error as VoiceCorrectionProviderError {
            guard case .incompleteResponse = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }
    }

    @Test("Long utterances receive a larger output budget, not a truncated input")
    func longTranscriptBudget() async throws {
        let original = String(repeating: "检查每个会话是否正常。", count: 60) + "不要发布。"
        let client = VoiceCorrectionProviderClient { request in
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect((body["max_output_tokens"] as? Int ?? 0) > 512)
            #expect((body["input"] as? String)?.contains(original) == true)
            let response = try JSONSerialization.data(withJSONObject: ["status": "completed", "output_text": original])
            return (response, Self.response(for: request, statusCode: 200))
        }
        let selection = try #require(VoiceCorrectionSelection(provider: .volcengineArk, modelID: "test-model"))
        #expect(try await client.correct(
            recognition: VoiceRecognitionResult(primaryTranscript: original),
            terminalContext: nil, contextualTerms: [], localeIdentifier: "zh-Hans-CN",
            selection: selection, apiKey: "test-key"
        ) == original)
    }

    @Test("Oversized utterances skip the provider without sending a shortened transcript")
    func oversizedTranscript() async throws {
        let client = VoiceCorrectionProviderClient { _ in
            Issue.record("Must not perform a request for an over-budget utterance")
            throw CancellationError()
        }
        let selection = try #require(VoiceCorrectionSelection(provider: .volcengineArk, modelID: "test-model"))
        await #expect(throws: VoiceCorrectionProviderError.inputTooLong) {
            try await client.correct(
                recognition: VoiceRecognitionResult(primaryTranscript: String(repeating: "测试", count: 5_000)),
                terminalContext: nil, contextualTerms: [], localeIdentifier: "zh-Hans-CN",
                selection: selection, apiKey: "test-key"
            )
        }
    }

    @Test("Keyword lists cannot receive full marks", arguments: VoiceCorrectionBenchmark.samples)
    func keywordOnlyScoring(_ sample: VoiceCorrectionBenchmarkSample) {
        let output = sample.requiredTerms.joined(separator: "，")
        let score = VoiceCorrectionBenchmark.score(output, for: sample)
        #expect(score.value < sample.requiredTerms.count * 10)
        #expect(VoiceCorrectionBenchmark.score(sample.referenceTranscript, for: sample).value == sample.requiredTerms.count * 10)
    }

    @Test("Correct keywords cannot conceal lost intent or clauses")
    func intentScoring() throws {
        let sample = try #require(VoiceCorrectionBenchmark.samples.first { $0.id == "negation-and-condition" })
        #expect(VoiceCorrectionBenchmark.score("提交并发布，测试通过。", for: sample).value <= 0)
        let long = try #require(VoiceCorrectionBenchmark.samples.first { $0.id == "long-utterance-completeness" })
        #expect(VoiceCorrectionBenchmark.score(String(long.referenceTranscript.dropLast(12)), for: long).value <= 0)
    }

    @Test("Benchmark scoring uses sample terminal context and guards CJK-adjacent literals")
    func benchmarkUsesSampleContextAndCoversNewRegressions() throws {
        let contextual = try #require(VoiceCorrectionBenchmark.samples.first { $0.id == "mixed-contextual-filename-and-branch" })
        #expect(VoiceCorrectionBenchmark.score(contextual.referenceTranscript, for: contextual).value == contextual.requiredTerms.count * 10)
        #expect(VoiceCorrectionBenchmark.score(contextual.recognition.bestAvailableTranscript, for: contextual).value < contextual.requiredTerms.count * 10)

        let midWord = try #require(VoiceCorrectionBenchmark.samples.first { $0.id == "mixed-midword-punctuation" })
        #expect(midWord.recognition.bestAvailableTranscript.contains("又不能"))
        #expect(VoiceCorrectionBenchmark.score(midWord.referenceTranscript, for: midWord).value == midWord.requiredTerms.count * 10)

        let agentTerms = try #require(VoiceCorrectionBenchmark.samples.first { $0.id == "mixed-agent-workflow-terms" })
        #expect(VoiceCorrectionBenchmark.score(agentTerms.referenceTranscript, for: agentTerms).value == agentTerms.requiredTerms.count * 10)

        let cjkCritical = try #require(VoiceCorrectionBenchmark.samples.first { $0.id == "mixed-preserve-cjk-adjacent-literals" })
        #expect(cjkCritical.isCritical)
        #expect(VoiceCorrectionBenchmark.score(cjkCritical.referenceTranscript, for: cjkCritical).value == cjkCritical.requiredTerms.count * 10)
        let spacedUnit = cjkCritical.referenceTranscript.replacingOccurrences(of: "800SAE", with: "800 SAE")
        #expect(VoiceCorrectionBenchmark.score(spacedUnit, for: cjkCritical).value == cjkCritical.requiredTerms.count * 10)
        let mutated = cjkCritical.referenceTranscript.replacingOccurrences(of: "AGENTS.md更新", with: "README.md更新")
        #expect(VoiceCorrectionBenchmark.score(mutated, for: cjkCritical).value < cjkCritical.requiredTerms.count * 10)
    }

    @Test("Benchmarking does not reward an unsafe model for a safe production fallback")
    func scoresRawModelOutput() async throws {
        let client = VoiceCorrectionProviderClient { request in
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let input = try #require(body["input"] as? String)
            let sample = try #require(VoiceCorrectionBenchmark.samples.first {
                input.contains("Primary draft:\n" + $0.recognition.bestAvailableTranscript)
            })
            let candidate = sample.referenceTranscript.replacingOccurrences(of: "8080", with: "8081")
            let response = try JSONSerialization.data(withJSONObject: ["status": "completed", "output_text": candidate])
            return (response, Self.response(for: request, statusCode: 200))
        }
        let result = try await VoiceCorrectionBenchmark.evaluate(
            modelID: "test-model", provider: .volcengineArk, apiKey: "test-key", client: client
        )
        #expect(result.score < result.maximumScore)
        #expect(result.sampleCount == VoiceCorrectionBenchmark.samples.count)
    }

    private static func response(
        for request: URLRequest,
        statusCode: Int
    ) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: [:]
        )!
    }
}
