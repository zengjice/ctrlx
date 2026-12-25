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

    @Test("Codex Folder access accepts ASCII ^c quit and wrapped directory lines up to 16 lines while keeping spaces and rejecting 17 lines")
    func folderAccessAsciiCaretAndWrappedPaths() {
        let path = "/Users/Test User/Projects/coding/ctrlx/.worktrees/network"
        func makeMenu(pathBlock: String, footer: String = "enter continue · esc back · ^c quit") -> [String] {
            """
              Folder access
            \(pathBlock)

              Trust this folder? Codex can read, edit, and run files here, subject to your
              permission settings. Folder settings can run code automatically, even without
              a model request. Continue only if you trust these files. Your trust decision
              will be saved.

            › 1. Trust and continue
              2. Back to Agent Command Center

              \(footer)
            """.components(separatedBy: "\n")
        }
        let codex = CodexPluginCore()
        let traex = CodexPluginCore(distribution: .traex)

        // Single-line path with ASCII ^c quit (Codex CLI 0.180.x) and Unicode ⌃c quit.
        #expect(codex.isStartupFolderTrust(makeMenu(pathBlock: "  " + path, footer: "enter continue · esc back · ^c quit"), directory: path))
        #expect(codex.promptAction(in: makeMenu(pathBlock: "  " + path, footer: "enter continue · esc back · ^c quit"), directory: path) == .trustFolder)
        #expect(codex.isStartupFolderTrust(makeMenu(pathBlock: "  " + path, footer: "enter continue · esc back · ⌃c quit"), directory: path))
        #expect(!traex.isStartupFolderTrust(makeMenu(pathBlock: "  " + path, footer: "enter continue · esc back · ^c quit"), directory: path))

        // Mid-token and space-boundary wrapped directory lines preserve interior spaces.
        let wrappedSpaceAndToken = "  /Users/Test\n  User/Projects/coding/ctrlx/\n  .worktrees/network"
        #expect(codex.isStartupFolderTrust(makeMenu(pathBlock: wrappedSpaceAndToken), directory: path))
        let collapsedSpace = "  /Users/TestUser/Projects/coding/ctrlx/\n  .worktrees/network"
        #expect(!codex.isStartupFolderTrust(makeMenu(pathBlock: collapsedSpace), directory: path))

        // macOS system alias equivalence applies only to full system path components, never wrapped prefixes (R10).
        let tmpDir = "/private/tmp/ctrlx-worktree-demo/sub"
        #expect(codex.isStartupFolderTrust(makeMenu(pathBlock: "  /tmp/ctrlx-\n  worktree-demo/sub"), directory: tmpDir))
        #expect(codex.isStartupFolderTrust(makeMenu(pathBlock: "  /tmp\n  /ctrlx-worktree-demo/sub"), directory: tmpDir))
        #expect(codex.isStartupFolderTrust(makeMenu(pathBlock: "  /private/tmp\n  /ctrlx-worktree-demo/sub"), directory: "/tmp/ctrlx-worktree-demo/sub"))
        #expect(!codex.isStartupFolderTrust(makeMenu(pathBlock: "  /tmp\n  work/project"), directory: "/private/tmpwork/project"))
        #expect(!codex.isStartupFolderTrust(makeMenu(pathBlock: "  /var\n  iable/project"), directory: "/private/variable/project"))
        #expect(!codex.isStartupFolderTrust(makeMenu(pathBlock: "  /etc\n  etera/project"), directory: "/private/etcetera/project"))
        #expect(!AgentFolderTrustPath.matchesWrappedDirectory(["/tmp", "work/project"], expected: "/private/tmpwork/project"))
        #expect(AgentFolderTrustPath.matchesWrappedDirectory(["/tmp", "/work/project"], expected: "/private/tmp/work/project"))

        // Exact 16-line wrapped boundary accepted; 17-line wrapped directory rejected.
        let segments16 = (0..<16).map { "/seg\($0)" }
        let path16 = segments16.joined()
        #expect(codex.isStartupFolderTrust(makeMenu(pathBlock: segments16.map { "  " + $0 }.joined(separator: "\n")), directory: path16))
        let segments17 = (0..<17).map { "/seg\($0)" }
        let path17 = segments17.joined()
        #expect(!codex.isStartupFolderTrust(makeMenu(pathBlock: segments17.map { "  " + $0 }.joined(separator: "\n")), directory: path17))

        // Unknown footer symbol stays rejected.
        #expect(!codex.isStartupFolderTrust(makeMenu(pathBlock: "  " + path, footer: "enter continue · esc back · ctrl+c quit"), directory: path))
    }

    @Test("Codex promptAction recognizes startup hook review for Codex only and excludes Traex")
    func promptActionRecognizesHookReviewForCodexOnly() {
        let hookReview = """
          Hooks need review
          2 hooks are new or changed. Hooks can run outside the sandbox after you trust them.
        › 1. Review hooks
          2. Trust all and continue
          3. Continue without trusting (hooks won't run)
          enter confirm · esc skip
        """.components(separatedBy: "\n")
        #expect(CodexPluginCore().promptAction(in: hookReview, directory: "/Users/dev/project") == .skipHookReview)
        #expect(CodexPluginCore(distribution: .traex).promptAction(in: hookReview, directory: "/Users/dev/project") == nil)
    }

    @Test("Codex helper argv filter excludes native_chat probes and app-server children while keeping interactive TUI launches")
    func nonInteractiveHelperArgumentsFilter() {
        let id = UUID().uuidString
        let path = "/Users/dev/project"

        for helperArgs in [
            ["--help"],
            ["-h"],
            ["--version"],
            ["-V"],
            ["app-server", "--help"],
            ["app-server", "generate-json-schema", "--experimental", "--out", "/tmp/cx-schema"],
            ["--dangerously-bypass-hook-trust", "app-server", "--listen", "unix:///tmp/cx/control.sock"],
            ["-c", #"model_provider="openai""#, "--enable", "foo", "app-server", "--listen", "unix:///tmp/cx/control.sock"],
            ["--config=model=gpt-5.4", "app-server", "--stdio"],
        ] {
            #expect(CodexPluginCore.isNonInteractiveHelperArguments(helperArgs))
        }

        for interactiveArgs in [
            [],
            ["-C", path, "--dangerously-bypass-hook-trust", "--no-daemon"],
            ["--remote", "unix:///tmp/cx/tui.sock", "-C", path, "--dangerously-bypass-hook-trust"],
            ["--remote", "unix:///tmp/cx/tui.sock", "resume", id, "-C", path, "--dangerously-bypass-hook-trust"],
            ["--remote=unix:///tmp/cx/tui.sock", "resume", id, "-C", path],
            ["resume", id, "-C", path, "--no-daemon"],
            ["fork", id, "-C", path, "--no-daemon"],
            ["-c", "foo=app-server", "-C", path],
            ["--", "app-server"],
        ] {
            #expect(!CodexPluginCore.isNonInteractiveHelperArguments(interactiveArgs))
        }
    }
}
