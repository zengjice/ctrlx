import Foundation
import Testing
@testable import CtrlxCommon

struct PersonalVocabularyTests {
    private func batch(_ words: [VocabularyCollection.Word], source: String = "selected-1", project: String? = nil) -> VocabularyCollection {
        .init(sourceID: source, kind: .acceptanceTest, projectDirectory: project, words: words)
    }

    @Test
    func mergePreservesOriginalsAndRepeatDoesNotGrow() throws {
        let first = batch([
            .init(term: "CtrlX", originalTerms: ["CtrlX", "ctrlx", "Ctrl-X"], aliases: ["ctrlx", "Ctrl-X"]),
            .init(term: "Orbie", originalTerms: ["Orbie", "欧比"], aliases: ["欧比"]),
            .init(term: "Orbiter", originalTerms: ["Orbiter"]),
            .init(term: "tmux", originalTerms: ["tmux"]),
            .init(term: "会话", originalTerms: ["会话"]),
        ])
        let second = batch([.init(term: "orbie", originalTerms: ["欧比"], aliases: ["欧比"]), .init(term: "SwiftTerm", originalTerms: ["SwiftTerm", "SwiftTerm"])], source: "selected-2")
        let a = try PersonalVocabulary().merging(first)
        let b = try a.merging(second)
        let c = try b.merging(second)
        let counts: [Int] = [a.entries.count, b.entries.count, c.entries.count]
        #expect(counts == [5, 6, 6])
        #expect(c == b)
        #expect(c.entries[0].sources[0].originalTerms == ["CtrlX", "ctrlx", "Ctrl-X"])
        #expect(c.entries[1].term == "Orbie" && c.entries[1].sources.count == 2)
        #expect(c.entries[1].sources[0].kind == .acceptanceTest)
        #expect(!c.entries.flatMap(\.aliases).contains("绘画"))
    }

    @Test
    func conflictsAndInvalidInputFailBeforeMutating() throws {
        let original = try PersonalVocabulary().merging(batch([.init(term: "Orbie", originalTerms: ["欧比"], aliases: ["欧比"])]))
        #expect(throws: VocabularyError.self) { try original.merging(batch([.init(term: "Other", originalTerms: ["欧比"], aliases: ["欧比"])])) }
        #expect(throws: VocabularyError.self) { try original.merging(batch([.init(term: "\nwrong", originalTerms: ["wrong"])])) }
        #expect(throws: VocabularyError.self) { try original.merging(batch([.init(term: "wrong", originalTerms: [])])) }
        #expect(throws: VocabularyError.self) { try original.merging(batch([.init(term: "word", originalTerms: ["word"])], project: "relative/path")) }
        #expect(original.entries.count == 1)
    }

    @Test
    func snapshotHonorsProjectBoundaryAndLimits() throws {
        var saved = try PersonalVocabulary().merging(batch([.init(term: "SharedToken", originalTerms: ["SharedToken"])]))
        saved = try saved.merging(batch([.init(term: "ProjectToken", originalTerms: ["项目词"], aliases: ["项目词"])], project: "/work/project/./"))
        let matching = VoiceInputVocabulary.snapshot(context: .init(paneMetadata: ["Current path: /work/project/src"]), personal: saved)
        #expect(matching.terms.first == "ProjectToken")
        #expect(matching.aliasHints == ["项目词 → ProjectToken"])
        for path in ["/work/project-other", "/work/other"] {
            let other = VoiceInputVocabulary.snapshot(context: .init(paneMetadata: ["Current path: \(path)"]), personal: saved)
            #expect(!other.terms.contains("ProjectToken") && other.terms.contains("SharedToken"))
        }
        #expect(!VoiceInputVocabulary.snapshot(context: nil, personal: saved).terms.contains("ProjectToken"))
        for batchID in 0..<3 {
            saved = try saved.merging(batch((0..<64).map { .init(term: "Term\(batchID)-\($0)", originalTerms: ["Term\(batchID)-\($0)"]) }, source: "batch-\(batchID)"))
        }
        #expect(VoiceInputVocabulary.snapshot(context: nil, personal: saved).terms.count == 100)
    }

    @Test
    func persistedUpdatesAreAtomicAndCorruptionIsNotOverwritten() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("vocabulary.json")
        let client = PersonalVocabularyClient.fileBacked(url: url)
        #expect(try await client.read().entries.isEmpty)
        let request = batch([.init(term: "Orbie", originalTerms: ["Orbie", "欧比"], aliases: ["欧比"])])
        let saved = try await client.apply(request)
        let data = try Data(contentsOf: url)
        #expect(try await client.apply(request) == saved)
        #expect(try Data(contentsOf: url) == data)
        #expect(try await PersonalVocabularyClient.fileBacked(url: url).read() == saved)
        let corrupt = Data("not JSON".utf8)
        try corrupt.write(to: url)
        await #expect(throws: (any Error).self) { try await client.apply(request) }
        #expect(try Data(contentsOf: url) == corrupt)
    }
}
