import Foundation
import Testing
@testable import CodexPluginCore

struct CodexStartupUpdateTests {
    private let prompt = """
      Update available · 0.175.0 → 0.176.0
      Release notes: https://github.com/openai/codex/releases/latest

    › 1. Update now (runs `npm install -g @openai/codex`)
      2. Skip
      3. Skip until next version

      enter continue · esc skip
    """

    @Test(arguments: [28, 80], [1, 2, 3])
    func completeMenuRecognizesWrappingAndAnyHighlightedOption(width: Int, selected: Int) {
        var text = prompt.replacingOccurrences(of: "› 1.", with: "  1.")
        text = text.replacingOccurrences(of: "  \(selected).", with: "› \(selected).")
        let lines = text.components(separatedBy: "\n").flatMap { line -> [String] in
            let characters = Array(line)
            return characters.isEmpty ? [""] : stride(from: 0, to: characters.count, by: width).map {
                String(characters[$0..<min($0 + width, characters.count)])
            }
        }
        #expect(CodexPluginCore().isSkippableStartupUpdate(lines))
        #expect(!CodexPluginCore(distribution: .traex).isSkippableStartupUpdate(lines))
    }

    @Test(arguments: ["login", "permission", "draft", "partial", "footer", "release-url", "option-order"])
    func otherDialogsHistoryAndIncompleteMenusRemainManual(kind: String) {
        let text: String
        switch kind {
        case "login": text = "Please sign in again.\n2. Skip\n3. Skip until next version"
        case "permission": text = "Run this command?\n1. Update now\n2. Skip"
        case "draft": text = prompt + "\n› Explain the update prompt above"
        case "partial": text = prompt.replacingOccurrences(of: "3. Skip until next version", with: "")
        case "footer": text = prompt.replacingOccurrences(of: "enter continue · esc skip", with: "enter continue")
        case "release-url": text = prompt.replacingOccurrences(of: "/openai/codex/", with: "/another/project/")
        default: text = prompt.replacingOccurrences(of: "2. Skip", with: "2. Update now")
        }
        #expect(!CodexPluginCore().isSkippableStartupUpdate(text.components(separatedBy: "\n")))
    }
}
