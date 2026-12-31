#if os(macOS)
    @testable import CtrlxCore
    import AppKit
    import ConcurrencyExtras
    import CtrlxCommon
    import CtrlxNetworking
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerFeature

    @Suite("Codex question expansion")
    @MainActor
    struct CodexQuestionExpansionTests {
        private nonisolated static let supportedHints = [
            "shift + ← to answer", "shift+← to answer", "shift← to answer",
            "⇧← to answer", "⇧ + ← to answer", "Shift + Left to answer",
        ]
        private nonisolated static let supportedSuffixes = ["", " · 14s", " · 1m 02s"]
        private nonisolated static let usageWarnings = [
            ["                              ⚠ weekly limit: 8% left · /status"],
            ["⚠ weekly limit: only 1% left"],
            ["⚠ weekly limit: only <1% left · resets at 12:02 on 19 Dec · /status"],
            ["⚠ weekly limit: only <1% left · resets at", "12:02 on 19 Dec · /status"],
            ["⚠ weekly limit:", "8% left ·", "/status"],
            ["⚠ weekly limit: 13% left · resets at 14:43 on 4 Nov · /status"],
            ["⚠ weekly limit: only 1% left · resets at 09:05 · /status"],
            ["⚠ weekly limit: 13% left · resets at 2:43 PM on 4 Nov · /status"],
            ["⚠ weekly limit: 13% left · resets at", "14:43 on 4 Nov · /status"],
        ]

        private nonisolated static func screen(
            count: Int = 4,
            composer: String = "› Ask Codex to do anything",
            hint: String = "shift + ← to answer",
            suffix: String = ""
        ) -> [String] {
            [
                "output",
                "• Queued follow-up inputs",
                "  ? \(count) \(count == 1 ? "question" : "questions")\(suffix)",
                "    \(hint)",
                "",
                composer,
                "  gpt-6-astra · project",
            ]
        }

        @Test("Recognizes old and new Codex footers at the empty live composer", arguments: [1, 2, 4, 999], supportedHints)
        func recognizesFooter(count: Int, hint: String) {
            #expect(CodexQuestionPrompt(lines: Self.screen(count: count, hint: hint), cursorRow: 5, cursorColumn: 2)?.count == count)
            #expect(CodexQuestionPrompt(lines: Self.screen(count: count, composer: "› ", hint: hint), cursorRow: 5, cursorColumn: 2)?.count == count)
        }

        @Test("Real Codex particle decoration does not hide the empty placeholder", arguments: supportedHints)
        func particles(hint: String) {
            var lines = Self.screen(hint: hint)
            lines[4] = "  ⠐       ⠐  ⠄    ⢀    ⠈ "
            lines[5] = "›⠁Ask Codex to do anything   ⠈       ⠂    ⠁"
            #expect(CodexQuestionPrompt(lines: lines, cursorRow: 5, cursorColumn: 2)?.count == 4)
        }

        @Test("Drafts including braille, shell prompts and unknown placeholders are untouched", arguments: [
            "› hello", "› 中", "› ⠐", "› Ask Codex to do anything else", "> ", "$ ", "› Find a bug in @file",
        ], supportedHints)
        func drafts(composer: String, hint: String) {
            #expect(CodexQuestionPrompt(lines: Self.screen(composer: composer, hint: hint), cursorRow: 5, cursorColumn: 2) == nil)
        }

        @Test("Rejects a cursor in output or a moved draft cursor", arguments: [0, 1, 3, 40], supportedHints)
        func cursor(column: Int, hint: String) {
            #expect(CodexQuestionPrompt(lines: Self.screen(hint: hint), cursorRow: 5, cursorColumn: column) == nil)
            #expect(CodexQuestionPrompt(lines: Self.screen(hint: hint), cursorRow: 0, cursorColumn: 2) == nil)
        }

        @Test("Partial, changed or malformed footer is not an empty queue", arguments: [
            "shift + → to answer", "shift+→ to answer", "", "shift + ← to answer later",
            "shift+← to answer later", "shift← to answer later", "shift→ to answer", "ctrl+← to answer", "shift+←", "shift←",
            "⇧→ to answer", "⌃⇧← to answer", "⇧←", "⇧← to answer later", "Shift+Alt+Left to answer",
        ])
        func partialFooter(hint: String) {
            var lines = Self.screen()
            lines[3] = hint
            #expect(CodexQuestionPrompt(lines: lines, cursorRow: 5, cursorColumn: 2) == nil)
        }

        @Test("Unknown counts fail closed", arguments: [-1, 0, 1_000])
        func invalidCount(count: Int) {
            #expect(CodexQuestionPrompt(lines: Self.screen(count: count), cursorRow: 5, cursorColumn: 2) == nil)
        }

        @Test("Only the known normal empty composer can report a cleared queue")
        func clearQueue() {
            let count = CodexQuestionPrompt(lines: ["output", "› Ask Codex to do anything"], cursorRow: 1, cursorColumn: 2)?.count
            #expect(count == 0)
            #expect(CodexQuestionPrompt(lines: ["Question?", "›"], cursorRow: 1, cursorColumn: 2) == nil)
            #expect(CodexQuestionPrompt(lines: [], cursorRow: 0, cursorColumn: 2) == nil)
        }

        @Test("Dismissed queues stay closed; only observed growth reopens")
        func deduplication() {
            var state = CodexQuestionExpansionState()
            let opened = [4, 4, 3, 4, 0, 1].map { state.observe($0) }
            #expect(opened == [true, false, false, true, false, true])
        }

        @Test("A hint formatting change cannot reopen a dismissed queue")
        func hintFormattingDeduplication() throws {
            var state = CodexQuestionExpansionState()
            for (index, hint) in (Self.supportedHints + Self.supportedHints).enumerated() {
                let prompt = try #require(CodexQuestionPrompt(lines: Self.screen(hint: hint), cursorRow: 5, cursorColumn: 2))
                #expect(state.observe(prompt.count) == (index == 0))
            }
        }

        @Test("Current Codex footer spacing and age are recognized in the alternate screen", arguments: supportedHints, supportedSuffixes)
        func currentCodexSnapshot(hint: String, suffix: String) {
            let view = InteractiveTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
            view.getTerminal().resize(cols: 239, rows: 66)
            // Only the footer from the observed live screen; no transcript or
            // private question text is needed to reproduce the parser failure.
            let lines = [
                "• Working (2m 11s • esc to interrupt)", "",
                "• Queued follow-up inputs", "  ? 1 question\(suffix)", "    \(hint)",
                "", "", "› Ask Codex to do anything", "",
                "  GPT-6-Astra xhigh fast", "  ← for agents · ? for shortcuts",
            ]
            let bytes = Array(("\u{1b}[?1049h\u{1b}[56;1H" + lines.joined(separator: "\r\n") + "\u{1b}[63;3H").utf8)
            view.feed(byteArray: bytes[...])
            #expect(view.currentQuestionPrompt?.count == 1)
            #expect(!view.canExpandCodexQuestions)
        }

        @Test("Guarded intent has its own wire command, not unconditional keystrokes")
        func wireRoundTrip() throws {
            let command = CommandMessage(paneId: "%7", command: ExpandCodexQuestions(expectedCount: 4).commandType)
            let decoded = try JSONDecoder().decode(CommandMessage.self, from: JSONEncoder().encode(command))
            #expect(decoded.command == .expandCodexQuestions(ExpandCodexQuestions(expectedCount: 4)))
            #expect(decoded.command.requiresResponse)
        }

        @Test("Usage warnings fit within the native terminal's live footer read", arguments: usageWarnings)
        func nativeUsageWarning(warning: [String]) {
            let view = InteractiveTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
            view.getTerminal().resize(cols: 69, rows: 24)
            var lines = Self.screen(count: 1, hint: "⇧← to answer", suffix: " · 19s")
            lines.insert(contentsOf: warning + [""], at: 5)
            let cursorRow = 6 + warning.count
            let bytes = Array(("\u{1b}[?1049h\u{1b}[1;1H" + lines.joined(separator: "\r\n") + "\u{1b}[\(cursorRow + 1);3H").utf8)
            view.feed(byteArray: bytes[...])
            #expect(view.currentQuestionPrompt?.count == 1)
            #expect(!view.canExpandCodexQuestions)
        }

        @Test("Host rechecks warning footers and opens only once with the current identity and empty composer", arguments: usageWarnings)
        func hostUsageWarning(warning: [String]) async throws {
            let commands = LockIsolated<[[String]]>([])
            let composer = LockIsolated("› draft")
            try await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    commands.withValue { $0.append(arguments) }
                    var lines = Self.screen(count: 1, composer: composer.value, hint: "⇧← to answer", suffix: " · 19s")
                    lines.insert(contentsOf: warning + [""], at: 5)
                    let output = arguments.contains("capture-pane")
                        ? "codex\t2\t\(6 + warning.count)\t0\n" + lines.joined(separator: "\n") : ""
                    return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                tmux.recordCodexQuestion(paneID: "%7", questionID: "session:new")
                let draft = try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: "session:new")
                #expect(!draft)
                composer.setValue("› Ask Codex to do anything")
                let stale = try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: "session:old")
                let wrongCount = try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 2, expectedQuestionID: "session:new")
                #expect(!stale && !wrongCount)
                #expect(!commands.value.contains { $0.contains("send-keys") })
                for _ in 0..<2 {
                    let handled = try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: "session:new")
                    #expect(handled)
                }
            }
            #expect(commands.value.filter { $0.contains("send-keys") } == [["send-keys", "-t", "%7", "S-Left"]])
        }

        @Test("Host and multiple viewers share one deduplicated opener", arguments: supportedHints)
        func hostDeduplicates(hint: String) async throws {
            let commands = LockIsolated<[[String]]>([])
            try await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    commands.withValue { $0.append(arguments) }
                    let output = arguments.contains("capture-pane")
                        ? "codex\t2\t5\t0\n" + Self.screen(hint: hint).joined(separator: "\n") : ""
                    return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                let executor = TmuxCommandExecutor(tmuxService: tmux)
                try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 4)
                _ = await executor.execute(CommandMessage(paneId: "%7", command: ExpandCodexQuestions(expectedCount: 4).commandType))
                try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 4)
            }
            let keys = commands.value.filter { $0.contains("send-keys") }
            #expect(keys == [["send-keys", "-t", "%7", "S-Left"]])
            #expect(!commands.value.contains { $0.first == "-eo" || $0.contains("list-panes") })
        }

        @Test("Host accepts elapsed footers but age changes cannot trigger duplicate opens", arguments: supportedHints)
        func hostTimerTicks(hint: String) async throws {
            let commands = LockIsolated<[[String]]>([])
            let suffix = LockIsolated(" · 14s")
            try await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    commands.withValue { $0.append(arguments) }
                    let output = arguments.contains("capture-pane")
                        ? "codex\t2\t5\t0\n" + Self.screen(hint: hint, suffix: suffix.value).joined(separator: "\n") : ""
                    return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                // A stale viewer count must not consume the valid opener.
                try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 3)
                #expect(!commands.value.contains { $0.contains("send-keys") })
                for tick in [" · 14s", " · 15s", " · 1m 02s"] {
                    suffix.setValue(tick)
                    try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 4)
                }
            }
            #expect(commands.value.filter { $0.contains("send-keys") } == [["send-keys", "-t", "%7", "S-Left"]])
        }

        @Test("Host rejects stale viewer count, drafts, other agents and copy mode", arguments: [
            "codex\t2\t5\t1", "zsh\t2\t5\t0", "claude\t2\t5\t0", "codex\t8\t5\t0", "malformed",
        ], supportedHints)
        func hostGuards(metadata: String, hint: String) async throws {
            let commands = LockIsolated<[[String]]>([])
            try await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    commands.withValue { $0.append(arguments) }
                    return ProcessResult(exitCode: 0, stdout: Data((metadata + "\n" + Self.screen(hint: hint, suffix: " · 14s").joined(separator: "\n")).utf8), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 4)
                try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 3)
                try await tmux.expandCodexQuestions(paneID: "session:1", expectedCount: 4)
            }
            #expect(!commands.value.contains { $0.contains("send-keys") })
        }

        @Test("A stale count and a newly typed host draft cannot open a question", arguments: [false, true], supportedHints)
        func staleViewer(draft: Bool, hint: String) async throws {
            let commands = LockIsolated<[[String]]>([])
            try await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    commands.withValue { $0.append(arguments) }
                    let screen = Self.screen(composer: draft ? "› draft" : "› Ask Codex to do anything", hint: hint, suffix: " · 14s")
                    return ProcessResult(exitCode: 0, stdout: Data(("codex\t2\t5\t0\n" + screen.joined(separator: "\n")).utf8), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: draft ? 4 : 3)
            }
            #expect(!commands.value.contains { $0.contains("send-keys") })
        }

        @Test("A failed tmux opener does not consume the queue; acknowledgement suppresses later duplicates")
        func failedSendCanRetry() async {
            let sends = LockIsolated(0)
            let eligible = LockIsolated(false)
            await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    if arguments.contains("send-keys") {
                        let count = sends.withValue { $0 += 1
                            return $0
                        }
                        return ProcessResult(exitCode: count == 1 ? 1 : 0, stdout: Data(), stderr: Data("test send failure".utf8))
                    }
                    let prefix = eligible.value ? "codex\t2\t5\t0\n" : "codex\t2\t5\t1\n"
                    return ProcessResult(exitCode: 0, stdout: Data((prefix + Self.screen(count: 1).joined(separator: "\n")).utf8), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                let executor = TmuxCommandExecutor(tmuxService: tmux)
                let command = CommandMessage(paneId: "%7", command: ExpandCodexQuestions(expectedCount: 1).commandType)
                let deferred = await executor.execute(command)
                #expect(deferred.success && deferred.codexQuestionsHandled == false)
                eligible.setValue(true)
                let failed = await executor.execute(command)
                #expect(!failed.success)
                #expect(tmux.codexQuestionStates["%7"] == nil)
                let retried = await executor.execute(command)
                #expect(retried.success && retried.codexQuestionsHandled == true)
                eligible.setValue(false) // The collapsed footer may now be gone.
                let duplicate = await executor.execute(command)
                #expect(duplicate.codexQuestionsHandled == true)
                #expect(sends.value == 2)
            }
        }

        @Test("Simultaneous viewers cannot race two expansion checks")
        func concurrentViewers() async throws {
            let commands = LockIsolated<[[String]]>([])
            try await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    commands.withValue { $0.append(arguments) }
                    await Task.yield()
                    let output = arguments.contains("capture-pane")
                        ? "codex\t2\t5\t0\n" + Self.screen().joined(separator: "\n") : ""
                    return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                async let first = tmux.expandCodexQuestions(paneID: "%7", expectedCount: 4)
                async let second = tmux.expandCodexQuestions(paneID: "%7", expectedCount: 4)
                _ = try await (first, second)
            }
            #expect(commands.value.filter { $0.contains("send-keys") }.count == 1)
        }

        @Test("New question identity reopens the same count without zero; repeats and stale intents do not")
        func consecutiveQuestionIdentities() async throws {
            let sends = LockIsolated(0)
            try await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    if arguments.contains("send-keys") {
                        sends.withValue { $0 += 1 }
                    }
                    let output = arguments.contains("capture-pane")
                        ? "codex\t2\t5\t0\n" + Self.screen(count: 1).joined(separator: "\n") : ""
                    return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
                }
            } operation: { () async throws in
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                #expect(tmux.recordCodexQuestion(paneID: "%7", questionID: "a"))
                #expect(try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: "a"))
                #expect(!tmux.recordCodexQuestion(paneID: "%7", questionID: "a"))
                #expect(try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: "a"))
                #expect(sends.value == 1) // Escape/redraw and a second viewer.
                #expect(tmux.recordCodexQuestion(paneID: "%7", questionID: "b"))
                #expect(try await !tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: "a"))
                #expect(try await !tmux.expandCodexQuestions(paneID: "%7", expectedCount: 0, expectedQuestionID: "a"))
                #expect(sends.value == 1)
                #expect(try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: "b"))
                #expect(try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: "b"))
                #expect(sends.value == 2)
            }
        }

        @Test("A question arriving during an awaited Host check or send cannot inherit the old acknowledgement", arguments: ["capture-pane", "send-keys"])
        func identityChangesDuringExpansion(step: String) async throws {
            let changeQuestion = LockIsolated<(@MainActor @Sendable () -> Void)?>(nil)
            try await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    if arguments.contains(step) {
                        let change = changeQuestion.withValue { action in
                            let result = action
                            action = nil
                            return result
                        }
                        await change?()
                    }
                    let output = arguments.contains("capture-pane")
                        ? "codex\t2\t5\t0\n" + Self.screen(count: 1).joined(separator: "\n") : ""
                    return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
                }
            } operation: { () async throws in
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                tmux.recordCodexQuestion(paneID: "%7", questionID: "a")
                changeQuestion.setValue { tmux.recordCodexQuestion(paneID: "%7", questionID: "b") }
                #expect(try await !tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: "a"))
                #expect(tmux.codexQuestionStates["%7"] == nil)
                #expect(try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: "b"))
            }
        }

        private nonisolated static func paneRow(_ id: String, title: String = "codex") -> String {
            [
                id, "work", "0", String(id.dropFirst()), "codex", "/tmp", "80", "24",
                "1", title, "layout", "terminal", "1", "", "", "", "@0",
            ].joined(separator: String(PaneInfo.fieldSeparator))
        }

        @Test("A stale pane snapshot preserves a new question and its opener until discovery", arguments: [false, true])
        func newQuestionDuringRefresh(handledDuringRefresh: Bool) async throws {
            let rows = LockIsolated(Self.paneRow("%1"))
            let beforePublish = LockIsolated<(@MainActor @Sendable () async throws -> Void)?>(nil)
            let sends = LockIsolated(0)
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[LoginItemService.self] = .previewValue
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    var output = ""
                    if arguments.contains("list-panes") {
                        output = rows.value
                        let action = beforePublish.withValue { action in
                            defer { action = nil }
                            return action
                        }
                        // The subprocess snapshot is already taken while the
                        // MainActor can receive a hook before publishing it.
                        try await action?()
                    } else if arguments.contains("capture-pane") {
                        output = "codex\t2\t5\t0\n" + Self.screen(count: 1).joined(separator: "\n")
                    } else if arguments.contains("send-keys") {
                        sends.withValue { $0 += 1 }
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
                }
            } operation: { () async throws in
                let tmux = TmuxService(tmuxPath: "/usr/bin/true")
                let manager = MirrorWindowManager(
                    settings: AppSettings(), tmuxService: tmux,
                    paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                    editorSessionManager: EditorSessionManager()
                )
                manager.updatePaneStates(from: await tmux.refreshPanes())
                rows.setValue(Self.paneRow("%1", title: "updated"))
                beforePublish.setValue { () async throws in
                    tmux.recordCodexQuestion(paneID: "%7", questionID: "new")
                    manager.recordCodexQuestion(paneID: "%7", questionID: "new")
                    rows.setValue(Self.paneRow("%1", title: "updated") + "\n" + Self.paneRow("%7"))
                    if handledDuringRefresh {
                        #expect(try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: "new"))
                    }
                }
                manager.updatePaneStates(from: await tmux.refreshPanes())
                #expect(tmux.panes.map(\.paneId) == ["%1"])
                #expect(tmux.codexQuestionIDs["%7"] == "new")
                #expect(manager.paneStates["%7"]?.codexQuestionID == "new")
                #expect(tmux.codexQuestionStates["%7"]?.count == (handledDuringRefresh ? 1 : nil))

                manager.updatePaneStates(from: await tmux.refreshPanes())
                #expect(manager.paneStates["%7"]?.sessionName == "work")
                let questionID = try #require(manager.paneStates["%7"]?.codexQuestionID)
                #expect(try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: questionID))
                #expect(try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: questionID))
                #expect(sends.value == 1)

                rows.setValue(Self.paneRow("%1", title: "updated"))
                manager.updatePaneStates(from: await tmux.refreshPanes())
                #expect(tmux.codexQuestionIDs["%7"] == nil)
                #expect(tmux.codexQuestionStates["%7"] == nil)
                #expect(manager.paneStates["%7"] == nil)
            }
        }

        @Test("A question updated during refresh survives once; a later unchanged empty snapshot cleans it up")
        func updatedQuestionDuringRefresh() async throws {
            let rows = LockIsolated(Self.paneRow("%7"))
            let beforePublish = LockIsolated<(@MainActor @Sendable () -> Void)?>(nil)
            try await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    var output = ""
                    if arguments.contains("list-panes") {
                        output = rows.value
                        let action = beforePublish.withValue { action in
                            defer { action = nil }
                            return action
                        }
                        await action?()
                    } else if arguments.contains("capture-pane") {
                        output = "codex\t2\t5\t0\n" + Self.screen(count: 1).joined(separator: "\n")
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
                }
            } operation: { () async throws in
                let tmux = TmuxService(tmuxPath: "/usr/bin/true")
                await tmux.refreshPanes()
                tmux.recordCodexQuestion(paneID: "%7", questionID: "old")
                #expect(try await tmux.expandCodexQuestions(paneID: "%7", expectedCount: 1, expectedQuestionID: "old"))
                rows.setValue("")
                beforePublish.setValue { tmux.recordCodexQuestion(paneID: "%7", questionID: "new") }
                await tmux.refreshPanes()
                #expect(tmux.panes.isEmpty)
                #expect(tmux.codexQuestionIDs["%7"] == "new")
                #expect(tmux.codexQuestionStates["%7"] == nil)
                // The next fresh snapshot confirms closure, even though the
                // observable pane list is still empty.
                await tmux.refreshPanes()
                #expect(tmux.codexQuestionIDs["%7"] == nil)
                #expect(tmux.codexQuestionStates["%7"] == nil)
            }
        }

        @Test("Native wrapper observes the rendered footer, not raw chunk boundaries", arguments: supportedHints, supportedSuffixes)
        func nativeSnapshot(hint: String, suffix: String) {
            let view = InteractiveTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
            view.getTerminal().resize(cols: 80, rows: 24)
            let bytes = Array((Self.screen(hint: hint, suffix: suffix).joined(separator: "\r\n") + "\u{1b}[6;3H").utf8)
            view.feed(byteArray: bytes.prefix(bytes.count / 2))
            #expect(view.currentQuestionPrompt?.count != 4)
            view.feed(byteArray: bytes.suffix(bytes.count - bytes.count / 2))
            #expect(view.currentQuestionPrompt?.count == 4)
            // Unmounted/background views must never dispatch an opener.
            #expect(!view.canExpandCodexQuestions)
        }
    }
#endif
