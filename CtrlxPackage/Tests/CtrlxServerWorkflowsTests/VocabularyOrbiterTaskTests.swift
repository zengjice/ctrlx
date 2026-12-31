import CtrlxCore
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct VocabularyOrbiterTaskTests {
    @Test
    func confirmedAliasesAndOriginalSpellingsDefineTheAcceptedResult() throws {
        let input = VocabularyOrbiterInput(sourceID: "selection", projectDirectory: "/project/./", terms: ["Orbie", "欧比", "Orbie", "tmux"], aliases: ["欧比": "Orbie"])
        let proposal = VocabularyCollection(sourceID: "selection", kind: .explicitCollection, projectDirectory: "/project", words: [.init(term: "tmux", originalTerms: ["tmux"]), .init(term: "Orbie", originalTerms: ["欧比", "Orbie"], aliases: ["欧比"])])
        try input.validate(proposal)
        var altered = proposal
        altered.words[1].aliases.append("绘画")
        #expect(throws: VocabularyError.self) { try input.validate(altered) }
        altered = proposal
        altered.words[1].originalTerms = ["Orbie"]
        #expect(throws: VocabularyError.self) { try input.validate(altered) }
    }

    @Test
    func invalidInputIsRejectedBeforeCreatingAnAgent() throws {
        let invalid: [VocabularyOrbiterInput] = [
            .init(sourceID: "empty", terms: []),
            .init(sourceID: "too-many", terms: Array(repeating: "Word", count: 65)),
            .init(sourceID: "controls", terms: ["line\nbreak"]),
            .init(sourceID: "bad-scope", projectDirectory: "relative", terms: ["Word"]),
            .init(sourceID: "unprovided", terms: ["Word"], aliases: ["Other": "Word"]),
            .init(sourceID: "cycle", terms: ["A", "B"], aliases: ["A": "B", "B": "A"]),
        ]
        for value in invalid {
            #expect(throws: VocabularyError.self) { try value.expectedCollection() }
        }
    }

    @Test
    func inputDefaultsAndLegacyCreationRecordsRemainReadable() throws {
        let input = try JSONDecoder().decode(VocabularyOrbiterInput.self, from: Data(#"{"sourceID":"selection","terms":["Orbie"]}"#.utf8))
        #expect(input.kind == .explicitCollection && input.aliases.isEmpty)
        let creation = OrbiterCreation(id: UUID(), title: "Existing", directory: "/project", pluginID: "codex", providerID: nil, forkSource: nil)
        let data = try JSONEncoder().encode(creation)
        #expect(!String(decoding: data, as: UTF8.self).contains("vocabularyTask"))
        #expect(try JSONDecoder().decode(OrbiterCreation.self, from: data) == creation)
    }
}
