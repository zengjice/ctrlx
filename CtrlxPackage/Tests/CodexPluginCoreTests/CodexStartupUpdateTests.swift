import CtrlxPluginProtocol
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
        #expect(!accepts(args + ["--model", "--remote=unix:///other"]))
        #expect(!accepts(args + ["--model", "--cloud"]))
        #expect(!accepts(args + ["-c", "--remote=unix:///other"]))
        #expect(!accepts(args + ["--model=--remote=unix:///other"]))
    }

    @Test("Codex validates fresh launch, Native Fork, provider/telemetry flags, and excludes Traex")
    func trustValidatesFreshAndForkLaunches() {
        let id = UUID().uuidString, other = UUID().uuidString, path = "/Users/dev/project"
        let codex = CodexPluginCore()
        let traex = CodexPluginCore(distribution: .traex)
        func check(_ arguments: [String], mode: AgentFolderTrustLaunchMode, directory: String = path, core: CodexPluginCore = codex) -> Bool {
            core.isFolderTrustLaunch(.init(executable: "/bin/codex", arguments: arguments), mode: mode, directory: directory)
        }

        // Fresh interactive launches with provider, telemetry, model, and matching -C/--cd.
        #expect(check(["--dangerously-bypass-hook-trust", "--no-daemon", "-c", "otel.exporter=otlp-http", "-c", "model=gpt-5.4", "-c", "model_provider=custom"], mode: .fresh))
        #expect(check(["-C", path, "--no-daemon"], mode: .fresh))
        #expect(check(["--cd=/tmp/demo", "--no-daemon"], mode: .fresh, directory: "/private/tmp/demo"))
        #expect(check([], mode: .fresh))

        // Native Fork launches require exact expected source UUID and directory.
        #expect(check(["fork", id, "-C", path, "-c", "model=gpt-5.4", "--dangerously-bypass-hook-trust", "--no-daemon"], mode: .fork(conversationID: id)))
        #expect(!check(["fork", other, "-C", path], mode: .fork(conversationID: id)))
        #expect(!check(["fork", id, "-C", path + "/other"], mode: .fork(conversationID: id)))
        #expect(!check(["fork", id, "-C", path, "--remote", "unix:///other"], mode: .fork(conversationID: id)))
        #expect(!check(["fork", id, "-C", path, "-C", "/other"], mode: .fork(conversationID: id)))
        #expect(!check(["fork", id, "-C", path, "--model", "--remote=unix:///other"], mode: .fork(conversationID: id)))

        // Fresh launch rejects resume/fork/exec/login subcommands, prompts, --remote, --cloud, mismatched -C, swallowed flags, and unknown flags.
        for bad in [
            ["resume", id, "-C", path],
            ["fork", id, "-C", path],
            ["exec", "ls"],
            ["login"],
            ["mcp"],
            ["app-server"],
            ["Do this task"],
            ["--", "exec"],
            ["--remote", "unix:///other"],
            ["--remote=unix:///other"],
            ["--cloud"],
            ["-C", path + "/other"],
            ["--cd=/other"],
            ["-C/other"],
            ["--model", "--remote=unix:///other"],
            ["--model", "--cloud"],
            ["-m", "-C", "/other"],
            ["-c", "--remote=unix:///other"],
            ["-c", "not-a-key-value"],
            ["--model=--remote=unix:///other"],
            ["--unknown-flag"],
        ] {
            #expect(!check(bad, mode: .fresh))
        }

        // Traex remains excluded for all modes.
        #expect(!check(["--no-daemon"], mode: .fresh, core: traex))
        #expect(!check(["fork", id, "-C", path], mode: .fork(conversationID: id), core: traex))
        #expect(!check(["resume", id, "-C", path], mode: .resume(conversationID: id), core: traex))
    }
}
