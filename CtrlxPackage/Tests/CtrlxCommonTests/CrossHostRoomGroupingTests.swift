import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing

@Suite("Cross-host room grouping, pinning and activity")
struct CrossHostRoomGroupingTests {
    private let baseTime = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeInput(
        host: RoomHostKey,
        hostName: String,
        hostOrder: Int = 0,
        session: String,
        isOnline: Bool = true,
        isOrbie: Bool = false,
        isPinned: Bool = false,
        displayedState: CLIRoomState? = .idle,
        hasPendingQuestions: Bool = false,
        hasProgress: Bool = false,
        hasActiveWorkflow: Bool = false,
        hasWorkflowAttention: Bool = false,
        lastAgentActivityAt: Date? = nil,
        sessionActivityAt: Date? = nil,
        localLastVisitedAt: Date? = nil,
        searchableTexts: [String]? = nil
    ) -> CrossHostRoomInput<String> {
        CrossHostRoomInput(
            key: CrossHostRoomKey(host: host, sessionName: session),
            hostDisplayName: hostName,
            hostOrderIndex: hostOrder,
            isHostOnline: isOnline,
            isOrbie: isOrbie,
            isPinned: isPinned,
            displayedState: displayedState,
            hasPendingQuestions: hasPendingQuestions,
            hasProgress: hasProgress,
            hasActiveWorkflow: hasActiveWorkflow,
            hasWorkflowAttention: hasWorkflowAttention,
            lastAgentActivityAt: lastAgentActivityAt,
            sessionActivityAt: sessionActivityAt,
            localLastVisitedAt: localLastVisitedAt,
            searchableTexts: searchableTexts ?? [session, hostName],
            payload: "\(hostName)/\(session)"
        )
    }

    @Test("Orders active tiers across hosts, caps recent to 5, and excludes offline hosts")
    func multiHostPriorityAndRecentCap() {
        var inputs: [CrossHostRoomInput<String>] = [
            makeInput(
                host: .remote(hostID: "h2"), hostName: "Mac Studio", hostOrder: 1,
                session: "waiting-room", displayedState: .waiting,
                lastAgentActivityAt: baseTime.addingTimeInterval(-60)
            ),
            makeInput(
                host: .remote(hostID: "h1"), hostName: "MacBook Pro", hostOrder: 0,
                session: "working-room", displayedState: .working,
                lastAgentActivityAt: baseTime.addingTimeInterval(-120)
            ),
            makeInput(
                host: .remote(hostID: "h2"), hostName: "Mac Studio", hostOrder: 1,
                session: "progress-shell", displayedState: nil, hasProgress: true
            ),
            makeInput(
                host: .remote(hostID: "h1"), hostName: "MacBook Pro", hostOrder: 0,
                session: "pinned-shell", isPinned: true, displayedState: nil,
                sessionActivityAt: baseTime.addingTimeInterval(-3_600)
            ),
            // Offline host must never enter Active or Recent even if cached as working/pinned.
            makeInput(
                host: .remote(hostID: "h3"), hostName: "Offline Box", hostOrder: 2,
                session: "stale-working", isOnline: false, isPinned: true,
                displayedState: .working, lastAgentActivityAt: baseTime
            ),
            // Stale quiet room (>30 min) stays out of Active and Recent.
            makeInput(
                host: .remote(hostID: "h1"), hostName: "MacBook Pro", hostOrder: 0,
                session: "old-idle", displayedState: .idle,
                lastAgentActivityAt: baseTime.addingTimeInterval(-35 * 60)
            ),
        ]

        // Add 6 recent rooms (mix of agent activity, tmux session_activity, and local visits)
        // to verify the 5-item cap and descending recency order.
        for index in 1...6 {
            inputs.append(makeInput(
                host: .remote(hostID: index % 2 == 0 ? "h2" : "h1"),
                hostName: index % 2 == 0 ? "Mac Studio" : "MacBook Pro",
                hostOrder: index % 2 == 0 ? 1 : 0,
                session: "recent-\(index)",
                displayedState: index == 1 ? nil : .idle,
                sessionActivityAt: index == 1 ? baseTime.addingTimeInterval(-TimeInterval(index * 60)) : nil,
                localLastVisitedAt: index != 1 ? baseTime.addingTimeInterval(-TimeInterval(index * 60)) : nil
            ))
        }

        let layout = CrossHostRoomGrouping.layout(inputs, now: baseTime)

        #expect(layout.activeRooms.map(\.key.sessionName) == [
            "waiting-room",
            "working-room",
            "progress-shell",
            "pinned-shell",
        ])
        #expect(layout.recentRooms.count == 5)
        #expect(layout.recentRooms.map(\.key.sessionName) == [
            "recent-1",
            "recent-2",
            "recent-3",
            "recent-4",
            "recent-5",
        ])
        // Plain terminal with recent tmux session_activity enters Recent, never Active/Working.
        #expect(layout.recentRooms.first?.tier == .recent)

        let h1Summary = layout.summary(for: .remote(hostID: "h1"))
        #expect(h1Summary.attentionCount == 0)
        #expect(h1Summary.workingCount == 1)
        #expect(h1Summary.pinnedCount == 1)
        #expect(h1Summary.summaryText(isOnline: true) == "1 active · 6")

        let h2Summary = layout.summary(for: .remote(hostID: "h2"))
        #expect(h2Summary.attentionCount == 1)
        #expect(h2Summary.workingCount == 1)
        #expect(h2Summary.summaryText(isOnline: true) == "1 attention · 5")

        let h3Summary = layout.summary(for: .remote(hostID: "h3"))
        #expect(h3Summary.activeCount == 0)
        #expect(h3Summary.totalCount == 1)
        #expect(h3Summary.summaryText(isOnline: false) == "Offline")
    }

    @Test("Orbie system rooms stay out of Active/Recent unless needing human attention")
    func orbieRoomVisibilityRules() {
        let inputs = [
            makeInput(
                host: .remote(hostID: "h1"), hostName: "MacBook Pro",
                session: "Orbie", isOrbie: true, isPinned: true,
                displayedState: .working, lastAgentActivityAt: baseTime
            ),
            makeInput(
                host: .remote(hostID: "h2"), hostName: "Mac Studio",
                session: "Orbie", isOrbie: true, displayedState: .waiting,
                hasPendingQuestions: true, lastAgentActivityAt: baseTime
            ),
        ]

        let layout = CrossHostRoomGrouping.layout(inputs, now: baseTime)
        #expect(layout.activeRooms.count == 1)
        #expect(layout.activeRooms.first?.key == CrossHostRoomKey(host: .remote(hostID: "h2"), sessionName: "Orbie"))
        #expect(layout.recentRooms.isEmpty)
    }

    @Test("Cross-host duplicate room names stay isolated and support multi-word search")
    func duplicateNamesAndSearch() {
        let inputs = [
            makeInput(
                host: .remote(hostID: "h1"), hostName: "MacBook Pro", hostOrder: 0,
                session: "ctrlx", displayedState: .idle,
                lastAgentActivityAt: baseTime.addingTimeInterval(-3_600)
            ),
            makeInput(
                host: .remote(hostID: "h2"), hostName: "Mac Studio", hostOrder: 1,
                session: "ctrlx", displayedState: .working,
                lastAgentActivityAt: baseTime.addingTimeInterval(-30)
            ),
            makeInput(
                host: .remote(hostID: "h3"), hostName: "Linux Dev", hostOrder: 2,
                session: "ctrlx", isOnline: false, displayedState: .idle
            ),
        ]

        let layout = CrossHostRoomGrouping.layout(inputs, now: baseTime)
        let allMatches = CrossHostRoomGrouping.search(layout.allEntries, query: "ctrlx")
        #expect(allMatches.map(\.hostDisplayName) == ["Mac Studio", "MacBook Pro", "Linux Dev"])

        let studioMatches = CrossHostRoomGrouping.search(layout.allEntries, query: "studio ctrlx")
        #expect(studioMatches.count == 1)
        #expect(studioMatches.first?.key == CrossHostRoomKey(host: .remote(hostID: "h2"), sessionName: "ctrlx"))
    }

    @Test("RoomVisitHistory persists, migrates renames, and clears removed hosts")
    func roomVisitHistoryLifecycle() {
        var history = RoomVisitHistory()
        history.record(host: .remote(hostID: "h1"), sessionName: "api", at: baseTime)
        history.record(host: .remote(hostID: "h2"), sessionName: "api", at: baseTime.addingTimeInterval(60))
        history.record(host: .local, sessionName: "stale", at: baseTime.addingTimeInterval(-8 * 24 * 60 * 60))

        // Old entry beyond 7-day retention should be pruned on next record.
        history.record(host: .local, sessionName: "fresh", at: baseTime)
        #expect(history.lastVisited(host: .local, sessionName: "stale") == nil)
        #expect(history.lastVisited(host: .local, sessionName: "fresh") == baseTime)

        history.rename(host: .remote(hostID: "h1"), from: "api", to: "api-v2")
        #expect(history.lastVisited(host: .remote(hostID: "h1"), sessionName: "api") == nil)
        #expect(history.lastVisited(host: .remote(hostID: "h1"), sessionName: "api-v2") == baseTime)
        // Other host's same-named room must remain untouched.
        #expect(history.lastVisited(host: .remote(hostID: "h2"), sessionName: "api") == baseTime.addingTimeInterval(60))

        let roundTripped = RoomVisitHistory.decoded(from: history.encoded())
        #expect(roundTripped == history)

        var cleaned = roundTripped
        cleaned.removeHost(.remote(hostID: "h1"))
        #expect(cleaned.lastVisited(host: .remote(hostID: "h1"), sessionName: "api-v2") == nil)
        #expect(cleaned.lastVisited(host: .remote(hostID: "h2"), sessionName: "api") != nil)
    }

    @MainActor
    @Test("RoomStore tracks supportsSessionPinning capability and RemoteRoom sorts pinned and sessionActivityAt")
    func roomStoreCapabilityAndSorting() {
        let store = RoomStore()
        let t1 = Date(timeIntervalSince1970: 1_760_000_000)
        let t2 = t1.addingTimeInterval(120)

        let panes: [String: PaneState] = [
            "%1": PaneState(
                paneId: "%1", target: "plain-old:0.0", sessionName: "plain-old",
                isActive: true, isWindowActive: true, sessionActivityAt: t1
            ),
            "%2": PaneState(
                paneId: "%2", target: "plain-new:0.0", sessionName: "plain-new",
                isActive: true, isWindowActive: true, sessionActivityAt: t2
            ),
            "%3": PaneState(
                paneId: "%3", target: "pinned-plain:0.0", sessionName: "pinned-plain",
                isActive: true, isWindowActive: true, isPinned: true, sessionActivityAt: t1
            ),
            "%4": PaneState(
                paneId: "%4", target: "working-agent:0.0", sessionName: "working-agent",
                isActive: true, isWindowActive: true,
                agentSession: AgentSession(paneId: "%4", state: .working)
            ),
        ]

        store.handleStateUpdate(SessionStateMessage(
            pairId: "new-host",
            paneStates: panes,
            supportsSessionPinning: true
        ))
        #expect(store.hostsSupportingSessionPinning.contains("new-host"))

        let sorted = RoomSortData.sortedRemoteRooms(
            store.rooms(for: "new-host"),
            mode: .statusPriority,
            sidebarFields: SidebarField.defaultFields,
            sidebarTerminalFields: SidebarField.defaultTerminalFields,
            homeDirectory: nil
        )
        #expect(sorted.map(\.sessionName) == [
            "working-agent",
            "pinned-plain",
            "plain-new",
            "plain-old",
        ])

        // Legacy Host without supportsSessionPinning clears capability.
        store.handleStateUpdate(SessionStateMessage(pairId: "old-host", paneStates: [:]))
        #expect(!store.hostsSupportingSessionPinning.contains("old-host"))

        store.clearRooms(for: "new-host")
        #expect(!store.hostsSupportingSessionPinning.contains("new-host"))
    }

    @Test("Wire models decode legacy JSON without isPinned, sessionActivityAt, or supportsSessionPinning")
    func legacyWireCompatibility() throws {
        let pane = PaneState(paneId: "%1", sessionName: "alpha", isPinned: true, sessionActivityAt: baseTime)
        let encodedPane = try JSONEncoder().encode(pane)
        let decodedPane = try JSONDecoder().decode(PaneState.self, from: encodedPane)
        #expect(decodedPane.isPinned == true)
        #expect(decodedPane.sessionActivityAt == baseTime)

        let command = SetSessionPinned(sessionName: "alpha", pinned: true)
        let decodedCommand = try JSONDecoder().decode(CommandType.self, from: JSONEncoder().encode(command.commandType))
        #expect(decodedCommand == .setSessionPinned(command))

        let resourceID = UUID()
        let resourceCommand = SetSessionPinned(sessionName: "docs", pinned: true, resourceSessionID: resourceID)
        let decodedResourceCommand = try JSONDecoder().decode(CommandType.self, from: JSONEncoder().encode(resourceCommand.commandType))
        #expect(decodedResourceCommand == .setSessionPinned(resourceCommand))

        // Legacy payload without resourceSessionID still decodes with nil.
        let legacyPinJSON = Data(#"{"sessionName":"alpha","pinned":true}"#.utf8)
        let decodedLegacyPin = try JSONDecoder().decode(SetSessionPinned.self, from: legacyPinJSON)
        #expect(decodedLegacyPin == SetSessionPinned(sessionName: "alpha", pinned: true, resourceSessionID: nil))

        let state = SessionStateMessage(pairId: "h1", paneStates: ["%1": pane], supportsSessionPinning: true)
        let forwarded = state.withPairId("h2")
        #expect(forwarded.pairId == "h2")
        #expect(forwarded.supportsSessionPinning == true)

        let resource = ResourceRoom(id: UUID(), name: "docs", directory: "/tmp", isPinned: true)
        let decodedResource = try JSONDecoder().decode(ResourceRoom.self, from: JSONEncoder().encode(resource))
        #expect(decodedResource.isPinned == true)
    }

    @Test("SidebarSortMode satisfies strict weak ordering when mixing pinned and unpinned rooms in the same status")
    func sidebarSortModeStrictWeakOrdering() {
        let older = baseTime.addingTimeInterval(-600)
        let newer = baseTime.addingTimeInterval(-60)

        func makeRoom(
            _ name: String,
            displayed: CLIRoomState?,
            isPinned: Bool,
            activity: Date?
        ) -> RoomSortData {
            RoomSortData(
                sessionName: name,
                primaryLabel: name,
                hasClaude: displayed != nil,
                statusPriority: RoomSortData.statusPriority(displayed: displayed),
                statusPriorityIdleFirst: RoomSortData.statusPriorityIdleFirst(displayed: displayed),
                latestEventTimestamp: activity,
                isPinned: isPinned
            )
        }

        // Check every pair in both orders AND rotated/reversed inputs for both priority modes.
        let modes: [SidebarSortMode] = [.statusPriority, .statusPriorityIdleFirst]
        let statuses: [CLIRoomState?] = [.waiting, .working, .idle, nil]

        for mode in modes {
            for displayed in statuses {
                let items = [
                    makeRoom("zeta", displayed: displayed, isPinned: true, activity: older),
                    makeRoom("alpha", displayed: displayed, isPinned: false, activity: newer),
                    makeRoom("beta", displayed: displayed, isPinned: true, activity: newer),
                    makeRoom("gamma", displayed: displayed, isPinned: false, activity: older),
                ]
                let expected = mode.sorted(items) { $0 }.map(\.sessionName)
                #expect(mode.sorted(Array(items.reversed())) { $0 }.map(\.sessionName) == expected)
                for shift in 1..<items.count {
                    let rotated = Array(items[shift...]) + Array(items[..<shift])
                    #expect(mode.sorted(rotated) { $0 }.map(\.sessionName) == expected)
                }
                // Pairwise antisymmetry: sorting [a, b] and [b, a] must always agree.
                for i in items.indices {
                    for j in items.indices where i != j {
                        let ab = mode.sorted([items[i], items[j]]) { $0 }.map(\.sessionName)
                        let ba = mode.sorted([items[j], items[i]]) { $0 }.map(\.sessionName)
                        #expect(ab == ba)
                    }
                }
                // Pinned rooms must always come before unpinned rooms in the same status bucket.
                #expect(Set(expected.prefix(2)) == ["beta", "zeta"])
                #expect(Set(expected.suffix(2)) == ["alpha", "gamma"])
            }
        }

        // Also verify mixed working + idle with pinned in `.statusPriorityIdleFirst`
        // (waiting(0) -> pinned(1, recency) -> idle(2, recency) -> working(3) -> plain(4)).
        let mixedIdleFirst = [
            makeRoom("work-pinned", displayed: .working, isPinned: true, activity: newer),
            makeRoom("idle-unpinned", displayed: .idle, isPinned: false, activity: newer),
            makeRoom("idle-pinned", displayed: .idle, isPinned: true, activity: older),
            makeRoom("work-unpinned", displayed: .working, isPinned: false, activity: newer),
        ]
        let forward = SidebarSortMode.statusPriorityIdleFirst.sorted(mixedIdleFirst) { $0 }.map(\.sessionName)
        let backward = SidebarSortMode.statusPriorityIdleFirst.sorted(Array(mixedIdleFirst.reversed())) { $0 }.map(\.sessionName)
        #expect(forward == ["work-pinned", "idle-pinned", "idle-unpinned", "work-unpinned"])
        #expect(backward == forward)
    }

    @Test("Advancing evaluation clock ages rooms out of Recent and refreshes relative labels")
    func clockAdvanceUpdatesRecentAndRelativeLabels() {
        let activity = baseTime
        let inputs = [
            makeInput(
                host: .local, hostName: "This Mac",
                session: "terminal-a", displayedState: nil,
                sessionActivityAt: activity
            ),
        ]

        let fiveMinutesLater = activity.addingTimeInterval(5 * 60)
        let freshLayout = CrossHostRoomGrouping.layout(inputs, now: fiveMinutesLater)
        #expect(freshLayout.recentRooms.map(\.key.sessionName) == ["terminal-a"])
        #expect(RoomActivityRelativeTime.label(for: activity, relativeTo: fiveMinutesLater) == "5m ago")

        let oneHourLater = activity.addingTimeInterval(65 * 60)
        let agedLayout = CrossHostRoomGrouping.layout(inputs, now: oneHourLater)
        #expect(agedLayout.recentRooms.isEmpty)
        #expect(agedLayout.allEntries.first?.tier == .quiet)
        #expect(RoomActivityRelativeTime.label(for: activity, relativeTo: oneHourLater) == "1h ago")

        // Quiet-only search path (P2-09): Active and Recent are empty, yet refreshing the clock when
        // search opens advances the matched room's relative label from 31m ago to 1h ago.
        let initialNow = activity.addingTimeInterval(31 * 60)
        let initialLayout = CrossHostRoomGrouping.layout(inputs, now: initialNow)
        #expect(initialLayout.activeRooms.isEmpty)
        #expect(initialLayout.recentRooms.isEmpty)
        let initialMatch = CrossHostRoomGrouping.search(initialLayout.allEntries, query: "terminal-a").first
        #expect(RoomActivityRelativeTime.label(for: initialMatch?.effectiveRecencyTimestamp, relativeTo: initialNow) == "31m ago")

        let afterOneHour = initialNow.addingTimeInterval(60 * 60)
        let refreshedLayout = CrossHostRoomGrouping.layout(inputs, now: afterOneHour)
        let refreshedMatch = CrossHostRoomGrouping.search(refreshedLayout.allEntries, query: "terminal-a").first
        #expect(RoomActivityRelativeTime.label(for: refreshedMatch?.effectiveRecencyTimestamp, relativeTo: afterOneHour) == "1h ago")
    }
}
