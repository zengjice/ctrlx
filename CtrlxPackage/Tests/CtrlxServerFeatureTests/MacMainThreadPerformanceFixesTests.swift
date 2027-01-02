import AppKit
import Clocks
import ConcurrencyExtras
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Observation
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerFeature
@testable import CtrlxServerRuntime
@testable import CtrlxServerWorkflows

@MainActor
@Suite(.serialized)
struct MacMainThreadPerformanceFixesTests {
    // MARK: - Fix 1: MenuBarLabel caching & MacStatusBarController

    @Test("MenuBarLabel caches badge NSImage identity per (pendingCount, lowQuotaCount)")
    func menuBarLabelCachesBadgeImages() throws {
        #expect(MenuBarLabel.badgeImage(pendingCount: 0, lowQuotaCount: 0) == nil)
        let first = try #require(MenuBarLabel.badgeImage(pendingCount: 2, lowQuotaCount: 0))
        let second = try #require(MenuBarLabel.badgeImage(pendingCount: 2, lowQuotaCount: 0))
        #expect(first === second)
        #expect(first.isTemplate == false)

        let withQuota = try #require(MenuBarLabel.badgeImage(pendingCount: 2, lowQuotaCount: 1))
        #expect(withQuota !== first)

        let sparklesA = try #require(MenuBarLabel.statusImage(pendingCount: 0, lowQuotaCount: 0))
        let sparklesB = try #require(MenuBarLabel.statusImage(pendingCount: 0, lowQuotaCount: 0))
        #expect(sparklesA === sparklesB)
        #expect(sparklesA.isTemplate == true)

        let lowQuotaA = try #require(MenuBarLabel.statusImage(pendingCount: 0, lowQuotaCount: 1))
        #expect(lowQuotaA !== sparklesA)
        #expect(lowQuotaA.isTemplate == true)
    }

    @Test("MacStatusBarController ignores appearance flips and unrelated pane churn while updating menu lazily")
    func statusBarControllerIgnoresAppearanceFlipsAndPaneChurn() async throws {
        let badges = LockIsolated<[Int]>([])
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[DockIconService.self].setBadgeCount = { count in badges.withValue { $0.append(count) } }
            $0[DashboardNotificationClient.self].notify = { _ in }
        } operation: {
            _ = NSApplication.shared
            let coordinator = AppCoordinator()
            let ipaFiles = IPAFileIntegration()
            let controller = MacStatusBarController(coordinator: coordinator, ipaFiles: ipaFiles)
            defer { controller.stop() }

            controller.start(deferServicesUntilTmuxInstalled: true, runBackgroundStartup: false)
            let statusItem = try #require(controller.installedStatusItem)
            let button = try #require(statusItem.button)
            let initialImage = try #require(button.image)
            #expect(controller.statusApplyCount == 1)
            #expect(badges.value == [0])
            #expect(button.accessibilityLabel() == "CtrlX · 0 need attention · 0 accounts low on quota")

            // Simulates AppKit's multi-display replicant redraw toggling source button appearance.
            let originalAppearance = button.appearance
            for _ in 0..<20 {
                button.appearance = NSAppearance(named: .darkAqua)
                button.appearance = NSAppearance(named: .aqua)
            }
            button.appearance = originalAppearance
            try await Task.sleep(for: .milliseconds(50))
            #expect(controller.statusApplyCount == 1)
            #expect(button.image === initialImage)

            // Unrelated pane churn (idle agent + title/progress/telemetry/recap) must not touch status bar.
            var idlePane = PaneState(
                paneId: "%1",
                sessionName: "work",
                agentSession: .init(paneId: "%1", state: .idle)
            )
            idlePane.claudeSessionID = "sess-1"
            coordinator.windowManager.setPaneStatesForPreview([idlePane])
            for index in 0..<20 {
                coordinator.windowManager.updateTerminalTitle(paneId: "%1", title: "Title \(index)")
                _ = coordinator.windowManager.setPaneProgress(.normal(index), for: "%1")
                coordinator.windowManager.applyTelemetry(
                    SessionTelemetry(inputTokens: index * 100),
                    forClaudeSessionID: "sess-1"
                )
                coordinator.windowManager.applyRecap(
                    SessionRecap(summary: "Recap \(index)"),
                    forPane: "%1"
                )
            }
            try await Task.sleep(for: .milliseconds(50))
            #expect(controller.statusApplyCount == 1)
            #expect(badges.value == [0])

            // Real attention transition updates button image, AX label, and Dock badge once.
            let waitingPane = PaneState(
                paneId: "%1",
                sessionName: "work",
                agentSession: .init(paneId: "%1", state: .doneWorking(summary: "Ready"))
            )
            coordinator.windowManager.setPaneStatesForPreview([waitingPane])
            try await waitUntil {
                controller.statusApplyCount == 2
            }
            let badgeImage = try #require(button.image)
            #expect(badgeImage !== initialImage)
            #expect(badgeImage.isTemplate == false)
            #expect(badges.value == [0, 1])
            #expect(button.accessibilityLabel() == "CtrlX · 1 need attention · 0 accounts low on quota")

            // Lazy menu builds all required sections and E2E-expected identifiers on demand.
            #expect(controller.installedMenu.items.isEmpty)
            controller.menuNeedsUpdate(controller.installedMenu)
            let titles = controller.installedMenu.items.map(\.title)
            #expect(titles.contains("Needs attention"))
            #expect(titles.contains("Accounts"))
            #expect(titles.contains("Dashboard…"))
            #expect(titles.contains("Orbie…"))
            #expect(titles.contains("Workflows…"))
            #expect(titles.contains("All Folders"))
            #expect(titles.contains("Show Rooms"))
            #expect(titles.contains("Settings..."))
            #expect(titles.contains("Quit CtrlX"))
            let dashboardItem = try #require(controller.installedMenu.items.first { $0.title == "Dashboard…" })
            #expect(dashboardItem.identifier?.rawValue == "menubar-dashboard")
        }
    }

    // MARK: - Fix 2: DashboardQuotaToolbar O(1) width calculation & DashboardQuotaPopover guards

    @Test("DashboardQuotaToolbar computes exact visible account counts without ViewThatFits")
    func dashboardQuotaToolbarVisibleCounts() {
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 0, availableWidth: 200) == 0)

        // Single account always fits in minimum 32pt width.
        #expect(DashboardQuotaToolbar.availableWidth(for: 1, windowWidth: 0) == 32)
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 1, availableWidth: 32) == 1)

        // Two accounts: 70pt fits both; 69pt collapses to gauge overflow button (0 visible rings).
        #expect(DashboardQuotaToolbar.idealWidth(for: 2) == 70)
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 2, availableWidth: 70) == 2)
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 2, availableWidth: 69) == 0)

        // Three accounts: 108pt fits all 3; 70pt shows 1 + overflow (+2); 69pt shows 0 + gauge.
        #expect(DashboardQuotaToolbar.idealWidth(for: 3) == 108)
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 3, availableWidth: 108) == 3)
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 3, availableWidth: 70) == 1)
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 3, availableWidth: 69) == 0)

        // Four accounts: 146pt fits all 4; 145pt reserves overflow slot -> 2 + overflow (+2).
        #expect(DashboardQuotaToolbar.idealWidth(for: 4) == 146)
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 4, availableWidth: 146) == 4)
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 4, availableWidth: 145) == 2)

        // Five accounts always need overflow slot: ideal width is 5 slots = 184pt (4 + "+1").
        #expect(DashboardQuotaToolbar.idealWidth(for: 5) == 184)
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 5, availableWidth: 184) == 4)
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 5, availableWidth: 146) == 3)
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 5, availableWidth: 108) == 2)
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 5, availableWidth: 70) == 1)
        #expect(DashboardQuotaToolbar.visibleAccountCount(total: 5, availableWidth: 32) == 0)
    }

    @Test("DashboardQuotaPopover deduplicates width callbacks and skips content when closed")
    func dashboardQuotaPopoverGuards() {
        let anchor = DashboardQuotaPopover<EmptyView>.Anchor()
        var reportedWidths: [CGFloat] = []
        anchor.widthChanged = { reportedWidths.append($0) }

        anchor.reportWidthIfChanged(1_400)
        anchor.reportWidthIfChanged(1_400)
        anchor.reportWidthIfChanged(1_400)
        #expect(reportedWidths == [1_400])

        anchor.reportWidthIfChanged(1_200)
        #expect(reportedWidths == [1_400, 1_200])

        anchor.stop()
        anchor.widthChanged = { reportedWidths.append($0) }
        anchor.reportWidthIfChanged(1_200)
        #expect(reportedWidths == [1_400, 1_200, 1_200])

        var buildCount = 0
        for _ in 0..<10 {
            anchor.update(presented: false) {
                buildCount += 1
                return AnyView(EmptyView())
            }
        }
        #expect(buildCount == 0)
    }

    // MARK: - Fix 3: Store observation granularity & ObservationScope isolation

    @Test("MirrorWindowManager suppresses sidebar and scalar notifications on non-sidebar pane updates")
    func mirrorWindowManagerObservationGranularity() {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
        } operation: {
            let tmux = TmuxService()
            let streams = PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager())
            let manager = MirrorWindowManager(
                settings: AppSettings(),
                tmuxService: tmux,
                paneStreamManager: streams,
                editorSessionManager: EditorSessionManager()
            )
            var initial = PaneState(
                paneId: "%1",
                sessionName: "work",
                width: 100,
                height: 30,
                agentSession: .init(paneId: "%1", state: .idle)
            )
            initial.claudeSessionID = "sess-1"
            manager.setPaneStatesForPreview([initial])

            let baseChanged = LockIsolated(false)
            let telemetryChanged = LockIsolated(false)
            let attentionChanged = LockIsolated(false)
            let targetsChanged = LockIsolated(false)

            withObservationTracking {
                _ = manager.sidebarPaneStates(includeTelemetry: false)
            } onChange: {
                baseChanged.setValue(true)
            }
            withObservationTracking {
                _ = manager.sidebarPaneStates(includeTelemetry: true)
            } onChange: {
                telemetryChanged.setValue(true)
            }
            withObservationTracking {
                _ = manager.pendingAttentionSummary
                _ = manager.pendingSessionCount
            } onChange: {
                attentionChanged.setValue(true)
            }
            withObservationTracking {
                _ = manager.agentImageTargets(forSession: "work")
            } onChange: {
                targetsChanged.setValue(true)
            }

            // Recap and telemetry changes must not wake base sidebar, attention, or image targets.
            manager.applyRecap(SessionRecap(summary: "Done"), forPane: "%1")
            manager.applyTelemetry(SessionTelemetry(inputTokens: 500), forClaudeSessionID: "sess-1")
            #expect(baseChanged.value == false)
            #expect(attentionChanged.value == false)
            #expect(targetsChanged.value == false)
            #expect(telemetryChanged.value == true)

            // Updating terminal title DOES notify base sidebar, still NOT attention.
            manager.updateTerminalTitle(paneId: "%1", title: "New Title")
            #expect(baseChanged.value == true)
            #expect(attentionChanged.value == false)

            // Question state DOES notify pendingAttentionSummary with hasQuestions == true.
            var waiting = initial
            waiting.agentSession?.state = .awaitingReplies(
                AskUserQuestionRequest(
                    questions: [.init(id: "q1", question: "Proceed?", header: "Confirm", options: [], multiSelect: false)]
                ),
                requestID: "req-1"
            )
            manager.setPaneStatesForPreview([waiting])
            #expect(attentionChanged.value == true)
            #expect(manager.pendingSessionCount == 1)
            #expect(manager.pendingAttentionSummary == PendingAttentionSummary(count: 1, hasQuestions: true))
        }
    }

    @Test("RoomStore suppresses routing, sidebar, and attention notifications on non-structural remote updates")
    func roomStoreObservationGranularity() {
        let store = RoomStore()
        let basePane = PaneState(
            paneId: "%1",
            sessionName: "work",
            windowIndex: 0,
            paneIndex: 0,
            width: 100,
            height: 30,
            agentSession: .init(paneId: "%1", state: .idle)
        )
        store.handleStateUpdate(SessionStateMessage(pairId: "hostA", paneStates: ["%1": basePane]))

        let routingChanged = LockIsolated(false)
        let sidebarChanged = LockIsolated(false)
        let attentionChanged = LockIsolated(false)
        let targetsChanged = LockIsolated(false)

        withObservationTracking {
            _ = store.routingSnapshot
        } onChange: {
            routingChanged.setValue(true)
        }
        withObservationTracking {
            _ = store.roomsForSidebar(for: "hostA")
        } onChange: {
            sidebarChanged.setValue(true)
        }
        withObservationTracking {
            _ = store.pendingSessionCount
            _ = store.pendingAttentionSummary(for: ["hostA"])
        } onChange: {
            attentionChanged.setValue(true)
        }
        withObservationTracking {
            _ = store.agentImageTargets(forHost: "hostA", sessionName: "work")
        } onChange: {
            targetsChanged.setValue(true)
        }

        // Dimension, telemetry, recap, and yolo-only updates must not invalidate routing, sidebar, attention, or targets.
        var noisyPane = basePane
        noisyPane.width = 140
        noisyPane.height = 45
        noisyPane.yoloMode = true
        noisyPane.telemetry = SessionTelemetry(inputTokens: 1_234)
        noisyPane.recap = SessionRecap(summary: "Summary")
        store.handleStateUpdate(SessionStateMessage(pairId: "hostA", paneStates: ["%1": noisyPane]))

        #expect(routingChanged.value == false)
        #expect(sidebarChanged.value == false)
        #expect(attentionChanged.value == false)
        #expect(targetsChanged.value == false)

        // Changing sidebar-visible title notifies sidebar only, NOT routing or attention.
        var titledPane = noisyPane
        titledPane.terminalTitle = "Building"
        store.handleStateUpdate(SessionStateMessage(pairId: "hostA", paneStates: ["%1": titledPane]))
        #expect(sidebarChanged.value == true)
        #expect(routingChanged.value == false)
        #expect(attentionChanged.value == false)

        // Renaming session notifies routingSnapshot.
        var renamedPane = titledPane
        renamedPane.sessionName = "work-renamed"
        store.handleStateUpdate(SessionStateMessage(pairId: "hostA", paneStates: ["%1": renamedPane]))
        #expect(routingChanged.value == true)
    }

    @Test("DashboardStore lowQuotaCount only notifies when the low count changes")
    func dashboardStoreLowQuotaCountGranularity() async {
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[DashboardNotificationClient.self].notify = { _ in }
        } operation: {
            let store = DashboardStore()
            await store.refresh([quotaEndpoint(used: 50)])
            #expect(store.lowQuotaCount == 0)

            let changed = LockIsolated(false)
            withObservationTracking {
                _ = store.lowQuotaCount
            } onChange: {
                changed.setValue(true)
            }

            // Still healthy (60% used -> 40% remaining): lowQuotaCount remains 0 without notifying.
            await store.refresh([quotaEndpoint(used: 60)])
            #expect(store.lowQuotaCount == 0)
            #expect(changed.value == false)

            // Drops below low threshold (95% used -> 5% remaining): notifies once.
            await store.refresh([quotaEndpoint(used: 95)])
            #expect(store.lowQuotaCount == 1)
            #expect(changed.value == true)

            let changedAgain = LockIsolated(false)
            withObservationTracking {
                _ = store.lowQuotaCount
            } onChange: {
                changedAgain.setValue(true)
            }

            // Still low (96% used): remains 1 without notifying.
            await store.refresh([quotaEndpoint(used: 96)])
            #expect(store.lowQuotaCount == 1)
            #expect(changedAgain.value == false)
        }
    }

    // MARK: - Review Round 1 Regressions (M1, M2, M3)

    @Test("M1: MirrorWindowManager batches multi-pane overrides and applyState into a single derived sync")
    func mirrorWindowManagerCoalescesMultiPaneAndApplyStateSyncs() {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
        } operation: {
            let tmux = TmuxService()
            let streams = PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager())
            let manager = MirrorWindowManager(
                settings: AppSettings(),
                tmuxService: tmux,
                paneStreamManager: streams,
                editorSessionManager: EditorSessionManager()
            )
            let panes = (1...58).map { index in
                PaneState(paneId: "%\(index)", sessionName: "work", windowIndex: index - 1, paneIndex: 0)
            }
            let beforeSeed = manager.derivedPaneSyncCount
            manager.setPaneStatesForPreview(panes)
            #expect(manager.derivedPaneSyncCount - beforeSeed == 1)

            // Batch manual override across all 58 panes performs one derived sync and one sidebar revision bump.
            let syncsBeforeOverride = manager.derivedPaneSyncCount
            let revisionBeforeOverride = manager.sidebarBaseRevision
            #expect(manager.setCLISessionState(.waiting, forSession: "work"))
            #expect(manager.derivedPaneSyncCount - syncsBeforeOverride == 1)
            #expect(manager.sidebarBaseRevision - revisionBeforeOverride == 1)
            #expect(manager.pendingSessionCount == 1)
            #expect(manager.paneStates.values.allSatisfy { $0.cliSessionState == .waiting })

            // Re-applying identical override is a complete no-op.
            let syncsBeforeNoOp = manager.derivedPaneSyncCount
            #expect(manager.setCLISessionState(.waiting, forSession: "work"))
            #expect(manager.derivedPaneSyncCount == syncsBeforeNoOp)

            // applyState clears all 58 sibling CLI overrides and updates multiple fields in a single derived sync.
            let syncsBeforeApply = manager.derivedPaneSyncCount
            manager.applyState(
                pluginID: "codex",
                sessionID: "sess-1",
                state: .working,
                tmuxPane: "%1",
                projectPath: "/tmp/work",
                permissionMode: "default"
            )
            #expect(manager.derivedPaneSyncCount - syncsBeforeApply == 1)
            #expect(manager.paneStates.values.allSatisfy { $0.cliSessionState == nil })
            #expect(manager.pendingSessionCount == 0)
            #expect(manager.activeSessionPaneIds == ["%1"])
            #expect(manager.agentImageTargets(forSession: "work").map(\.paneID) == ["%1"])

            // Subsequent applyState with no CLI overrides still performs only one derived sync.
            let syncsBeforeDone = manager.derivedPaneSyncCount
            manager.applyState(
                pluginID: "codex",
                sessionID: "sess-1",
                state: .doneWorking(summary: "Ready"),
                tmuxPane: "%1",
                projectPath: "/tmp/work"
            )
            #expect(manager.derivedPaneSyncCount - syncsBeforeDone == 1)
            #expect(manager.pendingSessionCount == 1)

            // Ending the session clears all 9 fields + any sibling overrides in one derived sync.
            let syncsBeforeEnd = manager.derivedPaneSyncCount
            #expect(manager.endAgentSession(forPane: "%1"))
            #expect(manager.derivedPaneSyncCount - syncsBeforeEnd == 1)
            #expect(manager.pendingSessionCount == 0)
            #expect(manager.activeSessionPaneIds.isEmpty)

            // Process-detected reconciliation across multiple panes batches into a single derived sync.
            let syncsBeforeReconcile = manager.derivedPaneSyncCount
            let detected = Dictionary(uniqueKeysWithValues: (2...11).map { index in
                ("%\(index)", TmuxService.DetectedAgentPane(path: "/tmp/work-\(index)", pluginID: "codex", processIDs: ["\(1_000 + index)"]))
            })
            #expect(manager.reconcileDetectedAgentSessions(detected))
            #expect(manager.derivedPaneSyncCount - syncsBeforeReconcile == 1)
            #expect(manager.activeSessionPaneIds.count == 10)
        }
    }

    @Test("M1 CLI: session.set_state batches room-wide updates, skips no-ops, and rejects replaced identities")
    func cliSessionSetStateBatchesRoomUpdatesAndPreservesIdentityChecks() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
        } operation: {
            let tmux = TmuxService()
            let streams = PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager())
            let manager = MirrorWindowManager(
                settings: AppSettings(),
                tmuxService: tmux,
                paneStreamManager: streams,
                editorSessionManager: EditorSessionManager()
            )
            let sessionUUID = UUID()
            func makePaneInfo(
                index: Int,
                windowUUID: UUID = UUID(),
                paneUUID: UUID = UUID(),
                isActive: Bool = false,
                isWindowActive: Bool = false
            ) -> PaneInfo {
                PaneInfo(
                    paneId: "%\(index)",
                    target: "work:\(index - 1).0",
                    sessionName: "work",
                    windowIndex: index - 1,
                    paneIndex: 0,
                    command: "zsh",
                    currentPath: "/tmp/work",
                    width: 100,
                    height: 30,
                    isActive: isActive,
                    isWindowActive: isWindowActive,
                    workspaceIdentity: WorkspacePaneIdentity(
                        serverID: "srv-1",
                        sessionID: sessionUUID,
                        windowID: windowUUID,
                        paneID: paneUUID
                    )
                )
            }

            let initialPanes = (1...58).map { index in
                makePaneInfo(index: index, isActive: index == 3, isWindowActive: index == 3)
            }
            _ = manager.updatePaneStates(from: initialPanes)

            let refreshedBox = LockIsolated(initialPanes)
            let currentBox = LockIsolated(initialPanes)
            let router = LiveAPIRequestRouter(
                onSessionSetState: { state, paneId, sessionId in
                    let override = try AppCoordinator.parseCLISessionState(state)
                    return await MainActor.run {
                        AppCoordinator.applyCLISessionState(
                            override,
                            paneId: paneId,
                            sessionId: sessionId,
                            refreshedPanes: refreshedBox.value,
                            currentPanes: currentBox.value,
                            windowManager: manager
                        )
                    }
                }
            )

            func invoke(state: String, paneId: String? = nil, sessionId: String? = nil) async throws -> Int {
                var params: [String: JSONValue] = ["state": .string(state)]
                if let paneId {
                    params["pane_id"] = .string(paneId)
                }
                if let sessionId {
                    params["session_id"] = .string(sessionId)
                }
                let response = await router.handleRequest(JSONRPCRequest(id: "1", method: "session.set_state", params: params))
                #expect(response.error == nil)
                return try #require(response.result?["applied_to"]?.intValue)
            }

            // 1. Room-wide set across 58 panes performs one derived sync.
            let syncsBeforeSet = manager.derivedPaneSyncCount
            let setCount = try await invoke(state: "waiting", sessionId: "work")
            #expect(setCount == 58)
            #expect(manager.derivedPaneSyncCount - syncsBeforeSet == 1)
            #expect(manager.pendingSessionCount == 1)
            #expect(manager.paneStates.values.allSatisfy { $0.cliSessionState == .waiting })

            // 2. Repeating the same room-wide state still reports applied_to == 58 with 0 derived syncs.
            let syncsBeforeRepeat = manager.derivedPaneSyncCount
            let repeatCount = try await invoke(state: "waiting", sessionId: "work")
            #expect(repeatCount == 58)
            #expect(manager.derivedPaneSyncCount == syncsBeforeRepeat)

            // 3. Clearing all 58 panes performs one derived sync; repeating clear performs 0 derived syncs.
            let syncsBeforeClear = manager.derivedPaneSyncCount
            let clearCount = try await invoke(state: "clear", sessionId: "work")
            #expect(clearCount == 58)
            #expect(manager.derivedPaneSyncCount - syncsBeforeClear == 1)
            #expect(manager.pendingSessionCount == 0)
            #expect(manager.paneStates.values.allSatisfy { $0.cliSessionState == nil })

            let syncsBeforeRepeatClear = manager.derivedPaneSyncCount
            let repeatClearCount = try await invoke(state: "clear", sessionId: "work")
            #expect(repeatClearCount == 58)
            #expect(manager.derivedPaneSyncCount == syncsBeforeRepeatClear)

            // 4. Replacing one pane's workspaceIdentity between snapshots skips that pane and still syncs once.
            let driftedPanes = Array(initialPanes.dropLast()) + [makePaneInfo(index: 58)]
            currentBox.setValue(driftedPanes)
            let syncsBeforeDrifted = manager.derivedPaneSyncCount
            let driftedCount = try await invoke(state: "waiting", sessionId: "work")
            #expect(driftedCount == 57)
            #expect(manager.derivedPaneSyncCount - syncsBeforeDrifted == 1)
            #expect(manager.paneStates["%58"]?.cliSessionState == nil)
            #expect((1...57).allSatisfy { manager.paneStates["%\($0)"]?.cliSessionState == .waiting })

            // 5. Preserve single-pane priority over session_id and active-pane fallback when neither is passed.
            refreshedBox.setValue(driftedPanes)
            let syncsBeforeSingle = manager.derivedPaneSyncCount
            let singleCount = try await invoke(state: "idle", paneId: "%2", sessionId: "work")
            #expect(singleCount == 1)
            #expect(manager.derivedPaneSyncCount - syncsBeforeSingle == 1)
            #expect(manager.paneStates["%2"]?.cliSessionState == .idle)
            #expect(manager.paneStates["%1"]?.cliSessionState == .waiting)

            let syncsBeforeActive = manager.derivedPaneSyncCount
            let activeCount = try await invoke(state: "working")
            #expect(activeCount == 1)
            #expect(manager.derivedPaneSyncCount - syncsBeforeActive == 1)
            #expect(manager.paneStates["%3"]?.cliSessionState == .working)
            #expect(manager.paneStates["%1"]?.cliSessionState == .waiting)
        }
    }

    @Test("M2: RoomStore capability sets do not emit observation notifications when unchanged")
    func roomStoreCapabilitySetsSuppressUnchangedNotifications() {
        let store = RoomStore()

        func makeMessage(width: Int = 100, supported: Bool) -> SessionStateMessage {
            let pane = PaneState(
                paneId: "%1",
                sessionName: "work",
                windowIndex: 0,
                paneIndex: 0,
                width: width,
                height: 30,
                agentSession: .init(paneId: "%1", state: .idle)
            )
            return SessionStateMessage(
                pairId: "hostA",
                paneStates: ["%1": pane],
                sharedTerminalLayouts: supported ? [:] : nil,
                supportsDirectoryBrowsing: supported,
                supportsDirectoryCreation: supported,
                supportsSessionWorktrees: supported,
                supportsSessionPinning: supported,
                supportsAgentFork: supported
            )
        }

        func trackAllCapabilities() -> [String: LockIsolated<Bool>] {
            let flags: [String: LockIsolated<Bool>] = [
                "dirBrowse": LockIsolated(false),
                "dirCreate": LockIsolated(false),
                "worktrees": LockIsolated(false),
                "pinning": LockIsolated(false),
                "fork": LockIsolated(false),
                "received": LockIsolated(false),
                "sharedLayouts": LockIsolated(false),
            ]
            withObservationTracking { _ = store.hostsSupportingDirectoryBrowsing } onChange: { flags["dirBrowse"]?.setValue(true) }
            withObservationTracking { _ = store.hostsSupportingDirectoryCreation } onChange: { flags["dirCreate"]?.setValue(true) }
            withObservationTracking { _ = store.hostsSupportingSessionWorktrees } onChange: { flags["worktrees"]?.setValue(true) }
            withObservationTracking { _ = store.hostsSupportingSessionPinning } onChange: { flags["pinning"]?.setValue(true) }
            withObservationTracking { _ = store.hostsSupportingAgentFork } onChange: { flags["fork"]?.setValue(true) }
            withObservationTracking { _ = store.hasReceivedState(for: "hostA") } onChange: { flags["received"]?.setValue(true) }
            withObservationTracking { _ = store.supportsSharedTerminalLayouts(for: "hostA") } onChange: { flags["sharedLayouts"]?.setValue(true) }
            return flags
        }

        // Initial snapshot populates all capabilities.
        store.handleStateUpdate(makeMessage(supported: true))
        #expect(store.hostsSupportingDirectoryBrowsing.contains("hostA"))
        #expect(store.hostsSupportingDirectoryCreation.contains("hostA"))
        #expect(store.hostsSupportingSessionWorktrees.contains("hostA"))
        #expect(store.hostsSupportingSessionPinning.contains("hostA"))
        #expect(store.hostsSupportingAgentFork.contains("hostA"))
        #expect(store.hasReceivedState(for: "hostA"))
        #expect(store.supportsSharedTerminalLayouts(for: "hostA"))

        // Identical snapshot and width-only churn must not notify any capability observer.
        let sameFlags = trackAllCapabilities()
        store.handleStateUpdate(makeMessage(width: 100, supported: true))
        store.handleStateUpdate(makeMessage(width: 140, supported: true))
        for (name, flag) in sameFlags {
            #expect(flag.value == false, "Unexpected observation notification for \(name)")
        }

        // Real transition true -> false notifies toggled capabilities, not hostsWithReceivedState.
        let disableFlags = trackAllCapabilities()
        store.handleStateUpdate(makeMessage(width: 140, supported: false))
        #expect(disableFlags["dirBrowse"]?.value == true)
        #expect(disableFlags["dirCreate"]?.value == true)
        #expect(disableFlags["worktrees"]?.value == true)
        #expect(disableFlags["pinning"]?.value == true)
        #expect(disableFlags["fork"]?.value == true)
        #expect(disableFlags["sharedLayouts"]?.value == true)
        #expect(disableFlags["received"]?.value == false)
        #expect(!store.hostsSupportingAgentFork.contains("hostA"))
        #expect(!store.supportsSharedTerminalLayouts(for: "hostA"))

        // Repeated disabled snapshot emits zero notifications.
        let repeatedDisabledFlags = trackAllCapabilities()
        store.handleStateUpdate(makeMessage(width: 150, supported: false))
        for (name, flag) in repeatedDisabledFlags {
            #expect(flag.value == false, "Unexpected disabled-state notification for \(name)")
        }

        // clearRooms only notifies sets that actually contained hostA (hostsWithReceivedState).
        let clearFlags = trackAllCapabilities()
        store.clearRooms(for: "hostA")
        #expect(clearFlags["received"]?.value == true)
        #expect(!store.hasReceivedState(for: "hostA"))
        for name in ["dirBrowse", "dirCreate", "worktrees", "pinning", "fork", "sharedLayouts"] {
            #expect(clearFlags[name]?.value == false, "Unexpected clearRooms notification for \(name)")
        }

        // Reconnect with capabilities enabled notifies all 7 again.
        let reconnectFlags = trackAllCapabilities()
        store.handleStateUpdate(makeMessage(width: 150, supported: true))
        for (name, flag) in reconnectFlags {
            #expect(flag.value == true, "Expected reconnect notification for \(name)")
        }
    }

    @Test("M3: DashboardStore expires lowQuotaCount on freshness and reset boundaries and keeps MacStatusBarController in sync")
    func dashboardStoreLowQuotaCountExpiresAndSyncsStatusBar() async throws {
        try await withMainSerialExecutor {
            let clock = TestClock()
            let currentDate = LockIsolated(Date(timeIntervalSince1970: 1_700_000_000))

            @MainActor
            func advance(seconds: Int) async {
                currentDate.withValue { $0 = $0.addingTimeInterval(TimeInterval(seconds)) }
                await clock.advance(by: .seconds(seconds))
                await Task.megaYield()
            }

            @MainActor
            func endpoint(
                used: Double,
                observedAge: TimeInterval = 0,
                resetsIn: TimeInterval? = nil
            ) -> DashboardEndpoint {
                .init(host: .init(id: "local", name: "This Mac", isConnected: true, isSupported: true)) {
                    let now = currentDate.value
                    return .init(hostID: UUID(), generatedAt: now, timeZoneIdentifier: "UTC", accounts: [
                        .init(
                            id: "default",
                            pluginID: "codex",
                            providerName: "Codex",
                            label: "Personal",
                            configurationLabel: "Default",
                            identity: .init(providerID: "codex", accountID: "person", workspaceID: "personal", poolID: "codex"),
                            authentication: .signedIn,
                            availability: .available,
                            quotaObservedAt: now.addingTimeInterval(-observedAge),
                            windows: [
                                .init(
                                    id: "week",
                                    title: "7 days",
                                    usedPercent: used,
                                    resetsAt: resetsIn.map { now.addingTimeInterval($0) }
                                ),
                            ]
                        ),
                    ])
                }
            }

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].setBadgeCount = { _ in }
                $0[DashboardNotificationClient.self].notify = { _ in }
            } operation: {
                _ = NSApplication.shared
                let coordinator = AppCoordinator()
                let store = coordinator.dashboardStore
                store.quotaNow = { currentDate.value }
                store.quotaSleep = { duration in try await clock.sleep(for: duration) }

                let controller = MacStatusBarController(coordinator: coordinator, ipaFiles: IPAFileIntegration())
                defer { controller.stop() }
                controller.start(deferServicesUntilTmuxInstalled: true, runBackgroundStartup: false)
                let button = try #require(controller.installedStatusItem?.button)

                // 1. Observed 240s ago -> low now, expires after 60s (at 300s observation age) with no new refresh.
                await store.refresh([endpoint(used: 95, observedAge: 240)])
                await Task.megaYield()
                #expect(store.lowQuotaCount == 1)
                #expect(button.accessibilityLabel() == "CtrlX · 0 need attention · 1 accounts low on quota")

                let observedExpired = LockIsolated(false)
                withObservationTracking {
                    _ = store.lowQuotaCount
                } onChange: {
                    observedExpired.setValue(true)
                }

                await advance(seconds: 55)
                #expect(store.lowQuotaCount == 1)
                #expect(observedExpired.value == false)

                await advance(seconds: 6)
                #expect(store.lowQuotaCount == 0)
                #expect(observedExpired.value == true)
                #expect(button.accessibilityLabel() == "CtrlX · 0 need attention · 0 accounts low on quota")

                // Unrelated pendingSessionCount churn must not re-light the expired low-quota badge.
                coordinator.windowManager.setPaneStatesForPreview([
                    PaneState(paneId: "%1", sessionName: "work", agentSession: .init(paneId: "%1", state: .doneWorking(summary: "Done"))),
                ])
                await Task.megaYield()
                #expect(button.accessibilityLabel() == "CtrlX · 1 need attention · 0 accounts low on quota")
                coordinator.windowManager.setPaneStatesForPreview([
                    PaneState(paneId: "%1", sessionName: "work", agentSession: .init(paneId: "%1", state: .idle)),
                ])
                await Task.megaYield()
                #expect(button.accessibilityLabel() == "CtrlX · 0 need attention · 0 accounts low on quota")

                // 2. Fresh reading expires after 120s receivedAt window without a refresh.
                await store.refresh([endpoint(used: 95, observedAge: 0)])
                await Task.megaYield()
                #expect(store.lowQuotaCount == 1)
                #expect(button.accessibilityLabel() == "CtrlX · 0 need attention · 1 accounts low on quota")

                await advance(seconds: 121)
                #expect(store.lowQuotaCount == 0)
                #expect(button.accessibilityLabel() == "CtrlX · 0 need attention · 0 accounts low on quota")

                // 3. Low window with resetsAt expires once the window resets without a refresh.
                await store.refresh([endpoint(used: 95, observedAge: 0, resetsIn: 20)])
                await Task.megaYield()
                #expect(store.lowQuotaCount == 1)

                await advance(seconds: 21)
                #expect(store.lowQuotaCount == 0)

                // 4. Wall-clock jump (e.g. system wake before timer fires) calibrates immediately on menu open.
                await store.refresh([endpoint(used: 95, observedAge: 0)])
                await Task.megaYield()
                #expect(store.lowQuotaCount == 1)
                #expect(button.accessibilityLabel() == "CtrlX · 0 need attention · 1 accounts low on quota")

                currentDate.withValue { $0 = $0.addingTimeInterval(400) }
                controller.menuNeedsUpdate(controller.installedMenu)
                #expect(store.lowQuotaCount == 0)
                #expect(button.accessibilityLabel() == "CtrlX · 0 need attention · 0 accounts low on quota")
                let accountRow = try #require(controller.installedMenu.items.first { $0.title.contains("Codex · Personal") })
                #expect(accountRow.title.contains("Last observation"))
            }
        }
    }

    @Test("ObservationScope isolates child observable updates from re-evaluating parent body")
    func observationScopeIsolatesParent() async throws {
        _ = NSApplication.shared
        let model = ObservedCounter()
        let parentRenders = LockIsolated(0)
        let childRenders = LockIsolated(0)

        let host = NSHostingView(rootView: ScopeParentProbe(
            model: model,
            parentRenders: parentRenders,
            childRenders: childRenders
        ))
        let window = NSWindow(
            contentRect: .init(x: -10_000, y: -10_000, width: 200, height: 60),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        host.layoutSubtreeIfNeeded()
        try await waitUntil { childRenders.value >= 1 }
        let initialParentRenders = parentRenders.value
        let initialChildRenders = childRenders.value

        model.value += 1
        host.layoutSubtreeIfNeeded()
        try await waitUntil { childRenders.value > initialChildRenders }
        #expect(parentRenders.value == initialParentRenders)
    }

    // MARK: - Helpers

    private func quotaEndpoint(used: Double) -> DashboardEndpoint {
        .init(host: .init(id: "local", name: "This Mac", isConnected: true, isSupported: true)) {
            let now = Date()
            return .init(hostID: UUID(), generatedAt: now, timeZoneIdentifier: "UTC", accounts: [
                .init(
                    id: "default", pluginID: "codex", providerName: "Codex", label: "Personal", configurationLabel: "Default",
                    identity: .init(providerID: "codex", accountID: "person", workspaceID: "personal", poolID: "codex"),
                    authentication: .signedIn, availability: .available, quotaObservedAt: now,
                    windows: [.init(id: "week", title: "7 days", usedPercent: used)]
                ),
            ])
        }
    }

    private func waitUntil(
        timeoutIterations: Int = 100,
        _ condition: @MainActor () -> Bool
    ) async throws {
        for _ in 0..<timeoutIterations {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "MacMainThreadPerformanceFixesTests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Condition was not satisfied before timeout",
        ])
    }
}

@Observable
@MainActor
final private class ObservedCounter {
    var value = 0
}

private struct ScopeParentProbe: View {
    let model: ObservedCounter
    let parentRenders: LockIsolated<Int>
    let childRenders: LockIsolated<Int>

    var body: some View {
        let _ = parentRenders.withValue { $0 += 1 }
        ObservationScope {
            let _ = childRenders.withValue { $0 += 1 }
            Text("\(model.value)")
        }
    }
}
