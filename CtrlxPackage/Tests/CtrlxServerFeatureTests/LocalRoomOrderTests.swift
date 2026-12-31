#if os(macOS)
    @testable import CtrlxCore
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

    @MainActor
    @Suite("Local session order")
    struct LocalRoomOrderTests {
        private func settings(_ preferences: PreferencesService) -> AppSettings {
            withDependencies { $0[PreferencesService.self] = preferences } operation: { AppSettings() }
        }

        private func pane(_ id: String, session: String) -> PaneInfo {
            PaneInfo(paneId: id, target: "\(session):0.0", sessionName: session, windowIndex: 0,
                     paneIndex: 0, command: "zsh", currentPath: "/tmp", width: 80, height: 24, isActive: true)
        }

        private func makeEnvironment(settings: AppSettings) -> (tmux: TmuxService, manager: MirrorWindowManager) {
            withDependencies {
                $0[ProcessRunner.self] = .previewValue
                $0[PreferencesService.self] = .inMemory()
            } operation: {
                let tmux = TmuxService()
                let manager = MirrorWindowManager(
                    settings: settings, tmuxService: tmux,
                    paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                    editorSessionManager: EditorSessionManager()
                )
                return (tmux: tmux, manager: manager)
            }
        }

        private func manager(settings: AppSettings) -> MirrorWindowManager {
            makeEnvironment(settings: settings).manager
        }

        @Test("Manual local order persists independently of remote hosts")
        func persistsAndRestoresAutomaticOrder() {
            let preferences = PreferencesService.inMemory()
            let settings = settings(preferences)
            #expect(settings.localSessionOrder.isEmpty)
            settings.setLocalSessionOrder(["b", "a", "b", ""])
            settings.setRemoteSessionOrder(["a", "b"], for: "office")
            settings.setRemoteSessionOrder(["b", "a"], for: "home")
            let reloaded = self.settings(preferences)
            #expect(reloaded.localSessionOrder == ["b", "a"])
            #expect(reloaded.remoteSessionOrder(for: "office") == ["a", "b"])
            #expect(reloaded.remoteSessionOrder(for: "home") == ["b", "a"])

            reloaded.setLocalSessionOrder([])
            #expect(self.settings(preferences).localSessionOrder.isEmpty)
            #expect(reloaded.remoteSessionOrder(for: "office") == ["a", "b"])
            reloaded.setLocalSessionOrder(["a", "b"])
            reloaded.setRemoteSessionOrder([], for: "office")
            #expect(reloaded.localSessionOrder == ["a", "b"])
            #expect(reloaded.remoteSessionOrder(for: "home") == ["b", "a"])
        }

        @Test("Restoring the default order puts working sessions before idle on local and remote lists")
        func restoresActivityPriority() {
            let settings = settings(.inMemory())
            let names = ["biaozhu", "ux", "window", "credit-hl", "cm", "a-terminal"]
            let panes = names.enumerated().map { pane("%\($0.offset)", session: $0.element) }
            let sessions = LocalRoom.groupWindows(LocalTmuxWindow.groupPanes(panes))
            var states = Dictionary(uniqueKeysWithValues: panes.map { ($0.paneId, $0.makePaneState()) })
            for paneID in ["%0", "%1"] {
                states[paneID]?.agentSession = AgentSession(paneId: paneID, state: .idle)
            }
            for paneID in ["%2", "%3"] {
                states[paneID]?.agentSession = AgentSession(paneId: paneID, state: .working)
            }
            states["%4"]?.agentSession = AgentSession(paneId: "%4", state: .doneWorking(summary: nil))

            func localOrder() -> [String] {
                RoomSortData.sortedLocalRooms(
                    sessions, mode: settings.sidebarSortMode, paneStates: states, lastActivity: { _ in nil },
                    sidebarFields: SidebarField.defaultFields, sidebarTerminalFields: SidebarField.defaultTerminalFields,
                    preferredSessionNames: settings.localSessionOrder
                ).map(\.sessionName)
            }
            func remoteOrder() -> [String] {
                RoomSortData.sortedRemoteRooms(
                    RemoteRoom.groupWindows(TmuxWindow.groupPanes(Array(states.values))),
                    mode: settings.sidebarSortMode,
                    sidebarFields: SidebarField.defaultFields, sidebarTerminalFields: SidebarField.defaultTerminalFields,
                    homeDirectory: nil, preferredSessionNames: settings.remoteSessionOrder(for: "office")
                ).map(\.sessionName)
            }

            settings.setLocalSessionOrder(names)
            settings.setRemoteSessionOrder(names, for: "office")
            #expect(localOrder() == names)
            #expect(remoteOrder() == names)

            settings.setLocalSessionOrder([])
            settings.setRemoteSessionOrder([], for: "office")
            let expected = ["cm", "credit-hl", "window", "biaozhu", "ux", "a-terminal"]
            #expect(localOrder() == expected)
            #expect(remoteOrder() == expected)

            states["%2"]?.cliSessionState = .idle
            let updated = ["cm", "credit-hl", "biaozhu", "ux", "window", "a-terminal"]
            #expect(localOrder() == updated)
            #expect(remoteOrder() == updated)
        }

        @Test("Saved automatic strategies survive reload and restoring order", arguments: SidebarSortMode.allCases)
        func preservesSavedSortMode(mode: SidebarSortMode) {
            let preferences = PreferencesService.inMemory()
            preferences.setString(mode.rawValue, AppSettings.Keys.sidebarSortMode.rawValue)
            let settings = settings(preferences)
            settings.setLocalSessionOrder(["b", "a"])
            settings.setLocalSessionOrder([])
            #expect(settings.sidebarSortMode == mode)
            #expect(self.settings(preferences).sidebarSortMode == mode)
        }

        @Test("Discovery without a manual order keeps automatic sorting")
        func automaticDiscoveryDoesNotSaveRank() {
            let settings = settings(.inMemory())
            manager(settings: settings).updatePaneStates(from: [pane("%1", session: "a")])
            #expect(settings.localSessionOrder.isEmpty)
        }

        @Test("Background metadata refresh preserves rename position and appends new sessions")
        func reconcilesLifecycleWithoutMainView() {
            let settings = settings(.inMemory())
            settings.setLocalSessionOrder(["b", "old", "closed"])
            let manager = manager(settings: settings)
            // No confirmed snapshot yet: don't erase the persisted order on startup.
            manager.updatePaneStates(from: [])
            #expect(settings.localSessionOrder == ["b", "old", "closed"])
            let initial = [pane("%1", session: "old"), pane("%2", session: "b"), pane("%3", session: "closed")]
            manager.updatePaneStates(from: initial)

            manager.updatePaneStates(from: [pane("%1", session: "renamed"), pane("%2", session: "b"), pane("%4", session: "new")])
            #expect(settings.localSessionOrder == ["b", "renamed", "new"])
            manager.updatePaneStates(from: [pane("%1", session: "renamed"), pane("%2", session: "b"),
                                           pane("%4", session: "new"), pane("%5", session: "a-later")])
            #expect(settings.localSessionOrder == ["b", "renamed", "new", "a-later"])
            manager.updatePaneStates(from: [])
            #expect(settings.localSessionOrder.isEmpty)
        }

        @Test("Closed names do not regain their old position when reused")
        func reusedNamesAreNewSessions() {
            let settings = settings(.inMemory())
            settings.setLocalSessionOrder(["a", "b"])
            let manager = manager(settings: settings)
            manager.updatePaneStates(from: [pane("%1", session: "a"), pane("%2", session: "b")])
            manager.updatePaneStates(from: [pane("%2", session: "b")])
            manager.updatePaneStates(from: [pane("%2", session: "b"), pane("%3", session: "a")])
            #expect(settings.localSessionOrder == ["b", "a"])
        }

        @Test("Repeated metadata and equivalent moves do not rewrite preferences")
        func unchangedOrderDoesNotWrite() {
            var preferences = PreferencesService.inMemory()
            let writes = LockIsolated(0)
            let setData = preferences.setData
            preferences.setData = { data, key in
                if key == "localSessionOrder" { writes.withValue { $0 += 1 } }
                setData(data, key)
            }
            let settings = settings(preferences)
            settings.setLocalSessionOrder(["b", "a"])
            let manager = manager(settings: settings)
            let panes = [pane("%1", session: "a"), pane("%2", session: "b")]
            manager.updatePaneStates(from: panes)
            let baseline = writes.value
            for _ in 0 ..< 20 {
                manager.updatePaneStates(from: panes)
                settings.setLocalSessionOrder(["b", "a", "b", ""])
            }
            #expect(writes.value == baseline)
        }

        @Test("Pane refresh preserves manual order for resource-only rooms and prunes removed resources")
        func preservesResourceOnlyRoomRankAcrossPaneRefreshes() {
            let preferences = PreferencesService.inMemory()
            let settings = settings(preferences)
            let env = makeEnvironment(settings: settings)
            let resourceRoom = ResourceRoom(id: UUID(), name: "Z-files", directory: "/tmp", isPinned: true)
            env.tmux.resourceRooms = [resourceRoom]

            let zPane = pane("%1", session: "Z-files")
            let aPane = pane("%2", session: "A-shell")
            let bPane = pane("%3", session: "B-shell")

            func pinnedAndCyclingOrder(panes: [PaneInfo]) -> (pinned: [String], cycling: [SidebarRoomSelection]) {
                let rooms = LocalRoom.groupWindows(
                    LocalTmuxWindow.groupPanes(panes),
                    resources: env.tmux.resourceRooms
                )
                let ranks = RemoteRoomOrder.rankByName(settings.localSessionOrder)
                let inputs = rooms.map { room in
                    CrossHostRoomInput(
                        key: CrossHostRoomKey(host: .local, sessionName: room.sessionName),
                        hostDisplayName: "This Mac",
                        hostOrderIndex: 0,
                        roomOrderIndex: ranks[room.sessionName],
                        isHostOnline: true,
                        isOrbie: false,
                        isPinned: true,
                        displayedState: .idle,
                        hasPendingQuestions: false,
                        hasProgress: false,
                        hasActiveWorkflow: false,
                        hasWorkflowAttention: false,
                        lastAgentActivityAt: nil,
                        lastUserInteractionAt: nil,
                        localLastVisitedAt: nil,
                        searchableTexts: [room.sessionName],
                        payload: SidebarRoomSelection.local(sessionName: room.sessionName)
                    )
                }
                let layout = CrossHostRoomGrouping.layout(inputs)
                let visible = SidebarRoomCycling.visibleOrder(
                    groupingMode: .activityFirst,
                    pinnedRooms: layout.pinnedRooms.map(\.payload),
                    activeRooms: layout.activeRooms.map(\.payload),
                    recentRooms: layout.recentRooms.map(\.payload),
                    isRecentCollapsed: false,
                    localRooms: rooms.map(\.sessionName),
                    isLocalExpanded: false,
                    remoteHosts: []
                )
                return (layout.pinnedRooms.map(\.key.sessionName), visible.map(\.selection))
            }

            // 1. Both rooms start with terminals; user drags Z-files ahead of A-shell.
            env.manager.updatePaneStates(from: [zPane, aPane])
            settings.setLocalSessionOrder(["Z-files", "A-shell"])
            env.manager.updatePaneStates(from: [zPane, aPane])
            #expect(settings.localSessionOrder == ["Z-files", "A-shell"])

            // 2. Closing Z-files's last terminal while its file tab survives must retain Z-files's rank.
            env.manager.updatePaneStates(from: [aPane])
            #expect(settings.localSessionOrder == ["Z-files", "A-shell"])
            #expect(self.settings(preferences).localSessionOrder == ["Z-files", "A-shell"])
            let afterClosingTerminal = pinnedAndCyclingOrder(panes: [aPane])
            #expect(afterClosingTerminal.pinned == ["Z-files", "A-shell"])
            #expect(afterClosingTerminal.cycling == [.local(sessionName: "Z-files"), .local(sessionName: "A-shell")])

            // 3. Re-dragging resource-only room first and repeating periodic refreshes keeps order stable,
            //    even when a third terminal room joins.
            settings.setLocalSessionOrder(["Z-files", "A-shell"])
            for _ in 0..<5 {
                env.manager.updatePaneStates(from: [aPane])
            }
            #expect(settings.localSessionOrder == ["Z-files", "A-shell"])

            env.manager.updatePaneStates(from: [aPane, bPane])
            #expect(settings.localSessionOrder == ["Z-files", "A-shell", "B-shell"])
            let withThirdRoom = pinnedAndCyclingOrder(panes: [aPane, bPane])
            #expect(withThirdRoom.pinned == ["Z-files", "A-shell", "B-shell"])
            #expect(withThirdRoom.cycling == [
                .local(sessionName: "Z-files"),
                .local(sessionName: "A-shell"),
                .local(sessionName: "B-shell"),
            ])

            // 4. Removing Z-files's last resource tab prunes its stale rank on the next refresh.
            env.tmux.resourceRooms = []
            env.manager.updatePaneStates(from: [aPane, bPane])
            #expect(settings.localSessionOrder == ["A-shell", "B-shell"])
            #expect(self.settings(preferences).localSessionOrder == ["A-shell", "B-shell"])
        }

        @Test("Deleting resource-only rooms with zero terminals prunes ranks and restores automatic ordering")
        func deletingResourceOnlyRoomsWithZeroTerminalsPrunesRankAndRestoresAutomaticOrder() {
            let preferences = PreferencesService.inMemory()
            let settings = settings(preferences)
            let env = makeEnvironment(settings: settings)

            let zOriginal = ResourceRoom(id: UUID(), name: "Z-files", directory: "/tmp", isPinned: true)
            let aOriginal = ResourceRoom(id: UUID(), name: "A-files", directory: "/tmp", isPinned: true)
            env.tmux.resourceRooms = [zOriginal, aOriginal]

            let zPane = pane("%1", session: "Z-files")
            let aPane = pane("%2", session: "A-files")

            func pinnedOrder() -> [String] {
                let rooms = LocalRoom.groupWindows([], resources: env.tmux.resourceRooms)
                let ranks = RemoteRoomOrder.rankByName(settings.localSessionOrder)
                let inputs = rooms.map { room in
                    CrossHostRoomInput(
                        key: CrossHostRoomKey(host: .local, sessionName: room.sessionName),
                        hostDisplayName: "This Mac",
                        hostOrderIndex: 0,
                        roomOrderIndex: ranks[room.sessionName],
                        isHostOnline: true,
                        isOrbie: false,
                        isPinned: true,
                        displayedState: .idle,
                        hasPendingQuestions: false,
                        hasProgress: false,
                        hasActiveWorkflow: false,
                        hasWorkflowAttention: false,
                        lastAgentActivityAt: nil,
                        lastUserInteractionAt: nil,
                        localLastVisitedAt: nil,
                        searchableTexts: [room.sessionName],
                        payload: room.sessionName
                    )
                }
                return CrossHostRoomGrouping.layout(inputs).pinnedRooms.map(\.key.sessionName)
            }

            // 1. Pin both rooms and move Z-files ahead of A-files, then close both terminals.
            env.manager.updatePaneStates(from: [zPane, aPane])
            settings.setLocalSessionOrder(["Z-files", "A-files"])
            env.manager.updatePaneStates(from: [aPane])
            env.manager.updatePaneStates(from: [])
            #expect(settings.localSessionOrder == ["Z-files", "A-files"])
            #expect(pinnedOrder() == ["Z-files", "A-files"])

            // 2. Delete Z-files while zero terminals exist; repeated empty refreshes must prune Z-files.
            env.tmux.resourceRooms = [aOriginal]
            env.manager.updatePaneStates(from: [])
            env.manager.updatePaneStates(from: [])
            #expect(settings.localSessionOrder == ["A-files"])
            #expect(self.settings(preferences).localSessionOrder == ["A-files"])
            #expect(pinnedOrder() == ["A-files"])

            // 3. Reusing the name Z-files with a new UUID must NOT inherit its deleted first-place rank.
            let zRecreated = ResourceRoom(id: UUID(), name: "Z-files", directory: "/tmp", isPinned: true)
            env.tmux.resourceRooms = [aOriginal, zRecreated]
            #expect(pinnedOrder() == ["A-files", "Z-files"])
            env.manager.updatePaneStates(from: [])
            #expect(settings.localSessionOrder == ["A-files", "Z-files"])
            #expect(pinnedOrder() == ["A-files", "Z-files"])

            // 4. Deleting all remaining resource-only rooms empties localSessionOrder so future rooms stay automatic.
            env.tmux.resourceRooms = []
            env.manager.updatePaneStates(from: [])
            #expect(settings.localSessionOrder.isEmpty)
            #expect(self.settings(preferences).localSessionOrder.isEmpty)

            let cFresh = ResourceRoom(id: UUID(), name: "C-fresh", directory: "/tmp", isPinned: true)
            let bFresh = ResourceRoom(id: UUID(), name: "B-fresh", directory: "/tmp", isPinned: true)
            env.tmux.resourceRooms = [cFresh]
            env.manager.updatePaneStates(from: [])
            env.tmux.resourceRooms = [cFresh, bFresh]
            env.manager.updatePaneStates(from: [])
            #expect(settings.localSessionOrder.isEmpty)
            #expect(pinnedOrder() == ["B-fresh", "C-fresh"])
        }

        @Test("Observed restored resource room is pruned immediately if closed after startup before pane polling")
        func closingSoleRestoredResourceRoomPrunesRankImmediately() {
            let preferences = PreferencesService.inMemory()
            let settings = settings(preferences)
            let env = makeEnvironment(settings: settings)

            // Cold launch restores persisted order before tmux or resource rooms finish restoring.
            settings.setLocalSessionOrder(["Z-files"])
            env.manager.updatePaneStates(from: [])
            #expect(settings.localSessionOrder == ["Z-files"])

            // Recovery observes restored resource room without pruning prematurely.
            env.manager.observeResourceRoomNames(["Z-files"])
            #expect(settings.localSessionOrder == ["Z-files"])

            // Once recovery completes and the user closes that sole resource room, immediate reconcile clears it.
            env.manager.reconcileLocalResourceRoomOrder(resourceSessionNames: [])
            #expect(settings.localSessionOrder.isEmpty)
            #expect(self.settings(preferences).localSessionOrder.isEmpty)
        }

        @Test("The shared local sorter honors manual rank across modes and state changes", arguments: SidebarSortMode.allCases)
        func manualRankOverridesAutomaticMode(mode: SidebarSortMode) {
            let panes = [pane("%1", session: "a"), pane("%2", session: "b"), pane("%3", session: "new")]
            let sessions = LocalRoom.groupWindows(LocalTmuxWindow.groupPanes(panes))
            var states = Dictionary(uniqueKeysWithValues: panes.map { ($0.paneId, $0.makePaneState()) })
            func sorted(_ preference: [String]) -> [String] {
                RoomSortData.sortedLocalRooms(
                    sessions, mode: mode, paneStates: states, lastActivity: { _ in nil },
                    sidebarFields: SidebarField.defaultFields, sidebarTerminalFields: SidebarField.defaultTerminalFields,
                    preferredSessionNames: preference
                ).map(\.sessionName)
            }
            #expect(sorted(["b", "a"]) == ["b", "a", "new"])
            states["%1"]?.cliSessionState = .waiting
            #expect(sorted(["b", "a"]) == ["b", "a", "new"])
            #expect(sorted([]).first == "a")
        }
    }
#endif
