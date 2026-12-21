#if os(macOS)
    import Clocks
    import ConcurrencyExtras
    import CtrlxCommon
    import CtrlxNetworking
    import Dependencies
    import Foundation
    import Observation
    import Testing
    @testable import CtrlxServerFeature

    @Suite("Terminal title stabilization")
    struct TerminalTitleStabilizerTests {
        @Test("Braille activity frames collapse to one semantic title")
        func stripsBrailleSpinnerPrefix() {
            for title in ["⠇ coding", "⠏ coding", "⠋ coding", "⠙ coding", "⠸ coding"] {
                #expect(TerminalTitleStabilizer.stabilize(title) == "coding")
            }
        }

        @Test("Only a separated non-empty Braille prefix is transient")
        func preservesMeaningfulTitles() {
            #expect(TerminalTitleStabilizer.stabilize("coding") == "coding")
            #expect(TerminalTitleStabilizer.stabilize("⠇coding") == "⠇coding")
            #expect(TerminalTitleStabilizer.stabilize("⠇  ") == "⠇  ")
            #expect(TerminalTitleStabilizer.stabilize("● coding") == "● coding")
        }

        @Test("Whitespace after the transient glyph is removed")
        func removesSeparatorWhitespace() {
            #expect(TerminalTitleStabilizer.stabilize("⠦  中文会话") == "中文会话")
            #expect(TerminalTitleStabilizer.stabilize("⠦\tbuild") == "build")
        }

        @Test("MirrorWindowManager ignores identical and spinner-only title updates")
        @MainActor
        func mirrorWindowManagerTitleEqualityGuard() {
            withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
            } operation: {
                let tmux = TmuxService()
                let streams = PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager())
                let manager = MirrorWindowManager(
                    settings: AppSettings(),
                    tmuxService: tmux,
                    paneStreamManager: streams,
                    editorSessionManager: EditorSessionManager()
                )
                manager.setPaneStatesForPreview([PaneState(paneId: "%1", sessionName: "work")])
                manager.updateTerminalTitle(paneId: "%1", title: "⠋ main review | ctrlx")
                #expect(manager.paneStates["%1"]?.terminalTitle == "main review | ctrlx")

                let invalidations = LockIsolated(0)
                withObservationTracking {
                    _ = manager.paneStates["%1"]?.terminalTitle
                } onChange: {
                    invalidations.withValue { $0 += 1 }
                }
                // Spinner frames and identical titles must not trigger @Observable invalidations.
                manager.updateTerminalTitle(paneId: "%1", title: "⠙ main review | ctrlx")
                manager.updateTerminalTitle(paneId: "%1", title: "main review | ctrlx")
                #expect(invalidations.value == 0)

                // A genuine semantic change invalidates once.
                manager.updateTerminalTitle(paneId: "%1", title: "⠹ deploy | ctrlx")
                #expect(invalidations.value == 1)
                #expect(manager.paneStates["%1"]?.terminalTitle == "deploy | ctrlx")
            }
        }

        @Test("PaneStreamManager stabilizes tmux titles and coalesces rapid distinct changes")
        @MainActor
        func paneStreamManagerTitleThrottling() async throws {
            let tmuxPath = try #require(TmuxBinaryLocator.liveValue.find())
            let root = URL(fileURLWithPath: "/tmp/ctrlx-title-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let socket = root.appendingPathComponent("tmux.sock").path
            let runner = ProcessRunner.liveValue
            func run(_ args: [String]) async throws -> ProcessResult {
                try await runner.runOrThrow(executable: tmuxPath, arguments: ["-S", socket, "-f", "/dev/null"] + args)
            }
            _ = try await run(["new-session", "-d", "-s", "titles", "-x", "80", "-y", "24", "/bin/cat"])
            let clock = TestClock()
            let published = LockIsolated<[String]>([])
            try await withDependencies {
                $0[ProcessRunner.self] = .liveValue
                $0.continuousClock = clock
            } operation: {
                let tmux = TmuxService(tmuxPath: tmuxPath, socketPath: socket)
                let controls = TmuxControlClientManager(tmuxPath: tmuxPath, socketPath: socket)
                let streams = PaneStreamManager(
                    tmuxService: tmux,
                    controlClientManager: controls,
                    fifoDirectory: root,
                    titlePublishInterval: .milliseconds(500),
                    titleClock: clock
                )
                do {
                    await streams.setOnTitleChange { _, _, title in
                        published.withValue { $0.append(title) }
                    }
                    let pane = try #require(await tmux.refreshPanes().first)
                    await streams.startMonitoring(panes: [pane])

                    let sourceSub = UUID()
                    // First distinct title publishes immediately; Braille spinner frames collapse.
                    await streams.reportTitleChange(paneId: pane.paneId, title: "⠋ step 1", fromSubscription: sourceSub)
                    await streams.reportTitleChange(paneId: pane.paneId, title: "⠙ step 1", fromSubscription: sourceSub)
                    try await waitUntil { published.value == ["step 1"] }

                    // Rapid distinct updates within the 500 ms window coalesce to the trailing value.
                    await streams.reportTitleChange(paneId: pane.paneId, title: "step 2", fromSubscription: sourceSub)
                    await streams.reportTitleChange(paneId: pane.paneId, title: "step 3", fromSubscription: sourceSub)
                    await Task.megaYield()
                    #expect(published.value == ["step 1"])
                    // Unthrottled pending titles are not exposed until published, keeping late joiners in sync (R6).
                    #expect(await streams.terminalTitle(for: pane.paneId) == "step 1")

                    await clock.advance(by: .milliseconds(500))
                    try await waitUntil { published.value == ["step 1", "step 3"] }
                    #expect(await streams.terminalTitle(for: pane.paneId) == "step 3")

                    // A subscriber joining during an A -> B -> A flicker receives A and stays on A (R6).
                    let lateTitles = LockIsolated<[String]>([])
                    await streams.reportTitleChange(paneId: pane.paneId, title: "step 4", fromSubscription: sourceSub)
                    let lateSub = try await streams.subscribe(
                        paneId: pane.paneId,
                        target: pane.target,
                        onData: { _ in },
                        onTitleChange: { title in lateTitles.withValue { $0.append(title) } }
                    )
                    #expect(lateTitles.value == ["step 3"])
                    #expect(await streams.terminalTitle(for: pane.paneId) == "step 3")
                    await streams.reportTitleChange(paneId: pane.paneId, title: "step 3", fromSubscription: sourceSub)
                    await clock.advance(by: .milliseconds(500))
                    await Task.megaYield()
                    #expect(published.value == ["step 1", "step 3"])
                    #expect(lateTitles.value == ["step 3"])

                    // A subscriber joining during an A -> B -> C window receives A initially and C on flush (R6).
                    let trailingTitles = LockIsolated<[String]>([])
                    await streams.reportTitleChange(paneId: pane.paneId, title: "step 5", fromSubscription: sourceSub)
                    try await waitUntil { published.value == ["step 1", "step 3", "step 5"] }
                    await streams.reportTitleChange(paneId: pane.paneId, title: "step 6", fromSubscription: sourceSub)
                    let trailingSub = try await streams.subscribe(
                        paneId: pane.paneId,
                        target: pane.target,
                        onData: { _ in },
                        onTitleChange: { title in trailingTitles.withValue { $0.append(title) } }
                    )
                    #expect(trailingTitles.value == ["step 5"])
                    await streams.reportTitleChange(paneId: pane.paneId, title: "step 7", fromSubscription: sourceSub)
                    await clock.advance(by: .milliseconds(500))
                    try await waitUntil {
                        published.value == ["step 1", "step 3", "step 5", "step 7"]
                            && trailingTitles.value == ["step 5", "step 7"]
                    }
                    #expect(lateTitles.value == ["step 3", "step 5", "step 7"])

                    // updateMonitoring with a spinner-prefixed copy of the current title stays deduplicated,
                    // while a genuine new polled title notifies both global observers and stream subscribers (R6).
                    await clock.advance(by: .milliseconds(500))
                    let spinningPane = PaneInfo(
                        paneId: pane.paneId,
                        target: pane.target,
                        sessionName: pane.sessionName,
                        windowIndex: pane.windowIndex,
                        tmuxWindowId: pane.tmuxWindowId,
                        paneIndex: pane.paneIndex,
                        command: pane.command,
                        currentPath: pane.currentPath,
                        width: pane.width,
                        height: pane.height,
                        isActive: pane.isActive,
                        paneTitle: "⠸ step 7",
                        windowLayout: pane.windowLayout,
                        windowName: pane.windowName,
                        isWindowActive: pane.isWindowActive,
                        workspaceIdentity: pane.workspaceIdentity,
                        tmuxServerID: pane.tmuxServerID
                    )
                    await streams.updateMonitoring(panes: [spinningPane])
                    await Task.megaYield()
                    #expect(published.value == ["step 1", "step 3", "step 5", "step 7"])
                    #expect(trailingTitles.value == ["step 5", "step 7"])

                    let polledPane = PaneInfo(
                        paneId: pane.paneId,
                        target: pane.target,
                        sessionName: pane.sessionName,
                        windowIndex: pane.windowIndex,
                        tmuxWindowId: pane.tmuxWindowId,
                        paneIndex: pane.paneIndex,
                        command: pane.command,
                        currentPath: pane.currentPath,
                        width: pane.width,
                        height: pane.height,
                        isActive: pane.isActive,
                        paneTitle: "⠋ polled title",
                        windowLayout: pane.windowLayout,
                        windowName: pane.windowName,
                        isWindowActive: pane.isWindowActive,
                        workspaceIdentity: pane.workspaceIdentity,
                        tmuxServerID: pane.tmuxServerID
                    )
                    await streams.updateMonitoring(panes: [polledPane])
                    try await waitUntil {
                        published.value == ["step 1", "step 3", "step 5", "step 7", "polled title"]
                            && trailingTitles.value == ["step 5", "step 7", "polled title"]
                            && lateTitles.value == ["step 3", "step 5", "step 7", "polled title"]
                    }
                    await streams.unsubscribe(trailingSub.subscriptionId)
                    await streams.unsubscribe(lateSub.subscriptionId)
                } catch {
                    await streams.disconnectAll()
                    await controls.disconnectAll()
                    _ = try? await run(["kill-server"])
                    try? FileManager.default.removeItem(at: root)
                    throw error
                }
                await streams.disconnectAll()
                await controls.disconnectAll()
                _ = try? await run(["kill-server"])
                try? FileManager.default.removeItem(at: root)
            }
        }

        private func waitUntil(_ condition: @escaping @Sendable () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(condition())
        }
    }
#endif
