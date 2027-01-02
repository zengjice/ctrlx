import AntigravityPluginCore
import ClaudeCodePluginCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
struct AgentWorkflowComposerTests {
    private let codex = AgentWorkflowComposer(prompt: "› ", dimPlaceholder: "Ask Codex to do anything", pendingInputHints: ["Queued follow-up inputs"])
    private let claude = ClaudeCodePluginCore().workflowComposer

    @Test("Antigravity's two-column empty prompt and colored mode placeholders are ready without treating a draft as a placeholder")
    func antigravityInput() {
        let composer = AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let rule = String(repeating: "─", count: 80)
        #expect(AgentWorkflowComposerInspection.readiness(capture([rule, "> ", rule], cursor: 1, x: 2), composer: composer) == .ready)
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([rule, "\u{1b}[94m>\u{1b}[39m \u{1b}[90mAuto mode: edits & safe commands auto-approved (shift+tab to cycle)\u{1b}[39m", rule], cursor: 1, x: 2),
            composer: composer
        ) == .ready)
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([rule, "\u{1b}[38;5;111m>\u{1b}[39m \u{1b}[38;5;109mPlan mode: research & plan only (shift+tab to cycle)\u{1b}[39m", rule], cursor: 1, x: 2),
            composer: composer
        ) == .ready)
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([rule, "\u{1b}[38;5;69m>\u{1b}[39m \u{1b}[38;5;241mAccept-edits mode: file edits auto-approved (shift+tab to cycle)\u{1b}[39m", rule], cursor: 1, x: 2),
            composer: composer
        ) == .ready)
        let narrowRule = String(repeating: "─", count: 55)
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([narrowRule, "\u{1b}[38;5;111m>\u{1b}[39m \u{1b}[38;5;109mAuto mode: edits & safe commands auto-approved (s...\u{1b}[39m", narrowRule], cursor: 1, x: 2, width: 55),
            composer: composer
        ) == .ready)
        // Uncolored text with the exact same placeholder string is still treated as a typed draft.
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([rule, "> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)", rule], cursor: 1, x: 2),
            composer: composer
        ) == .draft)
        #expect(AgentWorkflowComposerInspection.readiness(capture([rule, "> unsent draft", rule], cursor: 1, x: 2), composer: composer) == .draft)
        #expect(AgentWorkflowComposerInspection.readiness(capture([rule, "> first line", "second line", rule], cursor: 1, x: 2), composer: composer) == .draft)
        #expect(AgentWorkflowComposerInspection.readiness(capture([rule, "> ", rule], cursor: 1, x: 2, visible: false), composer: composer) == .unavailable)
    }

    @Test("Antigravity 1.6.4 Best-of-N placeholder, ctx% bottom divider, and footer-only busy check")
    func antigravity16ComposerAndBusyFooter() {
        let composer = AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let ruleColor = "\u{1b}[38;5;240m"
        let topRule = ruleColor + String(repeating: "─", count: 80) + "\u{1b}[39m"
        func ctxDivider(_ label: String, width: Int = 80, borderColor: String = ruleColor) -> String {
            let left = max(1, width - label.count - 2)
            return borderColor + String(repeating: "─", count: left) + "\u{1b}[38;5;245m\(label)" + borderColor + "──\u{1b}[39m"
        }
        let ctxBottom = ctxDivider(" ctx 42% ")
        let bestOfN = "\u{1b}[38;5;111m>\u{1b}[39m \u{1b}[38;5;109mBest-of-N mode: parallel arms, /model to pick models (shift+tab to cycle)\u{1b}[39m"

        // Best-of-N colored placeholder + ctx 0%/42%/100% bottom divider must be ready.
        for label in [" ctx 0% ", " ctx 42% ", " ctx 100% "] {
            let bottom = ctxDivider(label)
            #expect(AgentWorkflowComposerInspection.readiness(
                capture([topRule, bestOfN, bottom, "? for shortcuts"], cursor: 1, x: 2),
                composer: composer
            ) == .ready)
            #expect(AgentWorkflowComposerInspection.readiness(
                capture([topRule, "> ", bottom, "? for shortcuts"], cursor: 1, x: 2),
                composer: composer
            ) == .ready)
        }
        // Narrow truncated Best-of-N placeholder also remains ready.
        let narrowTop = ruleColor + String(repeating: "─", count: 55) + "\u{1b}[39m"
        let narrowBottom = ctxDivider(" ctx 7% ", width: 55)
        let narrowBestOfN = "\u{1b}[38;5;111m>\u{1b}[39m \u{1b}[38;5;109mBest-of-N mode: parallel arms, /model to pick mode...\u{1b}[39m"
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([narrowTop, narrowBestOfN, narrowBottom], cursor: 1, x: 2, width: 55),
            composer: composer
        ) == .ready)

        // Uncolored Best-of-N text, typed draft, multiline draft, spoofed uncolored ctx rule,
        // malformed percentages, or ctx divider in top rule remain rejected as .draft.
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([topRule, "> Best-of-N mode: parallel arms, /model to pick models (shift+tab to cycle)", ctxBottom], cursor: 1, x: 2),
            composer: composer
        ) == .draft)
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([topRule, "> unsent draft", ctxBottom], cursor: 1, x: 2),
            composer: composer
        ) == .draft)
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([topRule, "> ", "unsent second line", ctxBottom], cursor: 1, x: 2),
            composer: composer
        ) == .draft)
        let spoofedUncoloredBottom = String(repeating: "─", count: 69) + " ctx 42% ──"
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([topRule, "> ", spoofedUncoloredBottom, topRule], cursor: 1, x: 2),
            composer: composer
        ) == .draft)
        for badLabel in [" ctx 101% ", " ctx 04% ", " ctx -1% ", " ctx 42% extra ", " ctx abc% "] {
            #expect(AgentWorkflowComposerInspection.readiness(
                capture([topRule, "> ", ctxDivider(badLabel)], cursor: 1, x: 2),
                composer: composer
            ) == .draft)
        }
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([ctxBottom, "> ", topRule], cursor: 1, x: 2),
            composer: composer
        ) == .draft)

        // Non-Antigravity composers (Claude) must NOT accept ctx% in bottom rule.
        #expect(AgentWorkflowComposerInspection.readiness(
            capture([topRule, "❯ ", ctxBottom], cursor: 1, x: 2),
            composer: claude
        ) == .draft)

        // Navigation mode recognizes multiline drafts bounded by a ctx% bottom divider.
        #expect(AgentWorkflowComposerInspection.inspect(
            capture([topRule, "> first", "tail!", ctxBottom], cursor: 2, x: 5),
            composer: composer,
            forNavigation: true
        ).readiness == .draft)

        // Chat output mentioning "esc to interrupt" / "esc to stop" above the top rule must NOT trigger Antigravity busy footer.
        let chatAbove = capture(
            ["Assistant: Codex shows esc to interrupt while running.", topRule, "> ", ctxBottom, "? for shortcuts   auto · Gemini 4 Neon · xhigh"],
            cursor: 2,
            x: 2
        )
        #expect(!AgentTabRenameInput.hasBusyFooter(chatAbove, composer: composer))
        // Preserved Codex path: "esc to interrupt" above prompt STILL triggers for Codex!
        let codexBusyAbove = capture(
            ["• Working (5s • esc to interrupt)", "› \u{1b}[2mAsk Codex to do anything\u{1b}[0m", ""],
            cursor: 1,
            x: 2
        )
        #expect(AgentTabRenameInput.hasBusyFooter(codexBusyAbove, composer: codex))

        // Real Antigravity busy footer ("esc to cancel") below the bottom rule MUST trigger.
        let agyBusy = capture(
            [topRule, "> ", ctxBottom, "esc to cancel   auto · Gemini 4 Neon · xhigh"],
            cursor: 1,
            x: 2
        )
        #expect(AgentTabRenameInput.hasBusyFooter(agyBusy, composer: composer))
        // R2: Idle-requiring inspection rejects busy agy footer as .busy, while follow-up / non-idle inspection preserves .ready.
        #expect(AgentWorkflowComposerInspection.inspect(agyBusy, composer: composer, requireIdleFooter: true).readiness == .busy)
        #expect(AgentWorkflowComposerInspection.inspect(agyBusy, composer: composer, requireIdleFooter: false).readiness == .ready)
        let agyIdle = capture(
            [topRule, "> ", ctxBottom, "? for shortcuts   auto · Gemini 4 Neon · xhigh"],
            cursor: 1,
            x: 2
        )
        #expect(AgentWorkflowComposerInspection.inspect(agyIdle, composer: composer, requireIdleFooter: true).readiness == .ready)
    }

    @Test(
        "R2: Workflow submission blocks busy agy ctx% screen with zero writes while allowing idle dispatch and chat follow-up",
        arguments: ["workflow-busy-blocked", "workflow-idle-sent", "chat-followup-busy-allowed"]
    )
    func workflowSubmitBusyFooterGuard(scenario: String) async throws {
        let composer = AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instance = AgentWorkflowInstance(
            hostID: UUID(),
            pluginID: "antigravity",
            processID: 123,
            processRuntimeID: "501:123:1000:1",
            workspacePane: workspace,
            paneID: "%1",
            conversationID: UUID().uuidString.lowercased(),
            displayName: "agy",
            workingDirectory: "/repo",
            capabilities: .init(maximumInputBytes: 256 * 1_024, mediaTypes: []),
            readiness: .ready
        )
        let ruleColor = "\u{1b}[38;5;240m"
        let topRule = ruleColor + String(repeating: "─", count: 80) + "\u{1b}[39m"
        let ctxBottom = ruleColor + String(repeating: "─", count: 69) + "\u{1b}[38;5;245m ctx 42% " + ruleColor + "──\u{1b}[39m"
        let footer = scenario == "workflow-idle-sent"
            ? "? for shortcuts   auto · Gemini 4 Neon · xhigh"
            : "esc to cancel   auto · Gemini 4 Neon · xhigh"
        let capturePayload = ["80", "4", "2", "1", "1", "1", "0", "agy"].joined(separator: "\u{1f}")
            + "\n"
            + [topRule, "> ", ctxBottom, footer].joined(separator: "\n")
            + "\n"

        let inputFile = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-\(UUID()).txt")
        try Data("Next workflow step".utf8).write(to: inputFile)
        defer { try? FileManager.default.removeItem(at: inputFile) }

        let writes = LockIsolated(0)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.joined(separator: " ").contains("capture-pane") {
                    return .init(exitCode: 0, stdout: Data(capturePayload.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await launch { writes.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            let registry = PluginRegistry()
            let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("antigravity", core: agyCore)
            coordinator.pluginRegistry = registry
            // Host state is stale .idle while agy's terminal footer shows `esc to cancel` (or idle `? for shortcuts`).
            coordinator.windowManager.setPaneStatesForPreview([
                PaneState(
                    paneId: "%1",
                    sessionName: "work",
                    tmuxWindowId: "@1",
                    currentPath: "/repo",
                    agentSession: .init(paneId: "%1", pluginID: "antigravity", state: .idle, processRuntimeID: "501:123:1000:1"),
                    claudeSessionID: instance.conversationID,
                    workspaceIdentity: workspace
                ),
            ])

            let inspected = try await coordinator.inspectWorkflowReadiness(
                instance,
                chatFollowUp: scenario == "chat-followup-busy-allowed"
            )
            let requireIdleFooter = scenario != "chat-followup-busy-allowed"
            if scenario == "workflow-busy-blocked" {
                #expect(inspected.readiness == .busy)
                await #expect(throws: AgentWorkflowError.self) {
                    try await coordinator.tmuxService.submitWorkflowInput(
                        instance,
                        file: inputFile,
                        composer: composer,
                        requireIdleFooter: requireIdleFooter,
                        imagesReady: { _ in },
                        launch: { try $0() }
                    )
                }
                #expect(writes.value == 0)
            } else {
                #expect(inspected.readiness == .ready)
                try await coordinator.tmuxService.submitWorkflowInput(
                    instance,
                    file: inputFile,
                    composer: composer,
                    requireIdleFooter: requireIdleFooter,
                    imagesReady: { _ in },
                    launch: { try $0() }
                )
                #expect(writes.value == 1)
            }
            await agyCore.shutdown()
        }
    }

    @Test(
        "R2 & R5: Workflow image submission aborts on busy footer or guard baseline drift while preserving idle multi-image and chat follow-up",
        arguments: [
            "busy-after-first-image",
            "busy-during-images-ready",
            "cursor-moved-during-images-ready",
            "cursor-hidden-during-images-ready",
            "command-changed-during-images-ready",
            "idle-multi-image",
            "chat-followup-busy-images",
        ]
    )
    func workflowSubmitImagesBusyFooterGuard(scenario: String) async throws {
        let composer = AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instance = AgentWorkflowInstance(
            hostID: UUID(),
            pluginID: "antigravity",
            processID: 123,
            processRuntimeID: "501:123:1000:1",
            workspacePane: workspace,
            paneID: "%1",
            conversationID: UUID().uuidString.lowercased(),
            displayName: "agy",
            workingDirectory: "/repo",
            capabilities: .init(maximumInputBytes: 256 * 1_024, mediaTypes: ["image/png"]),
            readiness: .ready
        )
        let ruleColor = "\u{1b}[38;5;240m"
        let topRule = ruleColor + String(repeating: "─", count: 80) + "\u{1b}[39m"
        let ctxBottom = ruleColor + String(repeating: "─", count: 69) + "\u{1b}[38;5;245m ctx 42% " + ruleColor + "──\u{1b}[39m"
        let idleFooter = "? for shortcuts   auto · Gemini 4 Neon · xhigh"
        let busyFooter = "esc to cancel   auto · Gemini 4 Neon · xhigh"

        let makePayload: @Sendable (Int?, Bool, Int, Bool, String) -> String = { mediaCount, busy, cursorX, cursorVisible, command in
            let header = mediaCount.map { "  ▸ 📎 \($0) media attached" } ?? ""
            let footer = busy ? busyFooter : idleFooter
            return ["80", "5", "\(cursorX)", "2", cursorVisible ? "1" : "0", "1", "0", command].joined(separator: "\u{1f}")
                + "\n"
                + [header, topRule, "> ", ctxBottom, footer].joined(separator: "\n")
                + "\n"
        }

        let inputFile = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-img-body-\(UUID()).txt")
        let image1 = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-img-1-\(UUID()).png")
        let image2 = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-img-2-\(UUID()).png")
        try Data("Next workflow step".utf8).write(to: inputFile)
        try Data("img1".utf8).write(to: image1)
        try Data("img2".utf8).write(to: image2)
        defer {
            try? FileManager.default.removeItem(at: inputFile)
            try? FileManager.default.removeItem(at: image1)
            try? FileManager.default.removeItem(at: image2)
        }

        let isDuringImagesReadyFailure = [
            "busy-during-images-ready",
            "cursor-moved-during-images-ready",
            "cursor-hidden-during-images-ready",
            "command-changed-during-images-ready",
        ].contains(scenario)
        let images = isDuringImagesReadyFailure ? [image1] : [image1, image2]
        let writes = LockIsolated(0)
        let lastSubmittedCommand = LockIsolated("")
        let imagesReadyNumbers = LockIsolated<[Int]?>(nil)
        let imagesReadyTriggered = LockIsolated(false)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.joined(separator: " ").contains("capture-pane") {
                    let sentCount = writes.value
                    let mutated = imagesReadyTriggered.value
                    let payload: String
                    switch scenario {
                    case "busy-after-first-image":
                        payload = sentCount == 0
                            ? makePayload(nil, false, 2, true, "agy")
                            : makePayload(sentCount, true, 2, true, "agy")
                    case "busy-during-images-ready":
                        payload = sentCount == 0
                            ? makePayload(nil, false, 2, true, "agy")
                            : makePayload(sentCount, mutated, 2, true, "agy")
                    case "cursor-moved-during-images-ready":
                        payload = sentCount == 0
                            ? makePayload(nil, false, 2, true, "agy")
                            : makePayload(sentCount, false, mutated ? 5 : 2, true, "agy")
                    case "cursor-hidden-during-images-ready":
                        payload = sentCount == 0
                            ? makePayload(nil, false, 2, true, "agy")
                            : makePayload(sentCount, false, 2, !mutated, "agy")
                    case "command-changed-during-images-ready":
                        payload = sentCount == 0
                            ? makePayload(nil, false, 2, true, "agy")
                            : makePayload(sentCount, false, 2, true, mutated ? "zsh" : "agy")
                    case "idle-multi-image":
                        payload = makePayload(sentCount == 0 ? nil : sentCount, false, 2, true, "agy")
                    case "chat-followup-busy-images":
                        payload = makePayload(sentCount == 0 ? nil : sentCount, true, 2, true, "agy")
                    default:
                        payload = makePayload(nil, false, 2, true, "agy")
                    }
                    return .init(exitCode: 0, stdout: Data(payload.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                try await launch {
                    writes.withValue { $0 += 1 }
                    lastSubmittedCommand.setValue(arguments.joined(separator: " "))
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            let requireIdleFooter = scenario != "chat-followup-busy-images"

            if scenario == "busy-after-first-image" {
                await #expect(throws: AgentWorkflowError.self) {
                    try await coordinator.tmuxService.submitWorkflowInput(
                        instance,
                        file: inputFile,
                        images: images,
                        composer: composer,
                        requireIdleFooter: requireIdleFooter,
                        imagesReady: { numbers in imagesReadyNumbers.setValue(numbers) },
                        launch: { try $0() }
                    )
                }
                // Only the first image was pasted; second image, imagesReady, and text/Enter were blocked.
                #expect(writes.value == 1)
                #expect(imagesReadyNumbers.value == nil)
            } else if isDuringImagesReadyFailure {
                await #expect(throws: AgentWorkflowError.self) {
                    try await coordinator.tmuxService.submitWorkflowInput(
                        instance,
                        file: inputFile,
                        images: images,
                        composer: composer,
                        requireIdleFooter: requireIdleFooter,
                        imagesReady: { numbers in
                            imagesReadyNumbers.setValue(numbers)
                            imagesReadyTriggered.setValue(true)
                        },
                        launch: { try $0() }
                    )
                }
                // Image 1 was confirmed before the state changed; final text/Enter submission was blocked.
                #expect(writes.value == 1)
                #expect(imagesReadyNumbers.value == [1])
            } else {
                try await coordinator.tmuxService.submitWorkflowInput(
                    instance,
                    file: inputFile,
                    images: images,
                    composer: composer,
                    requireIdleFooter: requireIdleFooter,
                    imagesReady: { numbers in imagesReadyNumbers.setValue(numbers) },
                    launch: { try $0() }
                )
                // Both images plus the final prompt body were submitted using the confirmed baseline guard.
                #expect(writes.value == 3)
                #expect(imagesReadyNumbers.value == [1, 2])
                #expect(lastSubmittedCommand.value.contains("#{==:#{pane_current_command},agy}"))
                #expect(lastSubmittedCommand.value.contains("#{==:#{cursor_x},2}"))
                #expect(lastSubmittedCommand.value.contains("#{==:#{cursor_y},2}"))
                #expect(lastSubmittedCommand.value.contains("#{==:#{cursor_flag},1}"))
            }
        }
    }

    @Test("Antigravity image receipts use native media counts and preserve existing drafts")
    func antigravityMedia() {
        let composer = AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let rule = String(repeating: "─", count: 80)
        let staged = capture(["  ▸ 📎 2 media attached", rule, "> ", rule], cursor: 2)
        #expect(AgentWorkflowComposerInspection.imageNumbers(staged, composer: composer) == [1, 2])
        #expect(AgentWorkflowComposerInspection.readiness(staged, composer: composer, requireIdleFooter: true) == .draft)
        let draft = capture(["  ▸ 📎 2 media attached", rule, "> unsent", rule], cursor: 2)
        #expect(AgentWorkflowComposerInspection.imageNumbers(draft, composer: composer) == nil)
        #expect(AgentWorkflowComposerInspection.imageNumbers(capture([rule, "> ", rule], cursor: 1), composer: composer) == nil)

        // Antigravity 1.6 full-width colored mode placeholder + attached media.
        let coloredFull = "\u{1b}[38;5;69m>\u{1b}[39m \u{1b}[38;5;241mAuto mode: edits & safe commands auto-approved (shift+tab to cycle)\u{1b}[39m"
        let staged16Full = capture(
            [
                "\u{1b}[38;5;238m  ▸ 📎 1 media attached (file, 468 KB, image/jpeg)  (ctrl+o to expand)\u{1b}[39m",
                rule,
                coloredFull,
                rule,
                "? for shortcuts                         auto · Gemini Neon · high",
            ],
            cursor: 2
        )
        #expect(AgentWorkflowComposerInspection.imageNumbers(staged16Full, composer: composer) == [1])
        #expect(AgentWorkflowComposerInspection.readiness(staged16Full, composer: composer, requireIdleFooter: true) == .draft)

        // Antigravity 1.6 narrow 66-col truncated colored placeholder (matches real agy 1.6.7 iPhone width).
        let rule66 = String(repeating: "─", count: 66)
        let coloredNarrow = "\u{1b}[38;5;69m>\u{1b}[39m \u{1b}[38;5;241mAuto mode: edits & safe commands auto-approved (shift+tab to...\u{1b}[39m "
        let staged16Narrow = capture(
            [
                "\u{1b}[38;5;238m  ▸ 📎 1 media attached (file, 134 B, image/jpeg)  (ctrl+o to expa",
                rule66,
                coloredNarrow,
                rule66,
                "? for shortcuts                         auto · Gemini Neon · xhigh",
            ],
            cursor: 2,
            width: 66
        )
        #expect(AgentWorkflowComposerInspection.imageNumbers(staged16Narrow, composer: composer) == [1])
        #expect(AgentWorkflowComposerInspection.readiness(staged16Narrow, composer: composer, requireIdleFooter: true) == .draft)

        // Plain default-color text matching the placeholder wording is a human draft and must NOT confirm images.
        let spoofedPlain = capture(
            [
                "  ▸ 📎 1 media attached (file, 468 KB, image/jpeg)",
                rule,
                "> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)",
                rule,
            ],
            cursor: 2
        )
        #expect(AgentWorkflowComposerInspection.imageNumbers(spoofedPlain, composer: composer) == nil)
        #expect(AgentWorkflowComposerInspection.readiness(spoofedPlain, composer: composer, requireIdleFooter: true) == .draft)

        // Busy Antigravity footer ("esc to cancel") takes precedence over attached media draft.
        let busyWithMedia = capture(
            [
                "  ▸ 📎 1 media attached (file, 468 KB, image/jpeg)",
                rule,
                coloredFull,
                rule,
                "esc to cancel                           auto · Gemini Neon · high",
            ],
            cursor: 2
        )
        #expect(AgentWorkflowComposerInspection.readiness(busyWithMedia, composer: composer, requireIdleFooter: true) == .busy)

        // #2: Antigravity image count honors AgentWorkflowWire.maximumAttachments (8, 9, 32) and rejects 33 while staying .draft.
        for count in [8, 9, AgentWorkflowWire.maximumAttachments] {
            let multi = capture(
                [
                    "  ▸ 📎 \(count) media attached  (ctrl+o to expand)",
                    rule,
                    coloredFull,
                    rule,
                    "? for shortcuts                         auto · Gemini Neon · high",
                ],
                cursor: 2
            )
            #expect(AgentWorkflowComposerInspection.imageNumbers(multi, composer: composer) == Array(1...count))
            #expect(AgentWorkflowComposerInspection.readiness(multi, composer: composer, requireIdleFooter: true) == .draft)
        }
        let overLimit = capture(
            [
                "  ▸ 📎 \(AgentWorkflowWire.maximumAttachments + 1) media attached  (ctrl+o to expand)",
                rule,
                coloredFull,
                rule,
                "? for shortcuts                         auto · Gemini Neon · high",
            ],
            cursor: 2
        )
        #expect(AgentWorkflowComposerInspection.imageNumbers(overLimit, composer: composer) == nil)
        #expect(AgentWorkflowComposerInspection.readiness(overLimit, composer: composer, requireIdleFooter: true) == .draft)

        // #3: Busy footer takes precedence over multiline drafts (2-line, 5-line, media or text-only),
        // while idle multiline drafts (including body text mentioning "esc to cancel") stay .draft.
        let busyMultilineMedia = capture(
            [
                "  ▸ 📎 1 media attached (file, 468 KB, image/jpeg)",
                rule,
                "> first",
                "second",
                rule,
                "esc to cancel                           auto · Gemini Neon · high",
            ],
            cursor: 2
        )
        #expect(AgentWorkflowComposerInspection.readiness(busyMultilineMedia, composer: composer, requireIdleFooter: true) == .busy)
        #expect(AgentWorkflowComposerInspection.readiness(busyMultilineMedia, composer: composer, requireIdleFooter: false) == .draft)

        let busyLongMultilineMedia = capture(
            [
                "  ▸ 📎 1 media attached (file, 468 KB, image/jpeg)",
                rule,
                "> line 1",
            ]
                + (2...17).map { "line \($0)" }
                + [
                    rule,
                    "esc to cancel                           auto · Gemini Neon · high",
                ],
            cursor: 2
        )
        #expect(AgentWorkflowComposerInspection.readiness(busyLongMultilineMedia, composer: composer, requireIdleFooter: true) == .busy)

        let idleLongMultilineMentioningEsc = capture(
            [
                "  ▸ 📎 1 media attached (file, 468 KB, image/jpeg)",
                rule,
                "> line 1",
                "esc to cancel",
            ]
                + (3...17).map { "line \($0)" }
                + [
                    rule,
                    "? for shortcuts                         auto · Gemini Neon · high",
                ],
            cursor: 2
        )
        #expect(AgentWorkflowComposerInspection.readiness(idleLongMultilineMentioningEsc, composer: composer, requireIdleFooter: true) == .draft)

        let busyMultilinePlain = capture(
            [
                rule,
                "> first",
                "second",
                rule,
                "esc to cancel                           auto · Gemini Neon · high",
            ],
            cursor: 1
        )
        #expect(AgentWorkflowComposerInspection.readiness(busyMultilinePlain, composer: composer, requireIdleFooter: true) == .busy)

        let idleMultilineMedia = capture(
            [
                "  ▸ 📎 1 media attached (file, 468 KB, image/jpeg)",
                rule,
                "> first",
                "second",
                rule,
                "? for shortcuts                         auto · Gemini Neon · high",
            ],
            cursor: 2
        )
        #expect(AgentWorkflowComposerInspection.readiness(idleMultilineMedia, composer: composer, requireIdleFooter: true) == .draft)

        let idleMultilineMentioningEsc = capture(
            [
                rule,
                "> first",
                "esc to cancel",
                rule,
                "? for shortcuts                         auto · Gemini Neon · high",
            ],
            cursor: 1
        )
        #expect(AgentWorkflowComposerInspection.readiness(idleMultilineMentioningEsc, composer: composer, requireIdleFooter: true) == .draft)

        // Ctrl+O expanded media list ("▾ 📎 N Media(s) attached" + "(ctrl+o to collapse)") must classify as .draft
        // and count all visible items up to AgentWorkflowWire.maximumAttachments.
        let expandedRows = [
            "  ▾ 📎 8 Media(s) attached",
            "    1. file · 134 B · image/jpeg",
            "    2. file · 134 B · image/jpeg",
            "    3. file · 134 B · image/jpeg",
            "    4. file · 134 B · image/jpeg",
            "    5. file · 134 B · image/jpeg",
            "    6. file · 134 B · image/jpeg",
            "    7. file · 134 B · image/jpeg",
            "    8. file · 134 B · image/jpeg",
            "  (ctrl+o to collapse)",
            rule,
            coloredFull,
            rule,
            "? for shortcuts                         auto · Gemini Neon · high",
        ]
        let expandedMedia = capture(expandedRows, cursor: 11)
        #expect(AgentWorkflowComposerInspection.imageNumbers(expandedMedia, composer: composer) == Array(1...8))
        #expect(AgentWorkflowComposerInspection.readiness(expandedMedia, composer: composer, requireIdleFooter: true) == .draft)

        let expanded32Rows = ["  ▾ 📎 32 Media(s) attached"]
            + (1...32).map { "    \($0). file · 134 B · image/jpeg" }
            + [
                "  (ctrl+o to collapse)",
                rule,
                coloredFull,
                rule,
                "? for shortcuts                         auto · Gemini Neon · high",
            ]
        let expanded32 = capture(expanded32Rows, cursor: 35)
        #expect(AgentWorkflowComposerInspection.imageNumbers(expanded32, composer: composer) == Array(1...32))
        #expect(AgentWorkflowComposerInspection.readiness(expanded32, composer: composer, requireIdleFooter: true) == .draft)

        // #4: Shrinking the terminal so the expanded header scrolls off the top must STILL block auto-delivery (.draft)
        // while refusing to confirm an uncounted attachment write (imageNumbers == nil).
        let croppedExpanded = capture(Array(expandedRows.suffix(13)), cursor: 10)
        #expect(AgentWorkflowComposerInspection.readiness(croppedExpanded, composer: composer, requireIdleFooter: true) == .draft)
        #expect(AgentWorkflowComposerInspection.imageNumbers(croppedExpanded, composer: composer) == nil)

        let footerOnlyExpanded = capture(
            [
                "  (ctrl+o to collapse)",
                rule,
                coloredFull,
                rule,
                "? for shortcuts                         auto · Gemini Neon · high",
            ],
            cursor: 2
        )
        #expect(AgentWorkflowComposerInspection.readiness(footerOnlyExpanded, composer: composer, requireIdleFooter: true) == .draft)
        #expect(AgentWorkflowComposerInspection.imageNumbers(footerOnlyExpanded, composer: composer) == nil)

        // #4: Horizontally clipped expanded header (24 cols) with blank line above, clipped collapse footer (20 cols),
        // and clipped collapsed media banner (20 cols) must all block auto-delivery (.draft) while imageNumbers returns nil.
        let rule24 = String(repeating: "─", count: 24)
        let colored24 = "\u{1b}[38;5;69m>\u{1b}[39m \u{1b}[38;5;241mAuto mode: edits & ...\u{1b}[39m"
        let narrowExpanded24 = capture(
            [
                "",
                "  ▾ 📎 8 Media(s) attach",
                "    1. file · 134 B · im",
                "    8. file · 134 B · im",
                "  (ctrl+o to collapse)",
                rule24,
                colored24,
                rule24,
                "? for shortcuts",
            ],
            cursor: 6,
            width: 24
        )
        #expect(AgentWorkflowComposerInspection.readiness(narrowExpanded24, composer: composer, requireIdleFooter: true) == .draft)
        #expect(AgentWorkflowComposerInspection.imageNumbers(narrowExpanded24, composer: composer) == nil)

        let rule20 = String(repeating: "─", count: 20)
        let colored20 = "\u{1b}[38;5;69m>\u{1b}[39m \u{1b}[38;5;241mAuto mode: edi...\u{1b}[39m"
        let narrowExpanded20 = capture(
            [
                "",
                "  ▾ 📎 8 Media(s) at",
                "    1. file · 134 B",
                "  (ctrl+o to collaps",
                rule20,
                colored20,
                rule20,
                "? for shortcuts",
            ],
            cursor: 5,
            width: 20
        )
        #expect(AgentWorkflowComposerInspection.readiness(narrowExpanded20, composer: composer, requireIdleFooter: true) == .draft)
        #expect(AgentWorkflowComposerInspection.imageNumbers(narrowExpanded20, composer: composer) == nil)

        let narrowCollapsed20 = capture(
            [
                "  ▸ 📎 8 media attac",
                rule20,
                colored20,
                rule20,
                "? for shortcuts",
            ],
            cursor: 2,
            width: 20
        )
        #expect(AgentWorkflowComposerInspection.readiness(narrowCollapsed20, composer: composer, requireIdleFooter: true) == .draft)
        #expect(AgentWorkflowComposerInspection.imageNumbers(narrowCollapsed20, composer: composer) == nil)

        // Ordinary transcript scrollback mentioning "media attached" or isolated prose above a blank line must NOT block readiness.
        let scrollbackMention = capture(
            [
                "Fixed the media attached parser in Antigravity.",
                rule,
                coloredFull,
                rule,
                "? for shortcuts                         auto · Gemini Neon · high",
            ],
            cursor: 2
        )
        #expect(AgentWorkflowComposerInspection.readiness(scrollbackMention, composer: composer, requireIdleFooter: true) == .ready)

        let unrelatedCollapseProse = capture(
            [
                "Earlier message",
                "",
                "  (ctrl+o to collapse)",
                rule,
                coloredFull,
                rule,
                "? for shortcuts                         auto · Gemini Neon · high",
            ],
            cursor: 4
        )
        #expect(AgentWorkflowComposerInspection.readiness(unrelatedCollapseProse, composer: composer, requireIdleFooter: true) == .ready)
    }

    @Test("Antigravity 1.6 narrow colored placeholder submits images cleanly and idle staged media allows operator Mark for retry while busy blocks it")
    func antigravity16ImageSubmissionAndOperatorRetryWithStagedMedia() async throws {
        let composer = AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let hostID = UUID()
        let instance = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "antigravity",
            processID: 456,
            processRuntimeID: "501:456:1000:1",
            workspacePane: workspace,
            paneID: "%9",
            conversationID: "",
            displayName: "Feature-2 · agy",
            workingDirectory: "/repo",
            capabilities: .init(maximumInputBytes: 256 * 1_024, mediaTypes: ["image/png", "image/jpeg"]),
            readiness: .ready
        )
        let rule66 = "\u{1b}[38;5;253m" + String(repeating: "─", count: 66) + "\u{1b}[39m"
        let placeholder66 = "\u{1b}[38;5;69m>\u{1b}[39m \u{1b}[38;5;241mAuto mode: edits & safe commands auto-approved (shift+tab to...\u{1b}[39m "
        let idleFooter = "\u{1b}[38;5;241m? for shortcuts\u{1b}[39m                         \u{1b}[38;5;166mauto\u{1b}[38;5;241m · Gemini Neon · high"
        let busyFooter = "esc to cancel                           auto · Gemini Neon · high"

        let makePayload: @Sendable (Int?, Bool) -> String = { mediaCount, busy in
            let header = mediaCount.map { count in
                count == 1
                    ? "\u{1b}[38;5;238m  ▸ 📎 1 media attached (file, 468 KB, image/jpeg)  (ctrl+o to expa"
                    : "\u{1b}[38;5;238m  ▸ 📎 \(count) media attached  (ctrl+o to expand)\u{1b}[39m"
            } ?? ""
            let footer = busy ? busyFooter : idleFooter
            return ["66", "5", "2", "2", "1", "1", "0", "agy"].joined(separator: "\u{1f}")
                + "\n"
                + [header, rule66, placeholder66, rule66, footer].joined(separator: "\n")
                + "\n"
        }

        // Part 1: submitWorkflowInput succeeds with narrow Antigravity 1.6 colored placeholder and 2 images.
        let inputFile = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy16-body-\(UUID()).txt")
        let image1 = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy16-img1-\(UUID()).jpg")
        let image2 = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy16-img2-\(UUID()).jpg")
        try Data("Design test cases".utf8).write(to: inputFile)
        try Data("jpg1".utf8).write(to: image1)
        try Data("jpg2".utf8).write(to: image2)
        defer {
            try? FileManager.default.removeItem(at: inputFile)
            try? FileManager.default.removeItem(at: image1)
            try? FileManager.default.removeItem(at: image2)
        }

        let writes = LockIsolated(0)
        let imagesReadyNumbers = LockIsolated<[Int]?>(nil)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.joined(separator: " ").contains("capture-pane") {
                    let count = writes.value
                    return .init(exitCode: 0, stdout: Data(makePayload(count == 0 ? nil : count, false).utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await launch { writes.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            try await coordinator.tmuxService.submitWorkflowInput(
                instance,
                file: inputFile,
                images: [image1, image2],
                composer: composer,
                requireIdleFooter: true,
                imagesReady: { imagesReadyNumbers.setValue($0) },
                launch: { try $0() }
            )
            #expect(writes.value == 3)
            #expect(imagesReadyNumbers.value == [1, 2])
        }

        // Part 2: Idle Antigravity 1.6 pane with leftover staged media passes verifyIdleForRetry (.draft),
        // while busy Antigravity pane with staged media still rejects (.busy).
        let ledgerURL = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy16-retry-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: ledgerURL) }
        let store = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
        let archive = AgentWorkflowArchive(hostID: hostID, instances: [instance])

        let idleCaptured = try AgentWorkflowTerminalCapture.parse(makePayload(1, false))
        let idleRecovery = AgentWorkflowResultRecovery(
            store: store,
            inspect: { candidate in
                var updated = candidate
                let inspected = AgentWorkflowComposerInspection.inspect(idleCaptured, composer: composer, requireIdleFooter: true)
                updated.readiness = inspected.readiness
                updated.inputIssue = inspected.issue
                return updated
            },
            provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
            originalProcessHasExited: { _ in false }
        )
        let verifiedIdle = try await idleRecovery.verifyIdleForRetry(original: instance, in: archive)
        #expect(verifiedIdle?.readiness == .draft)

        let busyCaptured = try AgentWorkflowTerminalCapture.parse(makePayload(1, true))
        let busyRecovery = AgentWorkflowResultRecovery(
            store: store,
            inspect: { candidate in
                var updated = candidate
                let inspected = AgentWorkflowComposerInspection.inspect(busyCaptured, composer: composer, requireIdleFooter: true)
                updated.readiness = inspected.readiness
                updated.inputIssue = inspected.issue
                return updated
            },
            provider: { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) },
            originalProcessHasExited: { _ in false }
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await busyRecovery.verifyIdleForRetry(original: instance, in: archive)
        }
    }

    @Test("Native Antigravity idle and draft captures", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_AGY_UI_EVIDENCE"] != nil))
    func nativeAntigravityInput() throws {
        let root = try URL(fileURLWithPath: #require(ProcessInfo.processInfo.environment["CTRLX_AGY_UI_EVIDENCE"]))
        let composer = AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        for (file, expected) in [("empty", AgentWorkflowReadiness.ready), ("changed", .ready), ("effort", .ready), ("draft-home", .draft)] {
            let output = try String(contentsOf: root.appendingPathComponent(file + ".txt"), encoding: .utf8)
            let capture = try AgentWorkflowTerminalCapture.parse(output)
            #expect(AgentWorkflowComposerInspection.readiness(capture, composer: composer) == expected)
        }
    }

    @Test("Native Traex TUI capture admits the empty composer", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_TRAEX_INPUT_PROBE"] != nil))
    func nativeTraexCapture() throws {
        let path = try #require(ProcessInfo.processInfo.environment["CTRLX_TRAEX_INPUT_PROBE"])
        let output = try String(contentsOfFile: path, encoding: .utf8)
        let native = try AgentWorkflowTerminalCapture.parse(output)
        let core = CodexPluginCore(distribution: .traex)
        #expect(AgentWorkflowComposerInspection.readiness(native, composer: core.workflowComposer) == .ready)
    }

    @Test("Native pi admits an empty composer and preserves a typed draft", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_PI_UI_EVIDENCE"] != nil))
    func nativePiCapture() throws {
        let root = try URL(fileURLWithPath: #require(ProcessInfo.processInfo.environment["CTRLX_PI_UI_EVIDENCE"]))
        let registry = PluginRegistry()
        registry.attachPaths(CtrlxPaths(stateRootOverride: root.appendingPathComponent("registry")))
        let provider = try #require(registry.makeCore("pi") as? any AgentWorkflowProviding)
        for (file, expected) in [("composer.txt", AgentWorkflowReadiness.ready), ("draft.txt", .unavailable)] {
            let output = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            let native = try AgentWorkflowTerminalCapture.parse(output)
            #expect(AgentWorkflowComposerInspection.readiness(native, composer: provider.workflowComposer) == expected)
        }
    }

    @Test("Native pi receipts pass Host delivery and final-answer verification", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_PI_UI_EVIDENCE"] != nil))
    func nativePiTranscript() async throws {
        struct Turn: Decodable { let sessionID, nativeTurnID, input, answer: String }
        let root = try URL(fileURLWithPath: #require(ProcessInfo.processInfo.environment["CTRLX_PI_UI_EVIDENCE"]))
        let turn = try JSONDecoder().decode(Turn.self, from: Data(contentsOf: root.appendingPathComponent("turn.json")))
        let registry = PluginRegistry()
        registry.attachPaths(CtrlxPaths(stateRootOverride: root.appendingPathComponent("registry")))
        let provider = try #require(registry.makeCore("pi") as? any AgentWorkflowProviding)
        let path = root.appendingPathComponent("session.jsonl").path
        let parser = provider.workflowTranscript(conversationID: turn.sessionID, nativeTurnID: turn.nativeTurnID, prompt: turn.input, candidate: turn.answer)
        let reader = try AgentWorkflowTranscriptFile(path: path, parser: parser)
        let native = PluginWorkflowTurn(nativeTurnID: turn.nativeTurnID, transcriptPath: path)
        let delivery = try #require(await reader.verifyDelivery(native, input: turn.input))
        let completion = try AgentWorkflowTranscriptFile(path: path, parser: parser)
        #expect(try await completion.start(at: delivery))
        let result = try #require(await completion.verifiedOutcome(at: path, hasStop: true))
        #expect(result.0 == .succeeded(turn.answer))
        let wrongInput = try AgentWorkflowTranscriptFile(path: path, parser: parser)
        #expect(try await wrongInput.verifyDelivery(native, input: "Another task") == nil)
    }

    @Test("Traex's rotating dim suggestions are empty input, while typed drafts are retained")
    func traexSuggestions() {
        let composer = AgentWorkflowComposer(prompt: "❯ ", dimPlaceholder: "Ask TRAE CLI to do anything", allowsAnyDimPlaceholder: true)
        for suggestion in ["Ask TRAE CLI to do anything", "Implement {feature}", "Find and fix a bug in @filename"] {
            let empty = capture(["❯ \u{1b}[2m\(suggestion)\u{1b}[0m", ""], cursor: 0)
            #expect(AgentWorkflowComposerInspection.readiness(empty, composer: composer) == .ready)
            let typed = capture(["❯ \(suggestion)", ""], cursor: 0)
            #expect(AgentWorkflowComposerInspection.readiness(typed, composer: composer) == .draft)
        }
        let changed = capture(["❯ \u{1b}[2mImplement {feature}\u{1b}[0m human draft", ""], cursor: 0)
        #expect(AgentWorkflowComposerInspection.readiness(changed, composer: composer) == .draft)
    }

    @Test(arguments: ["claude-code", "antigravity"], [(1, 2), (1, 7), (2, 5)])
    func navigationAcceptsDraftCaretWithoutChangingSubmissionRules(plugin: String, position: (Int, Int)) {
        let composer = plugin == "claude-code" ? claude : AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let rule = String(repeating: "─", count: 80)
        let prompt = plugin == "claude-code" ? "❯ " : "> "
        let (cursor, x) = position
        let rows = cursor == 1 ? [rule, prompt + "draft", rule] : [rule, prompt + "draft", "tail!", rule]
        let normal = capture(rows, cursor: cursor, x: x)
        #expect(AgentWorkflowComposerInspection.inspect(normal, composer: composer, forNavigation: true).readiness == .draft)
        #expect(AgentWorkflowComposerInspection.readiness(normal, composer: composer) == (cursor == 1 && x == 2 ? .draft : .unavailable))
        let copying = capture(rows, cursor: cursor, x: x, copyMode: true)
        #expect(AgentWorkflowComposerInspection.inspect(copying, composer: composer, forNavigation: true).readiness == .unavailable)
        let unknown = capture(["unknown", prompt + "draft", "unknown"], cursor: 1, x: x)
        #expect(AgentWorkflowComposerInspection.inspect(unknown, composer: composer, forNavigation: true).readiness == .unavailable)
    }

    @Test
    func navigationRecognizesClaudesTitledMultilineComposer() {
        let top = String(repeating: "─", count: 20) + " Claude " + String(repeating: "─", count: 52)
        let rule = String(repeating: "─", count: 80)
        let screen = capture([top, "❯ draft", "tail!", rule], cursor: 2, x: 5)
        #expect(AgentWorkflowComposerInspection.inspect(screen, composer: claude, forNavigation: true).readiness == .draft)
        #expect(AgentWorkflowComposerInspection.readiness(screen, composer: claude) == .unavailable)
    }

    @Test(arguments: ["claude-code", "antigravity"], ["tail!", "> abc", "❯ abc", "  > abc"])
    func navigationFindsTheBorderedPromptInsteadOfAQuotedContinuation(plugin: String, continuation: String) {
        let composer = plugin == "claude-code" ? claude : AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let rule = String(repeating: "─", count: 80)
        let prompt = composer.prompt
        let tops = plugin == "claude-code" ? [rule, String(repeating: "─", count: 20) + " Claude " + String(repeating: "─", count: 52)] : [rule]
        for top in tops {
            let rows = [top, prompt + "first", continuation, prompt + "nested quote", rule]
            for (cursor, x) in [(1, 7), (2, 5), (3, 8)] {
                let screen = capture(rows, cursor: cursor, x: x)
                #expect(AgentWorkflowComposerInspection.inspect(screen, composer: composer, forNavigation: true).readiness == .draft)
                #expect(AgentWorkflowComposerInspection.readiness(screen, composer: composer) == .unavailable)
                #expect(AgentWorkflowComposerInspection.inspect(capture(rows, cursor: cursor, x: x, copyMode: true), composer: composer, forNavigation: true).readiness == .unavailable)
            }
        }
        // Separate complete inputs remain valid; an unbordered dialog does not.
        let other = capture([rule, prompt + "old", rule, prompt + "unknown", rule], cursor: 3, x: 5)
        #expect(AgentWorkflowComposerInspection.inspect(other, composer: composer, forNavigation: true).readiness == .draft)
        let unbordered = capture([rule, prompt + "old", rule, "dialog", prompt + "unknown", rule], cursor: 4, x: 5)
        #expect(AgentWorkflowComposerInspection.inspect(unbordered, composer: composer, forNavigation: true).readiness == .unavailable)
    }

    private func capture(_ rows: [String], cursor: Int, x: Int = 2, width: Int = 80, paste: Bool? = true, copyMode: Bool = false, visible: Bool = true) -> AgentWorkflowTerminalCapture {
        .init(
            ansi: rows.joined(separator: "\n") + "\n",
            width: width,
            height: rows.count,
            cursorX: x,
            cursorY: cursor,
            cursorVisible: visible,
            bracketedPaste: paste,
            inCopyMode: copyMode,
            foregroundCommand: "agent"
        )
    }

    @Test(arguments: ["codex", "claude"])
    func imageStagingRequiresTheExactVisibleAttachments(agent: String) {
        let composer = agent == "codex" ? codex : claude
        let prefix = composer.prompt
        let staged = capture([prefix + "[Image #1] [Image #2]", ""], cursor: 0, x: 24)
        #expect(AgentWorkflowComposerInspection.hasImages(staged, composer: composer, count: 2))
        #expect(!AgentWorkflowComposerInspection.hasImages(staged, composer: composer, count: 1))
        for text in ["[Image #1] not my draft", "[Image #2]", "[Image #1] [Image #2] changed", "/tmp/image.png"] {
            let other = capture([prefix + text, ""], cursor: 0, x: 24)
            #expect(!AgentWorkflowComposerInspection.hasImages(other, composer: composer, count: 2))
        }
        let wrapped = capture([prefix + "[Image #1] [Image #2]", "  [Image #3]", ""], cursor: 1, x: 12)
        #expect(AgentWorkflowComposerInspection.hasImages(wrapped, composer: composer, count: 3))
        let later = capture([prefix + "[Image #3] [Image #5]", ""], cursor: 0, x: 24)
        #expect(AgentWorkflowComposerInspection.imageNumbers(later, composer: composer) == [3, 5])
        let repeated = capture([prefix + "[Image #3] [Image #3]", ""], cursor: 0, x: 24)
        #expect(AgentWorkflowComposerInspection.imageNumbers(repeated, composer: composer) == nil)
        let copying = capture([prefix + "[Image #1] [Image #2]", ""], cursor: 0, copyMode: true)
        #expect(!AgentWorkflowComposerInspection.hasImages(copying, composer: composer, count: 2))
    }

    @Test
    func legacyModeKeepsComposerChecksAndDoesNotRetryReadyInput() async throws {
        let empty = capture(["› \u{1b}[2mAsk Codex to do anything\u{1b}[0m", ""], cursor: 0, paste: nil)
        var reads = 0
        let settled = try await AgentWorkflowComposerInspection.settledCapture(composer: codex) {
            reads += 1
            return empty
        }
        #expect(reads == 1)
        #expect(AgentWorkflowComposerInspection.inspect(settled, composer: codex).readiness == .ready)
        #expect(AgentWorkflowComposerInspection.inspect(settled, composer: codex).issue == nil)
        let draft = capture(["› unsent text", ""], cursor: 0, paste: nil)
        #expect(AgentWorkflowComposerInspection.readiness(draft, composer: codex) == .draft)
        let rule = String(repeating: "─", count: 80)
        let claudeEmpty = capture([rule, "❯ \u{1b}[7m \u{1b}[0m", rule], cursor: 1, paste: nil, visible: false)
        #expect(AgentWorkflowComposerInspection.readiness(claudeEmpty, composer: claude) == .ready)
        let images = capture(["› [Image #1] [Image #2]", ""], cursor: 0, x: 24, paste: nil)
        #expect(AgentWorkflowComposerInspection.hasImages(images, composer: codex, count: 2))
        let wrongImages = capture(["› [Image #1] other draft", ""], cursor: 0, x: 24, paste: nil)
        #expect(!AgentWorkflowComposerInspection.hasImages(wrongImages, composer: codex, count: 1))
    }

    @Test
    func unavailableInputExplainsTheFailedCheck() {
        let rows = ["› \u{1b}[2mAsk Codex to do anything\u{1b}[0m", ""]
        let cases: [(AgentWorkflowTerminalCapture, String)] = [
            (capture(rows, cursor: 0, copyMode: true), "copy mode"),
            (capture(rows, cursor: 0, paste: false), "paste mode"),
            (capture(rows, cursor: 0, x: 5, paste: nil), "start of the Agent input"),
            (capture(rows, cursor: 0, paste: nil, visible: false), "cursor is not visible"),
            (capture(["$ ", ""], cursor: 0, paste: nil), "prompt was not recognized"),
        ]
        for (terminal, reason) in cases {
            let inspection = AgentWorkflowComposerInspection.inspect(terminal, composer: codex)
            #expect(inspection.readiness == .unavailable)
            #expect(inspection.issue?.contains(reason) == true)
        }
    }

    @Test
    func nativeCodexPlaceholderIsEmptyButIdenticalDraftIsNot() {
        // Empty composer captured from Codex 0.163.0. Text alone is ambiguous
        // after the user types the placeholder and moves the cursor to Home.
        let prefix = ["", "  >_ \u{1b}[1mOpenAI Codex\u{1b}[0;2m (v0.163.0)\u{1b}[0m", "", "", ""]
        let empty = capture(prefix + ["\u{1b}[1m›\u{1b}[0m \u{1b}[2mAsk Codex to do anything\u{1b}[0m", ""], cursor: 5)
        #expect(AgentWorkflowComposerInspection.readiness(empty, composer: codex) == .ready)
        let draft = capture(prefix + ["› Ask Codex to do anything", ""], cursor: 5)
        #expect(AgentWorkflowComposerInspection.readiness(draft, composer: codex) == .draft)
    }

    @Test
    func nativeClaudeEmptyComposerAndHomePositionDraft() {
        // Claude Code 2.1.308 uses NBSP after ❯ and a full-width rule either side.
        let rule = String(repeating: "─", count: 80)
        for text in ["", "workflow draft", "你好 🐈"] {
            let terminal = capture([rule, "❯\u{a0}\(text)", rule, "  ⏵⏵ auto mode on (shift+tab to cycle)"], cursor: 1)
            #expect(AgentWorkflowComposerInspection.readiness(terminal, composer: claude) == (text.isEmpty ? .ready : .draft))
        }
    }

    @Test
    func blankFirstLineDoesNotHideMultilineDraft() {
        let rule = String(repeating: "─", count: 80)
        let terminal = capture([rule, "❯ ", "  important unsent text", rule], cursor: 1)
        #expect(AgentWorkflowComposerInspection.readiness(terminal, composer: claude) == .draft)
    }

    @Test
    func nativeClaudeInverseCaretAcceptsOnlyEmptyInput() {
        // Native 2.1.308 capture: cursor_flag=0 and an inverse blank at x=2.
        let rule = "\u{1b}[38;5;244m" + String(repeating: "─", count: 140)
        let caret = "\u{1b}[39m❯\u{a0}\u{1b}[7m \u{1b}[0m"
        let empty = capture([rule, caret, rule, "manual mode on"], cursor: 1, width: 140, visible: false)
        #expect(AgentWorkflowComposerInspection.readiness(empty, composer: claude) == .ready)
        let draft = capture([rule, caret + "draft", rule], cursor: 1, width: 140, visible: false)
        #expect(AgentWorkflowComposerInspection.readiness(draft, composer: claude) == .draft)
        let multiline = capture([rule, caret, "  unsent second line", rule], cursor: 1, width: 140, visible: false)
        #expect(AgentWorkflowComposerInspection.readiness(multiline, composer: claude) == .draft)
        let ordinary = AgentWorkflowComposer(prompt: "❯ ", enclosedByRules: true)
        #expect(AgentWorkflowComposerInspection.readiness(empty, composer: ordinary) == .unavailable)
    }

    @Test("A renamed Claude conversation still accepts automatic input when its composer is empty", arguments: [42, 115])
    func nativeClaudeTitledComposer(width: Int) {
        // Claude Code 2.1.330 puts its title against the right edge of the top rule.
        let color = "\u{1b}[38;5;244m"
        let title = String(repeating: "─", count: width - 21) + " CtrlX 中文会话 123 ─"
        let upper = color + title
        let lower = color + String(repeating: "─", count: width)
        let caret = "\u{1b}[39m❯\u{a0}\u{1b}[7m \u{1b}[0m"
        func readiness(_ rows: [String]) -> AgentWorkflowReadiness {
            AgentWorkflowComposerInspection.readiness(capture(rows, cursor: 1, width: width, visible: false), composer: claude)
        }

        #expect(readiness([upper, caret, lower]) == .ready)
        #expect(readiness([upper, caret + "unsent draft", lower]) == .draft)
        #expect(readiness([upper, caret, "unsent second line", lower]) == .draft)
        #expect(readiness([title, caret, lower]) == .draft)
        #expect(readiness([upper, caret, upper]) == .draft)
    }

    @Test
    func pendingQuestionsBlockAnOtherwiseEmptyComposer() {
        let terminal = capture(["Queued follow-up inputs", "? 1 question", "", "› \u{1b}[2mAsk Codex to do anything"], cursor: 3)
        #expect(AgentWorkflowComposerInspection.readiness(terminal, composer: codex) == .awaitingHuman)
    }

    @Test
    func unusableInputModesAndUnknownLayoutsAreRejected() {
        let rule = String(repeating: "─", count: 80)
        let lines = [rule, "❯ ", rule]
        for terminal in [capture(lines, cursor: 1, paste: false), capture(lines, cursor: 1, copyMode: true), capture(lines, cursor: 1, visible: false), capture(lines, cursor: 1, x: 4), capture(["shell> ", "", ""], cursor: 0)] {
            #expect(AgentWorkflowComposerInspection.readiness(terminal, composer: claude) == .unavailable)
        }
    }

    @Test
    func tabFitRedrawSettlesBeforeInspectingEmptyInput() async throws {
        // Native Codex 0.166.0: after Fit the cursor temporarily points at
        // an empty row, then returns to the unchanged dim placeholder.
        let redrawing = capture(["OpenAI Codex", "", "", "", ""], cursor: 2)
        let empty = capture(["OpenAI Codex", "", "› \u{1b}[2mAsk Codex to do anything\u{1b}[0m", "", ""], cursor: 2)
        #expect(AgentWorkflowComposerInspection.readiness(redrawing, composer: codex) == .unavailable)
        var reads = 0
        let result = try await AgentWorkflowComposerInspection.settledCapture(composer: codex) {
            reads += 1
            return reads == 1 ? redrawing : empty
        }
        #expect(reads == 2)
        #expect(AgentWorkflowComposerInspection.readiness(result, composer: codex) == .ready)
    }

    @Test(arguments: ["ready", "draft", "question", "copy-mode"])
    func knownInputStatesAreNotRetried(scenario: String) async throws {
        let snapshot: AgentWorkflowTerminalCapture
        switch scenario {
        case "draft": snapshot = capture(["› unsent task", ""], cursor: 0)
        case "question": snapshot = capture(["Queued follow-up inputs", "", "› \u{1b}[2mAsk Codex to do anything"], cursor: 2)
        default: snapshot = capture(["› \u{1b}[2mAsk Codex to do anything", ""], cursor: 0, copyMode: scenario == "copy-mode")
        }
        var reads = 0
        let result = try await AgentWorkflowComposerInspection.settledCapture(composer: codex) {
            reads += 1
            return snapshot
        }
        #expect(reads == 1)
        #expect(result.ansi == snapshot.ansi)
        #expect(AgentWorkflowComposerInspection.readiness(result, composer: codex) == AgentWorkflowComposerInspection.readiness(snapshot, composer: codex))
    }

    @Test
    func unknownInputDoesNotWaitIndefinitelyOrBecomeReady() async throws {
        let snapshot = capture(["", "", ""], cursor: 1)
        var reads = 0
        let result = try await AgentWorkflowComposerInspection.settledCapture(composer: codex) {
            reads += 1
            return snapshot
        }
        #expect(reads == 5)
        #expect(AgentWorkflowComposerInspection.readiness(result, composer: codex) == .unavailable)
    }

    @Test
    func cancelledRedrawWaitDoesNotReadAgain() async throws {
        let snapshot = capture(["", "", ""], cursor: 1)
        var reads = 0
        let task = Task {
            try await AgentWorkflowComposerInspection.settledCapture(composer: codex) {
                reads += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return snapshot
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(reads == 1)
    }

    @Test
    func identityFailureDuringRedrawIsNotSuppressed() async throws {
        let snapshot = capture(["", "", ""], cursor: 1)
        var reads = 0
        let error = AgentWorkflowError("The pane was replaced.")
        await #expect(throws: error) {
            try await AgentWorkflowComposerInspection.settledCapture(composer: codex) {
                reads += 1
                if reads > 1 {
                    throw error
                }
                return snapshot
            }
        }
        #expect(reads == 2)
    }

    // MARK: - Codex 0.180+ startup splash, pre-bootstrap & redraw regressions (TC2, TC3, TC10, TC12)

    private func codex0180Screen(
        statusLine: String = "~/Projects/coding/ctrlx/.worktrees/bugfix",
        bodyLine: String? = nil,
        bootstrapped: Bool = false,
        emptyStatusLineConfig: Bool = false,
        typedDraft: String? = nil,
        nonDimPlaceholder: Bool = false,
        multilineSecondLine: String? = nil,
        conversationLine: String? = nil,
        aboveBannerLine: String? = nil,
        cursorYOverride: Int? = nil,
        cursorXOverride: Int? = nil,
        cursorVisible: Bool = true,
        inCopyMode: Bool = false
    ) -> AgentWorkflowTerminalCapture {
        let width = 120
        let height = 40
        let rule = "\u{1b}[38;2;128;128;128m" + String(repeating: "─", count: width) + "\u{1b}[39m"
        var rows = Array(repeating: "", count: height)
        if let aboveBannerLine {
            rows[0] = aboveBannerLine
        }
        rows[1] = "  \u{1b}[38;2;28;100;200;49m>_ \u{1b}[1m\u{1b}[39;49mOpenAI Codex\u{1b}[22m\u{1b}[2m (v0.180.1)\u{1b}[0m"
        rows[2] = "     \u{1b}[2m\(statusLine)\u{1b}[0m"
        if let bodyLine {
            rows[4] = "  \(bodyLine)"
        }
        if let conversationLine {
            rows[6] = "  \(conversationLine)"
        }
        // 17-row Braille ASCII logo (rows 11...27) matching live codex-cli 0.180+.
        let brailleLine = "                                          ⣿⣶⣤⣀⠀⠀⠀⣀⣤⣶⣿"
        for idx in 11...27 {
            rows[idx] = brailleLine
        }
        let promptRow = (bootstrapped && !emptyStatusLineConfig) ? 36 : 37
        let promptANSI: String = if let typedDraft {
            "\u{1b}[1m\u{1b}[39m›\u{1b}[0m \(typedDraft)"
        } else if nonDimPlaceholder {
            "\u{1b}[1m\u{1b}[39m›\u{1b}[0m Ask Codex to do anything"
        } else {
            "\u{1b}[1m\u{1b}[39m›\u{1b}[0m \u{1b}[2mAsk Codex to do anything\u{1b}[0m"
        }
        rows[promptRow - 1] = rule
        rows[promptRow] = promptANSI
        if let multilineSecondLine, promptRow + 2 < height {
            rows[promptRow + 1] = "  \(multilineSecondLine)"
            rows[promptRow + 2] = rule
        } else {
            rows[promptRow + 1] = rule
            if bootstrapped {
                if emptyStatusLineConfig {
                    rows[39] = "  \u{1b}[1m←\u{1b}[0m for agents · \u{1b}[1m?\u{1b}[0m for shortcuts                                          100% context left · ⚠ 2 warnings · \u{1b}[1mf2\u{1b}[0m to view"
                } else {
                    rows[38] = "\u{1b}[39m  \u{1b}[38;2;246;226;183mGPT-6.3 Astra default fast\u{1b}[39m · \u{1b}[38;2;171;223;167m/Users/zengjice/Projects/coding/ctrlx/.worktrees/bugfix\u{1b}[39m"
                    rows[39] = "  \u{1b}[1m←\u{1b}[0m for agents · \u{1b}[1m?\u{1b}[0m for shortcuts                                                               ⚠ \u{1b}[38;2;196;167;103m1 warning\u{1b}[39m · \u{1b}[1mf2\u{1b}[0m to view"
                }
            } else {
                rows[39] = "  ? for shortcuts"
            }
        }
        return .init(
            ansi: rows.joined(separator: "\n") + "\n",
            width: width,
            height: height,
            cursorX: cursorXOverride ?? 2,
            cursorY: cursorYOverride ?? promptRow,
            cursorVisible: cursorVisible,
            bracketedPaste: true,
            inCopyMode: inCopyMode,
            foregroundCommand: "codex"
        )
    }

    @Test("TC2/TC10/TC12: Codex 0.180+ pre-bootstrap F1 is transitional unavailable, bootstrapped F5 is splash skeleton, redraw F3/F4 are unavailable, drafts/copy-mode/conversations stay accurate")
    func codex0180PreBootstrapAndBootstrappedSplashClassification() {
        let codexComposer = CodexPluginCore().workflowComposer

        // F1: pre-bootstrap 120x40 screen (banner + cwd + 17-row Braille logo + rules + ? for shortcuts only).
        let f1 = codex0180Screen(bootstrapped: false)
        let f1Result = AgentWorkflowComposerInspection.inspect(f1, composer: codexComposer)
        #expect(f1Result.readiness == .unavailable)
        #expect(!f1Result.isStartupSplashSkeleton)
        #expect(f1Result.issue?.contains("starting up") == true)

        // F3: mid-redraw cursor desync (prompt moved to row 36, cursor stuck on row 37 bottom rule).
        let f3 = codex0180Screen(bootstrapped: true, cursorYOverride: 37)
        let f3Result = AgentWorkflowComposerInspection.inspect(f3, composer: codexComposer)
        #expect(f3Result.readiness == .unavailable)
        #expect(!f3Result.isStartupSplashSkeleton)

        // F4: mid-redraw hidden cursor.
        let f4 = codex0180Screen(bootstrapped: true, cursorYOverride: 38, cursorXOverride: 72, cursorVisible: false)
        let f4Result = AgentWorkflowComposerInspection.inspect(f4, composer: codexComposer)
        #expect(f4Result.readiness == .unavailable)
        #expect(!f4Result.isStartupSplashSkeleton)

        // F5: bootstrapped splash (default model/cwd status bar and empty tui.status_line=[] config).
        let f5Default = codex0180Screen(bootstrapped: true)
        let f5DefaultResult = AgentWorkflowComposerInspection.inspect(f5Default, composer: codexComposer)
        #expect(f5DefaultResult.readiness == .ready)
        #expect(f5DefaultResult.isStartupSplashSkeleton)

        let f5NoStatusLine = codex0180Screen(bootstrapped: true, emptyStatusLineConfig: true)
        let f5NoStatusLineResult = AgentWorkflowComposerInspection.inspect(f5NoStatusLine, composer: codexComposer)
        #expect(f5NoStatusLineResult.readiness == .ready)
        #expect(f5NoStatusLineResult.isStartupSplashSkeleton)

        // F6 (TC12): real conversation output or scrolled history above banner settles immediately (not splash).
        let f6Conversation = codex0180Screen(bootstrapped: true, conversationLine: "• Earlier assistant reply")
        let f6ConversationResult = AgentWorkflowComposerInspection.inspect(f6Conversation, composer: codexComposer)
        #expect(f6ConversationResult.readiness == .ready)
        #expect(!f6ConversationResult.isStartupSplashSkeleton)

        let f6Scrolled = codex0180Screen(bootstrapped: true, aboveBannerLine: "Scrolled output above banner")
        let f6ScrolledResult = AgentWorkflowComposerInspection.inspect(f6Scrolled, composer: codexComposer)
        #expect(f6ScrolledResult.readiness == .ready)
        #expect(!f6ScrolledResult.isStartupSplashSkeleton)

        // TC10: typed draft, non-dim placeholder, multiline draft, and copy mode remain protected.
        let typedOnF1 = codex0180Screen(bootstrapped: false, typedDraft: "fix bug")
        #expect(AgentWorkflowComposerInspection.inspect(typedOnF1, composer: codexComposer).readiness == .draft)

        let nonDimOnF5 = codex0180Screen(bootstrapped: true, nonDimPlaceholder: true)
        #expect(AgentWorkflowComposerInspection.inspect(nonDimOnF5, composer: codexComposer).readiness == .draft)

        let multilineOnF5 = codex0180Screen(bootstrapped: true, typedDraft: "line 1", multilineSecondLine: "line 2")
        #expect(AgentWorkflowComposerInspection.inspect(multilineOnF5, composer: codexComposer).readiness == .draft)

        let copyModeOnF5 = codex0180Screen(bootstrapped: true, inCopyMode: true)
        let copyResult = AgentWorkflowComposerInspection.inspect(copyModeOnF5, composer: codexComposer)
        #expect(copyResult.readiness == .unavailable)
        #expect(copyResult.issue == "The terminal is in tmux copy mode. Exit copy mode in the Agent tab, then try again.")
    }

    @Test(
        "TC3: Codex 0.180+ startup busy screens with Braille logo and composer rules remain unavailable",
        arguments: [
            ("loading", nil),
            ("~/project", "Resuming session…"),
            ("~/project", "Resuming session..."),
            ("~/project", "Forking session…"),
            ("~/project", "Forking session..."),
        ] as [(String, String?)]
    )
    func codex0180StartupBusyScreensWithLogoAndRulesAreNotReady(statusLine: String, bodyLine: String?) {
        let codexComposer = CodexPluginCore().workflowComposer
        for bootstrapped in [false, true] {
            let busyScreen = codex0180Screen(statusLine: statusLine, bodyLine: bodyLine, bootstrapped: bootstrapped)
            let inspection = AgentWorkflowComposerInspection.inspect(busyScreen, composer: codexComposer)
            #expect(inspection.readiness == .unavailable)
            #expect(!inspection.isStartupSplashSkeleton)
        }
        // Once startup completes without the busy line, bootstrapped splash becomes ready.
        let settled = codex0180Screen(statusLine: "~/project", bodyLine: nil, bootstrapped: true)
        let settledInspection = AgentWorkflowComposerInspection.inspect(settled, composer: codexComposer)
        #expect(settledInspection.readiness == .ready)
        #expect(settledInspection.isStartupSplashSkeleton)
    }

    @Test("Round 1 #4: submitWorkflowInput defers late F3/F4 redraw and busy before launch, keeps draft/question/copy-mode/post-image fail-closed")
    func submitWorkflowInputDefersLateRedrawAndBusyWhilePreservingFailClosedGuards() async throws {
        let payload: @Sendable (AgentWorkflowTerminalCapture) -> String = { capture in
            let header = [
                String(capture.width),
                String(capture.height),
                String(capture.cursorX),
                String(capture.cursorY),
                capture.cursorVisible ? "1" : "0",
                capture.bracketedPaste == nil ? "" : (capture.bracketedPaste == true ? "1" : "0"),
                capture.inCopyMode ? "1" : "0",
                capture.foregroundCommand,
            ].joined(separator: "\u{1f}")
            return header + "\n" + capture.ansi
        }

        let codexComposer = CodexPluginCore().workflowComposer
        let agyComposer = AntigravityPluginCore(sidecar: EchoPluginCore()).workflowComposer
        let f3 = codex0180Screen(bootstrapped: true, cursorYOverride: 37)
        let f4 = codex0180Screen(bootstrapped: true, cursorYOverride: 38, cursorXOverride: 72, cursorVisible: false)
        let f5 = codex0180Screen(bootstrapped: true)
        let draftScreen = codex0180Screen(bootstrapped: true, typedDraft: "manual edit")
        let copyModeScreen = codex0180Screen(bootstrapped: true, inCopyMode: true)
        let rule80 = String(repeating: "─", count: 80)
        let questionCapture = capture(
            ["Queued follow-up inputs", "? 1 question", "", "› \u{1b}[2mAsk Codex to do anything"],
            cursor: 3
        )
        #expect(AgentWorkflowComposerInspection.inspect(questionCapture, composer: codexComposer).readiness == .awaitingHuman)

        let agyBusyCapture = AgentWorkflowTerminalCapture(
            ansi: [
                "  Antigravity",
                rule80,
                "\u{1b}[39m> \u{1b}[90mType your message\u{1b}[39m",
                rule80,
                "  Running tool · esc to cancel",
            ].joined(separator: "\n") + "\n",
            width: 80,
            height: 5,
            cursorX: 2,
            cursorY: 2,
            cursorVisible: true,
            bracketedPaste: true,
            inCopyMode: false,
            foregroundCommand: "agy"
        )
        #expect(AgentWorkflowComposerInspection.inspect(agyBusyCapture, composer: agyComposer, requireIdleFooter: true).readiness == .busy)

        // Part 1: Runner + AgentWorkflowTerminalTransport + REAL TmuxService.submitWorkflowInput:
        // Upstream inspect returns .ready; submitWorkflowInput sees F3/F4 across all 5 settle samples,
        // defers with 0 writes (keeps .pending & .running), then recovers on F5 and submits ONCE.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-4-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let roomID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let pane = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obs = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 9_401,
            processRuntimeID: "9401:1:0",
            workspacePane: pane,
            paneID: "%94",
            conversationID: "",
            displayName: "Codex QA",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
        let inst = try #require(try await store.reconcile([obs]).first)
        let node = AgentWorkflowNode(name: "QA", agentInstanceID: inst.id, input: .init(text: "Design tests"))
        let def = try await store.saveDefinition(
            .init(name: "Late Redraw", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Go")),
            expectedRevision: nil
        )
        let run = try await store.start(
            definitionID: def.id,
            expectedRevision: def.revision,
            requestID: UUID(),
            now: Date(),
            authorizationExpiresAt: Date().addingTimeInterval(3_600),
            startRoomID: roomID
        )

        let captureCalls = LockIsolated(0)
        let currentScreen = LockIsolated(f3)
        let launches = LockIsolated(0)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.joined(separator: " ").contains("capture-pane") {
                    let n = captureCalls.withValue { v -> Int in
                        v += 1
                        return v
                    }
                    let screen = currentScreen.value
                    // Alternate F3 and F4 across the first 5 samples when injecting redraw.
                    let chosen = (screen == f3 && n.isMultiple(of: 2)) ? f4 : screen
                    return .init(exitCode: 0, stdout: Data(payload(chosen).utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await launch { launches.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            let delivery = AgentWorkflowTerminalTransport(
                store: store,
                gate: .init(),
                temporaryDirectory: root.appendingPathComponent("input"),
                inspect: { $0 },
                submit: { live, file, images, beforeWrite, imagesReady in
                    try await coordinator.tmuxService.submitWorkflowInput(
                        live,
                        file: file,
                        images: images,
                        composer: codexComposer,
                        requireIdleFooter: true,
                        deferTransientReadiness: true,
                        imagesReady: imagesReady,
                        launch: beforeWrite
                    )
                },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            let runner = AgentWorkflowRunner(
                store: store,
                transport: delivery.transport,
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            defer { Task { await runner.shutdown() } }

            await runner.schedule(runID: run.id)
            for _ in 0..<400 {
                if captureCalls.value >= 5, try await store.snapshot().runs[0].instances.first?.readiness == .unavailable {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let afterRedraw = try await store.snapshot().runs[0]
            #expect(captureCalls.value >= 5)
            #expect(afterRedraw.status == .running)
            #expect(afterRedraw.invocations.first?.status == .pending)
            #expect(afterRedraw.instances.first?.readiness == .unavailable)
            #expect(launches.value == 0)

            // Recover to F5 -> refresh & reschedule submits ONCE without Continue.
            currentScreen.setValue(f5)
            _ = try await store.reconcile([obs])
            await runner.schedule(runID: run.id)
            for _ in 0..<300 {
                if try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(try await store.snapshot().runs[0].invocations.first?.status == .awaitingAcceptance)
            #expect(launches.value == 1)

            // Part 2: Direct submitWorkflowInput contract checks for busy, draft, awaitingHuman, copyMode, and post-image failure.
            let bodyFile = root.appendingPathComponent("body.txt")
            let imgFile = root.appendingPathComponent("img.jpg")
            try Data("Hello".utf8).write(to: bodyFile)
            try Data("img".utf8).write(to: imgFile)

            // Pre-launch busy with deferTransientReadiness: true -> AgentWorkflowRetryDeferredError(readiness: .busy), 0 launches.
            currentScreen.setValue(agyBusyCapture)
            let beforeBusyLaunches = launches.value
            do {
                try await coordinator.tmuxService.submitWorkflowInput(
                    inst,
                    file: bodyFile,
                    images: [],
                    composer: agyComposer,
                    requireIdleFooter: true,
                    deferTransientReadiness: true,
                    imagesReady: { _ in },
                    launch: { try $0() }
                )
                Issue.record("Expected AgentWorkflowRetryDeferredError for busy")
            } catch let error as AgentWorkflowRetryDeferredError {
                #expect(error.readiness == .busy)
            }
            #expect(launches.value == beforeBusyLaunches)

            // Preserved default (`deferTransientReadiness: false`): pre-launch busy throws plain AgentWorkflowError.
            await #expect(throws: AgentWorkflowError.self) {
                try await coordinator.tmuxService.submitWorkflowInput(
                    inst,
                    file: bodyFile,
                    images: [],
                    composer: agyComposer,
                    requireIdleFooter: true,
                    imagesReady: { _ in },
                    launch: { try $0() }
                )
            }
            #expect(launches.value == beforeBusyLaunches)

            // Pre-launch draft, awaitingHuman, and copyMode -> plain AgentWorkflowError (NOT deferred), 0 launches.
            for hardFailScreen in [draftScreen, questionCapture, copyModeScreen] {
                currentScreen.setValue(hardFailScreen)
                let beforeCount = launches.value
                do {
                    try await coordinator.tmuxService.submitWorkflowInput(
                        inst,
                        file: bodyFile,
                        images: [],
                        composer: codexComposer,
                        requireIdleFooter: true,
                        deferTransientReadiness: true,
                        imagesReady: { _ in },
                        launch: { try $0() }
                    )
                    Issue.record("Expected plain AgentWorkflowError")
                } catch is AgentWorkflowRetryDeferredError {
                    Issue.record("Draft, awaitingHuman, and copyMode must NEVER defer")
                } catch is AgentWorkflowError {
                    // Expected fail-closed error.
                }
                #expect(launches.value == beforeCount)
            }

            // Post-first-image busy -> plain AgentWorkflowError (NOT deferred) after image launch started.
            let postImageLaunches = LockIsolated(0)
            let agyReadyCapture = AgentWorkflowTerminalCapture(
                ansi: [
                    "  Antigravity",
                    rule80,
                    "> ",
                    rule80,
                    "? for shortcuts   auto · Gemini 4 Neon · xhigh",
                ].joined(separator: "\n") + "\n",
                width: 80,
                height: 5,
                cursorX: 2,
                cursorY: 2,
                cursorVisible: true,
                bracketedPaste: true,
                inCopyMode: false,
                foregroundCommand: "agy"
            )
            #expect(AgentWorkflowComposerInspection.inspect(agyReadyCapture, composer: agyComposer, requireIdleFooter: true).readiness == .ready)
            let agyInstance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "antigravity",
                processID: 9_402,
                processRuntimeID: "9402:1:0",
                workspacePane: pane,
                paneID: "%94",
                conversationID: "conv-agy",
                displayName: "agy",
                workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 100_000, mediaTypes: ["image/jpeg"]),
                readiness: .ready
            )
            currentScreen.setValue(agyReadyCapture)
            do {
                try await coordinator.tmuxService.submitWorkflowInput(
                    agyInstance,
                    file: bodyFile,
                    images: [imgFile],
                    composer: agyComposer,
                    requireIdleFooter: true,
                    deferTransientReadiness: true,
                    imagesReady: { _ in },
                    launch: { action in
                        try action()
                        postImageLaunches.withValue { $0 += 1 }
                        currentScreen.setValue(agyBusyCapture)
                    }
                )
                Issue.record("Expected post-image failure")
            } catch is AgentWorkflowRetryDeferredError {
                Issue.record("Failure after image launch started must NEVER defer")
            } catch is AgentWorkflowError {
                // Expected fail-closed post-commit error.
            }
            #expect(postImageLaunches.value == 1)
        }
    }
}
