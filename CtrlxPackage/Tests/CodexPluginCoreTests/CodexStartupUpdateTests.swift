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

    @Test(arguments: ["selected", "wrong-folder", "truncated", "different-spacing", "other-choice", "no-selection", "warning", "option", "footer", "history", "draft"])
    func onlyCompleteFolderAccessWithTheExactPathAndTrustSelected(kind: String) {
        let path = "/Users/Test User/.ctrlx/agents/main"
        let menu = """
          Folder access
          \(path)

          Trust this folder? Codex can read, edit, and run files here, subject to your
          permission settings. Folder settings can run code automatically, even without
          a model request. Continue only if you trust these files. Your trust decision
          will be saved.

        › 1. Trust and continue
          2. Back to Agent Command Center

          enter continue · esc back · ⌃c quit
        """
        let text = switch kind {
        case "wrong-folder": menu.replacingOccurrences(of: path, with: path + "/project")
        case "truncated": menu.replacingOccurrences(of: path, with: "…/.ctrlx/agents/main")
        case "different-spacing": menu.replacingOccurrences(of: "Test User", with: "TestUser")
        case "other-choice": menu.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "› 2.")
        case "no-selection": menu.replacingOccurrences(of: "› 1.", with: "  1.")
        case "warning": menu.replacingOccurrences(of: "Your trust decision", with: "")
        case "option": menu.replacingOccurrences(of: "2. Back", with: "2. Continue")
        case "footer": menu.replacingOccurrences(of: "⌃c quit", with: "")
        case "history": "Previous response\n" + menu
        case "draft": menu + "\n› Please continue"
        default: menu
        }
        #expect((text == menu) == (kind == "selected"))
        let lines = text.components(separatedBy: "\n")
        #expect(CodexPluginCore().isStartupFolderTrust(lines, directory: path) == (kind == "selected"))
        #expect(!CodexPluginCore(distribution: .traex).isStartupFolderTrust(lines, directory: path))
        #expect(!CodexPluginCore().isSkippableStartupUpdate(lines))
    }

    @Test
    func trustRequiresTheOriginalLocalResumeCommand() {
        let id = UUID().uuidString, path = "/project"
        let args = ["resume", id, "-C", path]
        func accepts(_ arguments: [String]) -> Bool {
            CodexPluginCore().isFolderTrustResume(.init(executable: "/bin/codex", arguments: arguments), conversationID: id, directory: path)
        }
        #expect(accepts(args + ["--no-daemon", "-c", "model=custom"]))
        #expect(!accepts(["fork", id, "-C", path]))
        #expect(!accepts(["resume", UUID().uuidString, "-C", path]))
        #expect(!accepts(["resume", id, "-C", path + "/other"]))
        #expect(!accepts(["--remote", "unix:///other"] + args))
        #expect(!accepts(args + ["--remote=unix:///other"]))
        #expect(!accepts(args + ["--cd=/other"]))
        #expect(!accepts(args + ["-C", "/other"]))
    }
}
