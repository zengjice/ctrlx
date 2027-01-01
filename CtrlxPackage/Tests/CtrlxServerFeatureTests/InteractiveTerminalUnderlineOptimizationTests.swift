#if os(macOS)
    import AppKit
    import CtrlxCommon
    import CtrlxCore
    import CtrlxNetworking
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerFeature

    @MainActor
    @Suite("InteractiveTerminalView URL underline throttling", .serialized)
    struct InteractiveTerminalUnderlineOptimizationTests {
        private func waitForCondition(
            timeout: Duration = .seconds(2),
            _ condition: () -> Bool
        ) async throws {
            let deadline = ContinuousClock.now + timeout
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        private func makeTerminalInWindow(
            windowVisible: @escaping () -> Bool
        ) -> (NSWindow, InteractiveTerminalView) {
            let frame = NSRect(x: 0, y: 0, width: 600, height: 240)
            let view = InteractiveTerminalView(frame: frame)
            view.isWindowVisibleForURLUnderlines = { _ in windowVisible() }
            view.onOpenPath = { _, _ in }
            let window = NSWindow(
                contentRect: frame,
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            return (window, view)
        }

        @Test("Hidden or occluded terminal skips underline scans during feed and catches up when visible again")
        func skipsHiddenAndOccludedAndCatchesUp() async throws {
            var windowVisible = false
            let (window, view) = makeTerminalInWindow { windowVisible }
            defer { window.contentView = nil }

            // Feed link text while window is occluded.
            view.feed(byteArray: Array("Visit https://example.com/docs\r\n".utf8)[...])
            try await Task.sleep(for: .milliseconds(350))
            #expect(view.urlUnderlineRefreshCount == 0)

            // Becoming visible triggers catch-up underline scan.
            windowVisible = true
            view.handleURLUnderlineVisibilityChanged()
            try await waitForCondition { view.urlUnderlineRefreshCount >= 1 }
            #expect(view.urlUnderlineRefreshCount == 1)
            #expect(view.urlUnderlineLayerRebuildCount == 1)

            // Hiding the terminal suppresses underline scans during streaming.
            view.setTerminalHidden(true)
            view.feed(byteArray: Array("Another https://example.com/next\r\n".utf8)[...])
            try await Task.sleep(for: .milliseconds(350))
            #expect(view.urlUnderlineRefreshCount == 1)

            // Unhiding triggers catch-up scan and rebuilds layers for the new link.
            view.setTerminalHidden(false)
            try await waitForCondition { view.urlUnderlineRefreshCount >= 2 }
            #expect(view.urlUnderlineRefreshCount == 2)
            #expect(view.urlUnderlineLayerRebuildCount == 2)
        }

        @Test("Unchanged underline descriptors reuse existing layers without rebuilding")
        func unchangedDescriptorsReuseLayers() async throws {
            let (window, view) = makeTerminalInWindow { true }
            defer { window.contentView = nil }

            view.feed(byteArray: Array("Link: https://example.com/stable\r\n".utf8)[...])
            try await waitForCondition { view.urlUnderlineRefreshCount >= 1 }
            let initialRefreshes = view.urlUnderlineRefreshCount
            let initialRebuilds = view.urlUnderlineLayerRebuildCount
            #expect(initialRefreshes >= 1)
            #expect(initialRebuilds >= 1)

            // Feed plain text without any new links or layout shifts affecting the existing link.
            view.feed(byteArray: Array("Plain output line with no links\r\n".utf8)[...])
            try await waitForCondition { view.urlUnderlineRefreshCount >= initialRefreshes + 1 }
            #expect(view.urlUnderlineRefreshCount == initialRefreshes + 1)
            #expect(view.urlUnderlineLayerRebuildCount == initialRebuilds)
        }

        @Test("R09: Stale mouse-mode sync returning .any cannot overwrite a newer resync snapshot returning .off, while valid sync applies .anyEvent")
        func staleMouseModeSyncDoesNotOverwriteNewerSnapshot() async {
            let coordinator = TerminalContainerView.Coordinator()

            // 1. Interleave while awaiting tmux mouse-mode query: old (.any) resumes after resync (.off).
            let epoch1 = coordinator.applyResyncSnapshotForTesting(initialContent: Data("tui\r\n".utf8))
            let (releaseOldQuery, oldQueryContinuation) = AsyncStream<Void>.makeStream()
            let oldSyncTask = coordinator.scheduleMouseModeSync(expectedEpoch: epoch1) {
                for await _ in releaseOldQuery {
                    break
                }
                return .any
            }
            await Task.yield()

            let epoch2 = coordinator.applyResyncSnapshotForTesting(initialContent: Data("shell$ ".utf8))
            let newSyncTask = coordinator.scheduleMouseModeSync(expectedEpoch: epoch2) {
                .off
            }
            await newSyncTask.value
            oldQueryContinuation.yield(())
            oldQueryContinuation.finish()
            await oldSyncTask.value
            #expect(coordinator.terminalView.getTerminal().mouseMode == .off)

            // 2. Interleave during sliced drain after fetchMouseMode already returned .any.
            let epoch3 = coordinator.applyResyncSnapshotForTesting(initialContent: Data("tui-2\r\n".utf8))
            coordinator.enqueueDataForTesting(Data(repeating: 0x41, count: 64 * 1_024))
            // Call syncMouseMode directly (bypassing task cancellation) so only epoch/drain guards protect against stale feed.
            let staleDrainSync = Task { @MainActor in
                await coordinator.syncMouseMode(expectedEpoch: epoch3) {
                    .any
                }
            }
            let interruptResync = Task { @MainActor in
                let epoch4 = coordinator.applyResyncSnapshotForTesting(initialContent: Data("shell2$ ".utf8))
                await coordinator.syncMouseMode(expectedEpoch: epoch4) {
                    .off
                }
            }
            await staleDrainSync.value
            await interruptResync.value
            #expect(coordinator.terminalView.getTerminal().mouseMode == .off)

            // 3. Preserved path: non-interleaved sync with .any enables .anyEvent tracking.
            let epoch5 = coordinator.applyResyncSnapshotForTesting(initialContent: Data("tui-3\r\n".utf8))
            coordinator.enqueueDataForTesting(Data("output\r\n".utf8))
            await coordinator.syncMouseMode(expectedEpoch: epoch5) {
                .any
            }
            #expect(coordinator.terminalView.getTerminal().mouseMode == .anyEvent)
        }

        @Test("R09 (Round 3): Stale connect scheduling after resync cannot cancel an already-suspended newer-epoch mouse sync")
        func staleMouseModeScheduleDoesNotCancelNewerSuspendedSync() async {
            let coordinator = TerminalContainerView.Coordinator()

            // 1. Direct scheduleMouseModeSync guard: newer epoch's .any query is suspended when old epoch schedules.
            let oldEpoch = coordinator.applyResyncSnapshotForTesting(initialContent: Data("old\r\n".utf8))
            let newEpoch = coordinator.applyResyncSnapshotForTesting(initialContent: Data("new-tui\r\n".utf8))
            let (releaseNewQuery, newQueryContinuation) = AsyncStream<Void>.makeStream()
            var newQueryCancelled = false

            let newSyncTask = coordinator.scheduleMouseModeSync(expectedEpoch: newEpoch) {
                for await _ in releaseNewQuery {
                    break
                }
                if Task.isCancelled {
                    newQueryCancelled = true
                }
                return .any
            }
            await Task.yield()

            // Stale epoch attempts to schedule while newEpoch's query is still in flight.
            let staleTask = coordinator.scheduleMouseModeSync(expectedEpoch: oldEpoch) {
                Issue.record("Stale epoch fetchMouseMode should never run")
                return .off
            }
            await staleTask.value

            newQueryContinuation.yield(())
            newQueryContinuation.finish()
            await newSyncTask.value

            #expect(!newQueryCancelled)
            #expect(coordinator.terminalView.getTerminal().mouseMode == .anyEvent)

            // 2. End-to-end connect bootstrap path: resync fires during activateSubscription,
            //    scheduling a newer .any mouse sync before bootstrap resumes.
            let bootstrapCoordinator = TerminalContainerView.Coordinator()
            let (releaseResyncMouse, resyncMouseContinuation) = AsyncStream<Void>.makeStream()
            var resyncMouseTask: Task<Void, Never>?
            var bootstrapFetchCalled = false
            let result = PaneStreamManager.SubscriptionResult(
                subscriptionId: UUID(),
                initialContent: Data("bootstrap\r\n".utf8),
                width: 80,
                height: 24
            )
            let completed = await bootstrapCoordinator.completeLocalBootstrap(
                result: result,
                activateSubscription: { _ in
                    let resyncEpoch = bootstrapCoordinator.applyResyncSnapshotForTesting(
                        width: 80,
                        height: 24,
                        initialContent: Data("resync-tui\r\n".utf8)
                    )
                    resyncMouseTask = bootstrapCoordinator.scheduleMouseModeSync(expectedEpoch: resyncEpoch) {
                        for await _ in releaseResyncMouse {
                            break
                        }
                        return .any
                    }
                    await Task.yield()
                },
                unsubscribe: { _ in },
                fetchMouseMode: {
                    bootstrapFetchCalled = true
                    return .off
                }
            )
            #expect(!completed)
            #expect(!bootstrapFetchCalled)
            resyncMouseContinuation.yield(())
            resyncMouseContinuation.finish()
            await resyncMouseTask?.value
            #expect(bootstrapCoordinator.terminalView.getTerminal().mouseMode == .anyEvent)
        }

        @Test("R04 (Round 3): Resize during large initial snapshot still activates subscription and renders trailing live output")
        func resizeDuringInitialBootstrapStillActivatesAndRendersLiveOutput() async {
            let coordinator = TerminalContainerView.Coordinator()
            var now = ContinuousClock.now
            var sliceCount = 0
            let coalescer = TerminalFeedCoalescer(
                id: "test-r04-bootstrap-resize",
                maximumFeedBytes: 8_192,
                prioritizedFeedBytes: 4_096,
                maximumTurnDuration: .milliseconds(2),
                minimumFlushInterval: .milliseconds(16),
                earlyDrainByteThreshold: 256 * 1_024,
                now: { now },
                sleep: { duration in
                    now = now.advanced(by: duration)
                }
            ) { data in
                sliceCount += 1
                now = now.advanced(by: .milliseconds(2))
                coordinator.feedDataNowForTesting(data)
            }
            coordinator.configureFeedCoalescerForTesting(coalescer)

            var activatedID: UUID?
            var unsubscribedID: UUID?
            let subID = UUID()
            let largeSnapshot = Data((String(repeating: "A", count: 24_576) + "\r\n").utf8)
            let trailingLive = Data("LIVE_AFTER_HEIGHT_RESIZE\r\n".utf8)
            let result = PaneStreamManager.SubscriptionResult(
                subscriptionId: subID,
                initialContent: largeSnapshot,
                width: 80,
                height: 24
            )

            let bootstrapTask = Task { @MainActor in
                await coordinator.completeLocalBootstrap(
                    result: result,
                    activateSubscription: { id in
                        activatedID = id
                        // Deliver trailing live increment right after activation.
                        coordinator.enqueueDataForTesting(trailingLive)
                    },
                    unsubscribe: { id in
                        unsubscribedID = id
                    },
                    fetchMouseMode: { .off }
                )
            }

            // Interrupt mid-slice with an external height resize (calls flushPendingNow()).
            let resizeTask = Task { @MainActor in
                while sliceCount == 0 {
                    await Task.yield()
                }
                coordinator.updateTerminalDimensions(cols: 80, rows: 32)
            }

            let completed = await bootstrapTask.value
            await resizeTask.value

            for _ in 0..<40 where coalescer.queuedBytes > 0 {
                await Task.yield()
            }

            #expect(completed)
            #expect(activatedID == subID)
            #expect(unsubscribedID == nil)
            #expect(coalescer.queuedBytes == 0)

            let terminal = coordinator.terminalView.getTerminal()
            let visible = (0..<terminal.rows)
                .compactMap { terminal.getLine(row: $0)?.translateToString(trimRight: true) }
                .joined(separator: "\n")
            #expect(visible.contains("LIVE_AFTER_HEIGHT_RESIZE"))
        }

        @Test("R03 (Round 3): Image note paste wakes waiting feed coalescer and prioritizes paste echo without triggering onInput")
        func imageNotePasteWakesCoalescerWithoutTriggeringOnInput() async throws {
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            let note = RoomNoteContent(blocks: [.image(.init(data: png, format: .png))])

            let (pasteStarted, pasteStartedContinuation) = AsyncStream<Void>.makeStream()
            let (releasePaste, releasePasteContinuation) = AsyncStream<Void>.makeStream()
            let pastedContents = LockIsolated<[String]>([])

            await withDependencies {
                $0[RoomNotePasteClient.self].localPastes = { _ in ["/tmp/ctrlx-note-image.png "] }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args.contains("paste-buffer") {
                        pasteStartedContinuation.yield(())
                        for await _ in releasePaste {
                            break
                        }
                        pastedContents.withValue { $0.append("pasted") }
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let coordinator = TerminalContainerView.Coordinator()
                var now = ContinuousClock.now
                var sleepRequests: [Duration] = []
                var delivered: [Data] = []
                let coalescer = TerminalFeedCoalescer(
                    id: "test-r03-note-paste",
                    maximumFeedBytes: 4_096,
                    prioritizedFeedBytes: 1_024,
                    maximumTurnDuration: .milliseconds(2),
                    minimumFlushInterval: .milliseconds(16),
                    earlyDrainByteThreshold: 256 * 1_024,
                    shouldPrioritizeInput: { coordinator.hasPendingInputForTesting },
                    now: { now },
                    sleep: { duration in
                        sleepRequests.append(duration)
                        now = now.advanced(by: duration)
                    }
                ) { data in
                    delivered.append(data)
                }
                coordinator.configureFeedCoalescerForTesting(coalescer)

                let paneState = PaneState(
                    paneId: "%9",
                    sessionName: "work",
                    currentPath: "/tmp",
                    width: 80,
                    height: 24
                )
                let tmux = TmuxService(tmuxPath: "/fixture/tmux")
                let controls = TmuxControlClientManager(tmuxPath: "/fixture/tmux")
                let streams = PaneStreamManager(tmuxService: tmux, controlClientManager: controls)
                coordinator.start(
                    paneState: paneState,
                    tmuxService: tmux,
                    paneStreamManager: streams,
                    settings: AppSettings(),
                    onStateChange: nil,
                    onTitleChange: nil
                )
                defer { coordinator.stop() }

                var onInputFired = false
                let originalOnInput = coordinator.terminalView.onInput
                coordinator.terminalView.onInput = { keys in
                    onInputFired = true
                    originalOnInput?(keys)
                }

                // 1. Feed a 4 KiB burst at t = 0 ms to arm the 16 ms frame deadline.
                coalescer.enqueue(Data(repeating: 0x58, count: 4_096))
                for _ in 0..<10 where coalescer.queuedBytes > 0 {
                    await Task.yield()
                }
                #expect(delivered.count == 1)
                #expect(sleepRequests.isEmpty)

                // 2. At t = 2 ms, trigger image note paste; coalescer must wake and prioritize echo.
                now = now.advanced(by: .milliseconds(2))
                coordinator.terminalView.onNotePaste?(note)
                #expect(coordinator.hasPendingInputForTesting)
                #expect(!onInputFired)

                // Wait until loadAndPasteBuffer is in-flight, then finish it at t = 3 ms.
                for await _ in pasteStarted {
                    break
                }
                now = now.advanced(by: .milliseconds(1))
                releasePasteContinuation.yield(())
                releasePasteContinuation.finish()

                for _ in 0..<20 where coordinator.hasPendingInputForTesting {
                    await Task.yield()
                }
                #expect(!coordinator.hasPendingInputForTesting)
                #expect(pastedContents.value == ["pasted"])

                // 3. Paste echo arrives at t = 4 ms (still inside the original 16 ms window):
                //    must drain immediately without sleeping the remaining ~12 ms frame wait.
                now = now.advanced(by: .milliseconds(1))
                coalescer.enqueue(Data("/tmp/ctrlx-note-image.png ".utf8))
                for _ in 0..<10 where coalescer.queuedBytes > 0 {
                    await Task.yield()
                }
                #expect(coalescer.queuedBytes == 0)
                #expect(sleepRequests.isEmpty)
                #expect(delivered.last == Data("/tmp/ctrlx-note-image.png ".utf8))
            }
        }
    }
#endif
