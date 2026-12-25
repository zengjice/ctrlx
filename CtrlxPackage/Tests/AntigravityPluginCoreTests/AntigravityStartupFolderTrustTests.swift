import CtrlxPluginProtocol
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityStartupFolderTrustTests {
    private let core = AntigravityPluginCore(sidecar: EchoPluginCore())

    private func menu(
        directory: String? = nil,
        modelFooter: String? = "                                                                                Gemini 4 Neon · high",
        selectedYes: Bool = true,
        selectedNo: Bool = false
    ) -> [String] {
        var lines: [String] = []
        if let directory {
            lines += ["Accessing workspace:", "", directory, ""]
        }
        lines += [
            "Do you trust the contents of this project?",
            "",
            "Antigravity CLI requires permission to read, edit, and execute files here.",
            "",
            selectedYes ? "> Yes, I trust this folder" : "  Yes, I trust this folder",
            selectedNo ? "> No, exit" : "  No, exit",
            "",
            "  ↑/↓ Navigate · enter Confirm",
        ]
        if let modelFooter {
            lines.append(modelFooter)
        }
        return lines
    }

    @Test("Recognizes exact screenshot headerless menu, 1.6.x path header, narrow wrapping, and macOS system path aliases")
    func recognizesValidAntigravityFolderTrustMenus() {
        let project = "/Users/Test User/Projects/ctrlx"
        // Screenshot layout: no `Accessing workspace:` header and no trailing model footer.
        #expect(core.isStartupFolderTrust(menu(directory: nil, modelFooter: nil), directory: project))
        #expect(core.promptAction(in: menu(directory: nil, modelFooter: nil), directory: project) == .trustFolder)

        // Full 1.6.4 wide layout with header and right-aligned model footer.
        #expect(core.isStartupFolderTrust(menu(directory: project), directory: project))
        // Fixed-effort and mode-prefixed model footers right-aligned to menu width.
        #expect(core.isStartupFolderTrust(menu(directory: project, modelFooter: "                                                                      Claude Sonnet"), directory: project))
        #expect(core.isStartupFolderTrust(menu(directory: project, modelFooter: "                                                   Claude Opus 4.6 (Thinking)"), directory: project))
        #expect(core.isStartupFolderTrust(menu(directory: project, modelFooter: "                                                                Claude 3.7 Sonnet"), directory: project))
        #expect(core.isStartupFolderTrust(menu(directory: project, modelFooter: "                                                                Orchestrator (Neon)"), directory: project))
        #expect(core.isStartupFolderTrust(menu(directory: project, modelFooter: "                                                          Gemini 2.5 Flash-Lite"), directory: project))
        #expect(core.isStartupFolderTrust(menu(directory: project, modelFooter: "                                                            Gemini 3.1 Pro (High)"), directory: project))
        #expect(core.isStartupFolderTrust(menu(directory: project, modelFooter: "                                                        GPT-OSS 120B (Medium)"), directory: project))
        #expect(core.isStartupFolderTrust(menu(directory: project, modelFooter: "                                                                           GPT-4o"), directory: project))
        #expect(core.isStartupFolderTrust(menu(directory: project, modelFooter: "                                                                   GPT-5.2 Codex"), directory: project))
        #expect(core.isStartupFolderTrust(menu(directory: project, modelFooter: "                                                                      Gemma 3 27B"), directory: project))
        #expect(core.isStartupFolderTrust(menu(directory: project, modelFooter: "                                                       auto · Gemini 4 Neon · xhigh"), directory: project))

        // Narrow terminal wrapping: mid-token path wrap + word-wrapped title/body + wrapped footer.
        let narrowLines = [
            "Accessing workspace:",
            "",
            "/tmp/agy-trust-probe4-",
            "bcq27euv/proj with space",
            "",
            "Do you trust the contents of",
            "this project?",
            "",
            "Antigravity CLI requires",
            "permission to read, edit, and",
            "execute files here.",
            "",
            "> Yes, I trust this folder",
            "  No, exit",
            "",
            "  ↑/↓ Navigate ·",
            "  enter Confirm",
            "          Gemini 4 Neon · high",
        ]
        #expect(core.isStartupFolderTrust(narrowLines, directory: "/private/tmp/agy-trust-probe4-bcq27euv/proj with space"))
        #expect(core.isStartupFolderTrust(narrowLines, directory: "/tmp/agy-trust-probe4-bcq27euv/proj with space"))

        // R10: wrapped alias boundary rejects `/tmp` + `work/project` against `/private/tmpwork/project`,
        // while accepting valid `/tmp` + `/work/project` against `/private/tmp/work/project`.
        let validBoundaryWrap = [
            "Accessing workspace:", "", "/tmp", "/work/project", "",
            "Do you trust the contents of this project?", "",
            "Antigravity CLI requires permission to read, edit, and execute files here.", "",
            "> Yes, I trust this folder", "  No, exit", "", "  ↑/↓ Navigate · enter Confirm",
        ]
        #expect(core.isStartupFolderTrust(validBoundaryWrap, directory: "/private/tmp/work/project"))
        let invalidPrefixWrap = [
            "Accessing workspace:", "", "/tmp", "work/project", "",
            "Do you trust the contents of this project?", "",
            "Antigravity CLI requires permission to read, edit, and execute files here.", "",
            "> Yes, I trust this folder", "  No, exit", "", "  ↑/↓ Navigate · enter Confirm",
        ]
        #expect(!core.isStartupFolderTrust(invalidPrefixWrap, directory: "/private/tmpwork/project"))

        // Space-boundary wrapped path.
        let spaceWrapped = [
            "Accessing workspace:",
            "",
            "/Users/Test",
            "User/Projects/ctrlx",
            "",
            "Do you trust the contents of this project?",
            "",
            "Antigravity CLI requires permission to read, edit, and execute files here.",
            "",
            "> Yes, I trust this folder",
            "  No, exit",
            "",
            "  ↑/↓ Navigate · enter Confirm",
        ]
        #expect(core.isStartupFolderTrust(spaceWrapped, directory: project))
    }

    @Test(arguments: [
        "no-selected", "none-selected", "wrong-folder", "truncated-path", "collapsed-space",
        "non-system-alias", "missing-question", "missing-body", "modified-option", "missing-footer",
        "history-above", "trailing-draft", "trailing-shortcuts", "trailing-rule", "extra-trailing-line",
        "single-extra-status-line", "single-padded-extra-status", "single-numbered-option",
        "single-padded-numbered-option", "single-padded-auto-update", "single-padded-gemini-error",
        "single-padded-extra-with-effort", "single-padded-mode-extra-with-effort",
        "single-padded-gemini-prose", "single-padded-gemini-api-error", "single-padded-gemini-access-denied",
        "single-padded-gemini-title-updated", "single-padded-claude-api-error", "single-padded-orchestrator-error",
        "single-padded-duplicate-effort", "single-padded-bare-family",
        "left-aligned-model", "lightly-indented-model",
        "relative-directory",
    ])
    func rejectsAmbiguousModifiedOrTranscriptMenus(kind: String) {
        let project = "/Users/Test User/Projects/ctrlx"
        var directory = project
        var lines = menu(directory: project)
        switch kind {
        case "no-selected":
            lines = menu(directory: project, selectedYes: false, selectedNo: true)
        case "none-selected":
            lines = menu(directory: project, selectedYes: false, selectedNo: false)
        case "wrong-folder":
            lines = menu(directory: project + "/other")
        case "truncated-path":
            lines = menu(directory: "…/Projects/ctrlx")
        case "collapsed-space":
            lines = menu(directory: "/Users/TestUser/Projects/ctrlx")
        case "non-system-alias":
            lines = menu(directory: "/Users/symlink-alias/Projects/ctrlx")
        case "missing-question":
            lines.removeAll { $0.contains("Do you trust") }
        case "missing-body":
            lines.removeAll { $0.contains("Antigravity CLI requires") }
        case "modified-option":
            lines = lines.map { $0 == "  No, exit" ? "  No, continue" : $0 }
        case "missing-footer":
            lines.removeAll { $0.contains("Navigate") }
        case "history-above":
            lines.insert("Previous model answer quoting prompt:", at: 0)
        case "trailing-draft":
            lines = menu(directory: project, modelFooter: "> Please continue")
        case "trailing-shortcuts":
            lines = menu(directory: project, modelFooter: "  ? for shortcuts")
        case "trailing-rule":
            lines = menu(directory: project, modelFooter: "  " + String(repeating: "─", count: 40))
        case "extra-trailing-line":
            lines.append("  Extra status line")
        case "single-extra-status-line":
            lines = menu(directory: project, modelFooter: "  Extra status line")
        case "single-padded-extra-status":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 65) + "Extra status line")
        case "single-numbered-option":
            lines = menu(directory: project, modelFooter: "  4. Other option")
        case "single-padded-numbered-option":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 65) + "4. Other option")
        case "single-padded-auto-update":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 60) + "Auto update available")
        case "single-padded-gemini-error":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 57) + "Gemini returned an error")
        case "single-padded-extra-with-effort":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 57) + "Extra status line · high")
        case "single-padded-mode-extra-with-effort":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 50) + "auto · Extra status line · high")
        case "single-padded-gemini-prose":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 58) + "Gemini 4 Neon updated")
        case "single-padded-gemini-api-error":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 65) + "Gemini API Error")
        case "single-padded-gemini-access-denied":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 61) + "Gemini Access Denied")
        case "single-padded-gemini-title-updated":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 58) + "Gemini 4 Neon Updated")
        case "single-padded-claude-api-error":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 65) + "Claude API Error")
        case "single-padded-orchestrator-error":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 63) + "Orchestrator Error")
        case "single-padded-duplicate-effort":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 53) + "Gemini 4 Neon (High) · high")
        case "single-padded-bare-family":
            lines = menu(directory: project, modelFooter: String(repeating: " ", count: 75) + "Gemini")
        case "left-aligned-model":
            lines = menu(directory: project, modelFooter: "  Gemini 4 Neon · high")
        case "lightly-indented-model":
            lines = menu(directory: project, modelFooter: "      Gemini 4 Neon · high")
        case "relative-directory":
            directory = "Projects/ctrlx"
        default:
            break
        }
        #expect(!core.isStartupFolderTrust(lines, directory: directory))
        #expect(core.promptAction(in: lines, directory: directory) != .trustFolder)
    }

    @Test("Retry feedback keeps priority and does not collide with folder trust")
    func promptActionDistinguishesFeedbackAndFolderTrust() {
        let feedback = [
            "Error ID: 01234567-89ab-4cde-8fab-0123456789ab-1390",
            "How's the CLI experience so far? Help us improve:",
            "[1] Good [2] Fine [3] Bad [0] Skip",
            "? for shortcuts",
        ]
        #expect(core.promptAction(in: feedback, directory: "/Users/dev/project") == .skipFeedback)
        #expect(!core.isStartupFolderTrust(feedback, directory: "/Users/dev/project"))
    }

    @Test("Validates standalone 1.6.x and process-bound 1.5.x invocations strictly across fresh, fork, and resume modes")
    func validatesRawLaunchAndResumeInvocations() {
        let id = UUID().uuidString
        let other = UUID().uuidString
        let dir = "/Users/dev/project"
        let standalone16 = ["--no-server", "--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#]
        let base15 = ["--settings", #"{"altScreenMode":"always","showFeedbackSurvey":false}"#]

        func check(
            _ arguments: [String],
            mode: AgentFolderTrustLaunchMode,
            version: String? = "1.6.4",
            processVersion: String? = "1.6.4",
            roots: [String: String] = [:]
        ) -> Bool {
            let invocation = AgentResumeInvocation(
                executable: "/Users/dev/.local/bin/agy",
                arguments: arguments,
                configurationRoots: roots,
                version: version,
                processVersion: processVersion
            )
            return core.isFolderTrustLaunch(invocation, mode: mode, directory: dir)
        }

        // Valid 1.6.x fresh, fork, and resume launches.
        #expect(check(standalone16 + ["--mode", "auto", "--model", "gemini-4-neon-high", "--add-dir", "/tmp/a", "--add-dir", "/tmp/b"], mode: .fresh))
        #expect(check(standalone16 + ["--project", dir], mode: .fresh))
        #expect(!check(standalone16 + ["--project", dir + "/other"], mode: .fresh))
        #expect(core.isFolderTrustLaunch(
            AgentResumeInvocation(executable: "/bin/agy", arguments: standalone16 + ["--project", "/tmp/demo"], version: "1.6.4", processVersion: "1.6.4"),
            mode: .fresh,
            directory: "/private/tmp/demo"
        ))
        #expect(check(standalone16 + ["--conversation", id], mode: .fork(conversationID: id)))
        #expect(check(standalone16 + ["--conversation", id], mode: .resume(conversationID: id)))
        #expect(check(standalone16 + ["-r", id], mode: .resume(conversationID: id)))
        #expect(check(standalone16 + ["--resume=\(id)"], mode: .resume(conversationID: id)))

        // Valid 1.5.x ONLY when process-bound `processVersion` proves 1.5.x.
        #expect(check(base15, mode: .fresh, version: "1.5.27", processVersion: "1.5.27"))
        #expect(check(base15 + ["--conversation", id], mode: .resume(conversationID: id), version: "1.5.27", processVersion: "1.5.27"))
        #expect(!check(base15, mode: .fresh, version: "1.5.27", processVersion: nil))
        #expect(!check(base15 + ["--conversation", id], mode: .resume(conversationID: id), version: "1.5.27", processVersion: nil))

        // Standalone 1.6.x invariants: requires both --no-server AND last --settings agentViewOnStart: false.
        #expect(!check(["--settings", #"{"agentViewOnStart":false,"altScreenMode":"always"}"#], mode: .fresh))
        #expect(!check(["--no-server", "--settings", #"{"altScreenMode":"always"}"#], mode: .fresh))
        #expect(!check(standalone16 + ["--settings", #"{"altScreenMode":"always"}"#], mode: .fresh))
        #expect(!check(["--no-server", "--settings", #"{"agentViewOnStart":true}"#], mode: .fresh))
        #expect(!check(["--no-server", "--settings", "/tmp/custom.json"], mode: .fresh))
        #expect(!check(standalone16, mode: .fresh, version: "1.7.0", processVersion: "1.7.0"))
        #expect(!check(standalone16, mode: .fresh, version: "1.6.0-beta", processVersion: "1.6.0-beta"))
        #expect(!check(standalone16, mode: .fresh, roots: ["ANTIGRAVITY_APP_DATA_DIR": "/tmp/custom"]))

        // Mode & UUID mismatches and duplicates.
        #expect(!check(standalone16 + ["--conversation", id], mode: .fresh))
        #expect(!check(standalone16, mode: .fork(conversationID: id)))
        #expect(!check(standalone16, mode: .resume(conversationID: id)))
        #expect(!check(standalone16 + ["--conversation", other], mode: .fork(conversationID: id)))
        #expect(!check(standalone16 + ["--conversation", other], mode: .resume(conversationID: id)))
        #expect(!check(standalone16 + ["--conversation", id, "--conversation", id], mode: .resume(conversationID: id)))
        #expect(!check(standalone16 + ["--conversation", "not-a-uuid"], mode: .resume(conversationID: "not-a-uuid")))
        #expect(!check(standalone16 + ["--model", "a", "--model", "b"], mode: .fresh))

        // Forbidden non-interactive, shared-server, remote, positional, and `--` invocations.
        for bad in [
            standalone16 + ["-c"],
            standalone16 + ["--continue"],
            standalone16 + ["--server"],
            standalone16 + ["--hub"],
            standalone16 + ["--remote-agent"],
            standalone16 + ["-p", "hello"],
            standalone16 + ["--print", "hello"],
            standalone16 + ["-i", "hello"],
            standalone16 + ["agentview"],
            standalone16 + ["server"],
            standalone16 + ["login"],
            standalone16 + ["positional prompt"],
            standalone16 + ["--", "agentview"],
            standalone16 + ["--unknown-flag"],
            standalone16 + ["--model", "--server"],
            standalone16 + ["--model", "--remote-agent"],
            standalone16 + ["--effort", "-c"],
            standalone16 + ["--mode", "--print"],
            standalone16 + ["--model=--server"],
            standalone16 + ["--conversation", "--server"],
        ] {
            #expect(!check(bad, mode: .fresh))
            #expect(!check(bad + ["--conversation", id], mode: .resume(conversationID: id)))
        }
    }
}
