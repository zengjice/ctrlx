@testable import CtrlxCore
import AppKit
import CtrlxCommon
import CtrlxNetworking
import Foundation
import Observation
import SwiftUI
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
struct AgentForkShortcutTests {
    @Test("A retained quick Fork action resolves the current source and connection when invoked", arguments: [false, true], [false, true])
    func actionResolvesCurrentTarget(changesHost: Bool, available: Bool) throws {
        let oldSource = try #require(AgentForkSource(pane: .init(
            paneId: "%1", sessionName: "old", tmuxWindowId: "@1", currentPath: "/old",
            agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: UUID().uuidString
        )))
        let source = try #require(AgentForkSource(pane: .init(
            paneId: "%2", sessionName: "work", tmuxWindowId: "@2", currentPath: "/current",
            agentSession: .init(paneId: "%2", pluginID: "codex"), claudeSessionID: UUID().uuidString
        )))
        var inputState = ViewerWorkspaceInputState()
        inputState.update(.init(pairId: "current-pair", paneStates: [:]))
        let latest = AgentForkShortcut.Target(
            source: source, tabName: "Current", hostID: changesHost ? "current-host" : nil, inputState: changesHost ? inputState : nil
        )
        var current: AgentForkShortcut.Target? = .init(source: oldSource, tabName: "Old", hostID: nil, inputState: nil)
        var resolved = 0
        var launched: (AgentForkShortcut.Target, ForkAgentSession)?
        let action = AgentForkShortcut.action(resolve: { resolved += 1
            return current
        }) { launched = ($0, $1) }
        #expect(resolved == 0)

        current = available ? latest : nil
        action()

        #expect(resolved == 1)
        if available {
            let (target, request) = try #require(launched)
            #expect(target.source == source && request.source == source)
            #expect(target.hostID == latest.hostID && target.inputState == latest.inputState)
            #expect(request.windowName?.hasPrefix("Current-") == true)
            #expect(request.inheritsSourceConfiguration == true)
        } else {
            #expect(launched == nil)
        }
    }

    @Test("Quick Fork adopts its right terminal without reselecting the detached workspace", arguments: [nil, "host"] as [String?], [false, true])
    func detachedForkPreservesSource(hostID: String?, sourceOnRight: Bool) throws {
        let manager = DetachedTerminalWindows()
        let earlier = try #require(DetachedTerminalTarget(hostID: hostID, windowID: "@1"))
        let source = try #require(DetachedTerminalTarget(hostID: hostID, windowID: "@2"))
        let fork = try #require(DetachedTerminalTarget(hostID: hostID, windowID: "@3"))
        manager.reserve(earlier)
        let workspace = try #require(manager.workspace(containing: earlier))
        try #require(manager.merge(source, into: workspace.id, session: { _ in "work" }))
        let tabs = workspace.tabs.tabs(hostID: hostID, session: "work")
        if sourceOnRight {
            tabs.rightSide.insert(.window(source.windowID))
            tabs.selectedRight = .window(source.windowID)
        }
        let revision = workspace.selectionRevision

        try #require(manager.merge(fork, into: workspace.id, select: false, session: { _ in "work" }))
        tabs.showForkSplit(sourceWindowID: source.windowID, forkWindowID: fork.windowID)

        #expect(manager.workspace(containing: fork) === workspace)
        #expect(Set(workspace.members) == [earlier, source, fork])
        #expect(workspace.selection == .window(source.windowID))
        #expect(workspace.selectionRevision == revision)
        #expect(!tabs.rightSide.contains(.window(source.windowID)))
        #expect(tabs.selectedRight == .window(fork.windowID))
        #expect(tabs.splitRatio == 0.5 && tabs.isRightPaneFocused)
    }

    @Test("The native workbench renders source and Fork side by side at 1:1")
    func nativeSplitGeometry() async throws {
        _ = NSApplication.shared
        let tabs = RoomFileTabsState()
        tabs.showForkSplit(sourceWindowID: "@1", forkWindowID: "@2")
        var frames: [String: CGRect] = [:]
        let view = SplitDetailContent(sessionTabs: tabs) {
            Text("Source").frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames["source"] = $0 }
        } right: {
            Text("Fork").frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames["fork"] = $0 }
        }
        let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        window.contentView?.layoutSubtreeIfNeeded()
        let source = try #require(frames["source"])
        let fork = try #require(frames["fork"])
        #expect(abs(source.width - fork.width) < 1)
        #expect(abs(source.width - 448) < 1)
        #expect(source.maxX <= fork.minX && source.height == fork.height)
    }

    @Test("Quick Fork names the new tab from its source and keeps all destinations unchanged")
    func request() throws {
        let source = try #require(AgentForkSource(pane: .init(paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/source", agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: UUID().uuidString)))
        let request = try AgentForkShortcut.request(source: source, tabName: "我的 tab", date: Date(timeIntervalSince1970: 0), timeZone: #require(TimeZone(secondsFromGMT: 0)))
        #expect(request.windowName == "我的 tab-19700101-000000-000")
        #expect(request.source == source && request.inheritsSourceConfiguration == true)
        #expect(request.workingDirectory == nil && request.worktree == nil && request.targetProviderID == nil)
        try request.validateName()
    }

    @Test("Fork displays source left and new tab right at equal width, including a right-side source", arguments: [false, true])
    func split(sourceOnRight: Bool) throws {
        let tabs = RoomFileTabsState()
        let browser = UUID()
        tabs.rightSide = [.browser(browser), .window("@3")]
        if sourceOnRight {
            tabs.rightSide.insert(.window("@1"))
        }
        tabs.splitRatio = 0.73
        let shared = SharedTerminalLayout(leftWindowId: "@2", rightWindowIds: sourceOnRight ? ["@1", "@3"] : ["@3"], selectedRightWindowId: "@3", splitRatio: 0.73, revision: 1)
        tabs.applySharedTerminalLayout(shared, liveWindowIds: ["@1", "@2", "@3", "@4"])
        tabs.placeRemoteTerminal("@1", onRight: false, sessionWindowIDs: ["@1", "@2", "@3", "@4"])
        tabs.placeRemoteTerminal("@4", onRight: true, sessionWindowIDs: ["@1", "@2", "@3", "@4"])
        tabs.showForkSplit(sourceWindowID: "@1", forkWindowID: "@4")
        tabs.recordRemoteLeftTerminalSelection("@1")
        tabs.recordRemoteSplitRatio(0.5)
        let request = try #require(tabs.remoteTerminalLayoutRequest(sessionName: "work", sessionWindowIDs: ["@1", "@2", "@3", "@4"], visibleWindowIDs: ["@1", "@2", "@3", "@4"], selectedLeftWindowID: "@1", shared: shared))
        #expect(request.leftWindowId == "@1" && request.rightWindowIds.contains("@4"))
        #expect(request.selectedRightWindowId == "@4" && request.splitRatio == 0.5)
        #expect(tabs.selectedRight == .window("@4") && tabs.isRightPaneFocused)
        #expect(!tabs.rightSide.contains(.window("@1")))
        #expect(tabs.rightSide.contains(.browser(browser)))
    }

    @Test("Quick Fork placement respects split toggle, pane side, and prioritizes user navigation/focus/split changes")
    func placementDecisionCoversSplitToggleSidesAndUserInterruption() {
        func origin(
            hostID: String? = nil,
            session: String = "work",
            sourceWindowID: String = "@1",
            sourceOnRight: Bool = false,
            wasSplit: Bool = false,
            opensInSplit: Bool = false,
            focusedPaneID: String? = "%1"
        ) -> QuickForkOrigin {
            QuickForkOrigin(
                hostID: hostID,
                sessionName: session,
                sourceWindowID: sourceWindowID,
                sourceOnRight: sourceOnRight,
                wasSplit: wasSplit,
                opensInSplit: opensInSplit,
                focusedPaneID: focusedPaneID
            )
        }

        func live(
            hostID: String? = nil,
            session: String? = "work",
            activeTerminalWindowID: String? = "@1",
            isRightPaneFocused: Bool = false,
            isSplit: Bool = false,
            ownsSourceWindow: Bool = true,
            sourceStillOnRight: Bool = false,
            focusedPaneID: String? = "%1"
        ) -> QuickForkLiveState {
            QuickForkLiveState(
                hostID: hostID,
                sessionName: session,
                activeTerminalWindowID: activeTerminalWindowID,
                isRightPaneFocused: isRightPaneFocused,
                isSplit: isSplit,
                ownsSourceWindow: ownsSourceWindow,
                sourceStillOnRight: sourceStillOnRight,
                focusedPaneID: focusedPaneID
            )
        }

        // 1. Default split OFF: opens as a normal tab on the active side without changing split.
        let leftDefault = origin(opensInSplit: false).placementDecision(live: live())
        #expect(leftDefault == .foregroundLeftTab)
        #expect(leftDefault.selectsDetachedWindow)
        #expect(leftDefault.presentationOutcome == .presentedForeground)

        let leftWithExistingSplit = origin(wasSplit: true, opensInSplit: false).placementDecision(live: live(isSplit: true))
        #expect(leftWithExistingSplit == .foregroundLeftTab)

        let rightDefault = origin(sourceOnRight: true, wasSplit: true, opensInSplit: false)
            .placementDecision(live: live(isRightPaneFocused: true, isSplit: true, sourceStillOnRight: true))
        #expect(rightDefault == .foregroundRightTab)
        #expect(!rightDefault.selectsDetachedWindow)
        #expect(rightDefault.presentationOutcome == .presentedForeground)

        // 2. Split ON: opens 1:1 split beside source from either side.
        let splitFromLeft = origin(opensInSplit: true).placementDecision(live: live())
        #expect(splitFromLeft == .foregroundSplitBesideSource)
        #expect(!splitFromLeft.selectsDetachedWindow)

        let splitFromRight = origin(sourceOnRight: true, wasSplit: true, opensInSplit: true)
            .placementDecision(live: live(isRightPaneFocused: true, isSplit: true, sourceStillOnRight: true))
        #expect(splitFromRight == .foregroundSplitBesideSource)

        // 3. Any user change while waiting keeps the Fork in the background.
        let switchedTab = origin().placementDecision(live: live(activeTerminalWindowID: "@2"))
        #expect(switchedTab == .background)
        #expect(!switchedTab.selectsDetachedWindow)
        #expect(switchedTab.presentationOutcome == .createdInBackground)

        #expect(origin().placementDecision(live: live(activeTerminalWindowID: nil)) == .background)
        #expect(origin(wasSplit: true).placementDecision(live: live(isRightPaneFocused: true, isSplit: true)) == .background)
        #expect(origin(focusedPaneID: "%1").placementDecision(live: live(focusedPaneID: "%2")) == .background)
        #expect(origin(wasSplit: true).placementDecision(live: live(isSplit: false)) == .background)
        #expect(origin(wasSplit: false, opensInSplit: true).placementDecision(live: live(isSplit: true)) == .background)
        #expect(origin(session: "work").placementDecision(live: live(session: "other")) == .background)
        #expect(origin(hostID: nil).placementDecision(live: live(hostID: "remote-a")) == .background)
        #expect(origin(hostID: "remote-a").placementDecision(live: live(hostID: "remote-b")) == .background)
        #expect(origin().placementDecision(live: live(ownsSourceWindow: false)) == .background)
        #expect(origin(sourceOnRight: true, wasSplit: true).placementDecision(
            live: live(isRightPaneFocused: true, isSplit: true, sourceStillOnRight: false)
        ) == .background)
    }

    @Test("Non-split Quick Fork from an existing right pane adds and focuses on the right while preserving splitRatio for local and remote")
    func nonSplitRightPanePlacementPreservesSplitRatioForLocalAndRemote() throws {
        // Local shared terminal layout path
        let baseLocal = SetSharedTerminalLayout(
            sessionName: "work",
            leftWindowId: "@1",
            rightWindowIds: ["@2"],
            selectedRightWindowId: "@2",
            splitRatio: 0.68
        )
        let localRequest = WorkspaceTerminalSelection.splitRequest(
            baseLocal,
            windowID: "@3",
            onRight: true,
            select: true,
            windowIDs: ["@1", "@2", "@3"],
            activeWindowID: "@2"
        )
        #expect(localRequest.leftWindowId == "@1")
        #expect(localRequest.rightWindowIds == ["@2", "@3"])
        #expect(localRequest.selectedRightWindowId == "@3")
        #expect(abs(localRequest.splitRatio - 0.68) < 0.001)

        // Remote shared terminal layout path
        let remoteTabs = RoomFileTabsState()
        let shared = SharedTerminalLayout(
            leftWindowId: "@1",
            rightWindowIds: ["@2"],
            selectedRightWindowId: "@2",
            splitRatio: 0.68,
            revision: 1
        )
        remoteTabs.applySharedTerminalLayout(shared, liveWindowIds: ["@1", "@2", "@3"])
        remoteTabs.placeRemoteTerminal("@3", onRight: true, sessionWindowIDs: ["@1", "@2", "@3"])
        remoteTabs.selectRemoteRightTerminal("@3")
        remoteTabs.showForkOnRight(forkWindowID: "@3")

        #expect(remoteTabs.rightSide.contains(.window("@2")))
        #expect(remoteTabs.rightSide.contains(.window("@3")))
        #expect(remoteTabs.selectedRight == .window("@3"))
        #expect(remoteTabs.isRightPaneFocused)
        #expect(abs(remoteTabs.splitRatio - 0.68) < 0.001)

        let remoteRequest = try #require(remoteTabs.remoteTerminalLayoutRequest(
            sessionName: "work",
            sessionWindowIDs: ["@1", "@2", "@3"],
            visibleWindowIDs: ["@1", "@2", "@3"],
            selectedLeftWindowID: "@1",
            shared: shared
        ))
        #expect(remoteRequest.leftWindowId == "@1")
        #expect(remoteRequest.rightWindowIds == ["@2", "@3"])
        #expect(remoteRequest.selectedRightWindowId == "@3")
        #expect(abs(remoteRequest.splitRatio - 0.68) < 0.001)
    }

    @Test("Detached workspace adoption selects only foreground left tabs and preserves selection for right and background Forks", arguments: [nil, "host"] as [String?])
    func detachedWorkspaceOwnershipAcrossForegroundLeftRightAndBackground(hostID: String?) throws {
        let manager = DetachedTerminalWindows()
        let left = try #require(DetachedTerminalTarget(hostID: hostID, windowID: "@1"))
        let rightSource = try #require(DetachedTerminalTarget(hostID: hostID, windowID: "@2"))
        let rightFork = try #require(DetachedTerminalTarget(hostID: hostID, windowID: "@3"))
        let bgFork = try #require(DetachedTerminalTarget(hostID: hostID, windowID: "@4"))
        let leftFork = try #require(DetachedTerminalTarget(hostID: hostID, windowID: "@5"))
        let otherRoomFork = try #require(DetachedTerminalTarget(hostID: hostID, windowID: "@9"))

        let sessionFor: (DetachedTerminalTarget) -> String? = { target in
            target == otherRoomFork ? "other-room" : "work"
        }

        manager.reserve(left)
        let workspace = try #require(manager.workspace(containing: left))
        try #require(manager.merge(rightSource, into: workspace.id, select: false, session: sessionFor))
        let tabs = workspace.tabs.tabs(hostID: hostID, session: "work")
        tabs.rightSide.insert(.window(rightSource.windowID))
        tabs.selectedRight = .window(rightSource.windowID)
        tabs.splitRatio = 0.72
        tabs.isRightPaneFocused = true

        // 1. Foreground right-pane non-split Fork: adopts without changing left selection or splitRatio.
        let revBeforeRight = workspace.selectionRevision
        #expect(!QuickForkPlacementDecision.foregroundRightTab.selectsDetachedWindow)
        #expect(manager.merge(rightFork, into: workspace.id, select: QuickForkPlacementDecision.foregroundRightTab.selectsDetachedWindow, session: sessionFor))
        tabs.showForkOnRight(forkWindowID: rightFork.windowID)
        #expect(workspace.selection == .window(left.windowID))
        #expect(workspace.selectionRevision == revBeforeRight)
        #expect(tabs.selectedRight == .window(rightFork.windowID))
        #expect(abs(tabs.splitRatio - 0.72) < 0.001)

        // 2. Background Fork in same detached room: adopts member without altering selection or split.
        let revBeforeBg = workspace.selectionRevision
        #expect(!QuickForkPlacementDecision.background.selectsDetachedWindow)
        #expect(manager.merge(bgFork, into: workspace.id, select: QuickForkPlacementDecision.background.selectsDetachedWindow, session: sessionFor))
        #expect(workspace.members.contains(bgFork))
        #expect(workspace.selection == .window(left.windowID))
        #expect(workspace.selectionRevision == revBeforeBg)
        #expect(tabs.selectedRight == .window(rightFork.windowID))

        // 3. Background Fork belonging to a different room is never merged into this detached workspace.
        #expect(!manager.merge(otherRoomFork, into: workspace.id, select: false, session: sessionFor))
        #expect(!workspace.members.contains(otherRoomFork))

        // 4. Foreground left-pane non-split Fork: adopts and updates left selection while preserving splitRatio.
        let revBeforeLeft = workspace.selectionRevision
        #expect(QuickForkPlacementDecision.foregroundLeftTab.selectsDetachedWindow)
        #expect(manager.merge(leftFork, into: workspace.id, select: QuickForkPlacementDecision.foregroundLeftTab.selectsDetachedWindow, session: sessionFor))
        #expect(workspace.selection == .window(leftFork.windowID))
        #expect(workspace.selectionRevision == revBeforeLeft + 1)
        #expect(abs(tabs.splitRatio - 0.72) < 0.001)
    }

    @Test("QuickForkProgressState guards duplicates, maps all outcomes, allows immediate re-trigger, and ignores stale timers")
    func progressStateMachineHandlesDedupOutcomesFailureCancelAndStaleTimerRace() throws {
        let firstID = UUID()
        let first = try #require(QuickForkProgressState.begin(current: nil, sourceTabName: "main", opensInSplit: false, id: firstID))
        #expect(first.isForking)
        #expect(first.title == "Forking main…")
        #expect(first.subtitle == "New Tab")

        // Duplicate press while forking is ignored.
        #expect(QuickForkProgressState.begin(current: first, sourceTabName: "main", opensInSplit: false) == nil)

        // Three distinct outcomes: foreground, background, and notVisibleYet.
        let fgDone = try #require(QuickForkProgressState.finish(current: first, requestID: firstID, outcome: .presentedForeground))
        #expect(fgDone.id == firstID && fgDone.phase == .completed(inBackground: false))
        #expect(fgDone.title == "Forked main" && fgDone.subtitle == "Opened in new tab")

        let bgDone = try #require(QuickForkProgressState.finish(current: first, requestID: firstID, outcome: .createdInBackground))
        #expect(bgDone.id == firstID && bgDone.phase == .completed(inBackground: true))
        #expect(bgDone.subtitle == "Created in background")

        #expect(QuickForkProgressState.finish(current: first, requestID: firstID, outcome: .notVisibleYet) == nil)
        #expect(QuickForkProgressState.fail(current: first, requestID: firstID) == nil)

        // Immediate re-trigger during completion fade-out starts a new request ID.
        let secondID = UUID()
        let second = try #require(QuickForkProgressState.begin(current: fgDone, sourceTabName: "dev", opensInSplit: true, id: secondID))
        #expect(second.id == secondID && second.isForking && second.subtitle == "Split View")

        // Stale timer / completion / failure from firstID cannot disturb secondID.
        #expect(QuickForkProgressState.dismissIfMatching(current: second, requestID: firstID) == second)
        #expect(QuickForkProgressState.finish(current: second, requestID: firstID, outcome: .presentedForeground) == second)
        #expect(QuickForkProgressState.fail(current: second, requestID: firstID) == second)

        let secondDone = try #require(QuickForkProgressState.finish(current: second, requestID: secondID, outcome: .presentedForeground))
        #expect(secondDone.subtitle == "Opened in split")
        #expect(QuickForkProgressState.dismissIfMatching(current: secondDone, requestID: firstID) == secondDone)
        #expect(QuickForkProgressState.dismissIfMatching(current: secondDone, requestID: secondID) == nil)
    }

    @Test("QuickForkActiveWindowGuard suppresses Fork activation (including late .notVisibleYet and partial-failure arrivals) while isolating tmux restarts", arguments: [nil, "remote-a"] as [String?])
    func activeWindowGuardSuppressesForkActivationInBothOrderingsAndPreservesNormalFollow(hostID: String?) {
        var guardState = QuickForkActiveWindowGuard()
        let requestID = UUID()
        let existing: Set<String> = ["@1", "@2"]
        let forkWindowName = "Main-20261228-231500-123"
        let server1 = "1001:1700000000"
        let server2 = "2002:1700009999"
        let sessionA = UUID()
        let sessionB = UUID()

        // 1. Snapshot arrives BEFORE callback while user switched A (@1) -> B (@2):
        //    newly created Fork window @3 (matching expectedWindowName in server1) must NOT hijack B.
        guardState.begin(
            requestID: requestID,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionA,
            expectedWindowName: forkWindowName
        )
        let followForkBeforeCallback = guardState.shouldFollowActive(
            baseFollowsActive: true,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionA,
            previousWindowIDs: existing,
            newActiveWindowID: "@3",
            newActiveWindowName: forkWindowName,
            newActiveWindowPaneIDs: ["%3"]
        )
        #expect(!followForkBeforeCallback)
        let selectedForSwitchedUser = WorkspaceTerminalSelection.leftWindowID(
            current: "@2",
            orderedIDs: ["@1", "@2", "@3"],
            activeID: "@3",
            rightSide: [],
            followsActive: followForkBeforeCallback,
            owns: { _ in true }
        )
        #expect(selectedForSwitchedUser == "@2")

        // 1b. Concurrent unrelated window.create in the SAME room while Quick Fork is still in flight
        //     must NOT be swallowed.
        let followConcurrentNormalWindow = guardState.shouldFollowActive(
            baseFollowsActive: true,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionA,
            previousWindowIDs: existing,
            newActiveWindowID: "@8",
            newActiveWindowName: "terminal 4",
            newActiveWindowPaneIDs: ["%8"]
        )
        #expect(followConcurrentNormalWindow)
        let selectedForConcurrentNormalWindow = WorkspaceTerminalSelection.leftWindowID(
            current: "@2",
            orderedIDs: ["@1", "@2", "@8"],
            activeID: "@8",
            rightSide: [],
            followsActive: followConcurrentNormalWindow,
            owns: { _ in true }
        )
        #expect(selectedForConcurrentNormalWindow == "@8")

        // 2. Snapshot arrives BEFORE callback while user stayed on A (@1) with split ON:
        //    A stays selected so placementDecision still triggers 1:1 split instead of false background.
        let selectedForUninterruptedUser = WorkspaceTerminalSelection.leftWindowID(
            current: "@1",
            orderedIDs: ["@1", "@2", "@3"],
            activeID: "@3",
            rightSide: [],
            followsActive: followForkBeforeCallback,
            owns: { _ in true }
        )
        #expect(selectedForUninterruptedUser == "@1")
        let origin = QuickForkOrigin(
            hostID: hostID, sessionName: "work", sourceWindowID: "@1",
            sourceOnRight: false, wasSplit: false, opensInSplit: true, focusedPaneID: "%1"
        )
        let liveAfterSnapshot = QuickForkLiveState(
            hostID: hostID, sessionName: "work", activeTerminalWindowID: selectedForUninterruptedUser,
            isRightPaneFocused: false, isSplit: false, ownsSourceWindow: true, sourceStillOnRight: false, focusedPaneID: "%1"
        )
        #expect(origin.placementDecision(live: liveAfterSnapshot) == .foregroundSplitBesideSource)

        // 3. Callback arrives BEFORE delayed onChange snapshot: recordCreated + end still suppress @3's arrival tick.
        guardState.recordCreatedPane(hostID: hostID, sessionName: "work", serverID: server1, sessionID: sessionA, paneID: "%3")
        guardState.recordCreated(hostID: hostID, sessionName: "work", serverID: server1, sessionID: sessionA, windowID: "@3")
        guardState.end(requestID: requestID)
        let followOnDelayedArrival = guardState.shouldFollowActive(
            baseFollowsActive: true,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionA,
            previousWindowIDs: existing,
            newActiveWindowID: "@3",
            newActiveWindowName: forkWindowName,
            newActiveWindowPaneIDs: ["%3"]
        )
        #expect(!followOnDelayedArrival)
        let selectedAfterDelayedArrival = WorkspaceTerminalSelection.leftWindowID(
            current: "@2",
            orderedIDs: ["@1", "@2", "@3"],
            activeID: "@3",
            rightSide: [],
            followsActive: followOnDelayedArrival,
            owns: { _ in true }
        )
        #expect(selectedAfterDelayedArrival == "@2")

        // 3b. Timeout (.notVisibleYet): Host returned paneID "%9" before end(requestID:) without resolving windowID.
        //     When the late snapshot finally introduces @9 (even if renamed) in the same tmux server, it must NOT steal
        //     focus from B, yet subsequent switches to @9 (once already in previousWindowIDs) must stay unblocked.
        let timedOutRequest = UUID()
        guardState.begin(
            requestID: timedOutRequest,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionA,
            expectedWindowName: "Main-20261228-231510-000"
        )
        guardState.recordCreatedPane(hostID: hostID, sessionName: "work", serverID: server1, sessionID: sessionA, paneID: "%9")
        guardState.end(requestID: timedOutRequest)

        let followOnLateTimeoutArrival = guardState.shouldFollowActive(
            baseFollowsActive: true,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionA,
            previousWindowIDs: ["@1", "@2", "@3"],
            newActiveWindowID: "@9",
            newActiveWindowName: "renamed-late",
            newActiveWindowPaneIDs: ["%9"]
        )
        #expect(!followOnLateTimeoutArrival)
        let selectedAfterLateTimeoutArrival = WorkspaceTerminalSelection.leftWindowID(
            current: "@2",
            orderedIDs: ["@1", "@2", "@3", "@9"],
            activeID: "@9",
            rightSide: [],
            followsActive: followOnLateTimeoutArrival,
            owns: { _ in true }
        )
        #expect(selectedAfterLateTimeoutArrival == "@2")
        #expect(guardState.shouldFollowActive(
            baseFollowsActive: true,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionA,
            previousWindowIDs: ["@1", "@2", "@3", "@9"],
            newActiveWindowID: "@9",
            newActiveWindowName: "renamed-late",
            newActiveWindowPaneIDs: ["%9"]
        ))

        // 3c. Partial failure / remote command timeout (#1a): tmux created the Fork window, then agent launch
        //     failed or sendCommand timed out before paneID returned. QuickForkProgressState fails (no success banner)
        //     and end(requestID:) clears inFlight, yet a late periodic refresh carrying the expected window name
        //     must still preserve B without blocking subsequent switches or unrelated new windows.
        let failedRequestID = UUID()
        let failedForkName = "Main-20261228-231520-456"
        var failedProgress = QuickForkProgressState.begin(current: nil, sourceTabName: "Main", opensInSplit: false, id: failedRequestID)
        guardState.begin(
            requestID: failedRequestID,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionA,
            expectedWindowName: failedForkName
        )
        // Failure path: no recordCreatedPane / recordCreated called; defer ends request and HUD clears to nil.
        guardState.end(requestID: failedRequestID)
        failedProgress = QuickForkProgressState.fail(current: failedProgress, requestID: failedRequestID)
        #expect(failedProgress == nil)

        let followAfterPartialFailure = guardState.shouldFollowActive(
            baseFollowsActive: true,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionA,
            previousWindowIDs: ["@1", "@2", "@3", "@9"],
            newActiveWindowID: "@12",
            newActiveWindowName: failedForkName,
            newActiveWindowPaneIDs: ["%12"]
        )
        #expect(!followAfterPartialFailure)
        let selectedAfterPartialFailure = WorkspaceTerminalSelection.leftWindowID(
            current: "@2",
            orderedIDs: ["@1", "@2", "@3", "@9", "@12"],
            activeID: "@12",
            rightSide: [],
            followsActive: followAfterPartialFailure,
            owns: { _ in true }
        )
        #expect(selectedAfterPartialFailure == "@2")
        // Once @12 is in previousWindowIDs, switching to it later is not blocked; ordinary new windows are not blocked.
        #expect(guardState.shouldFollowActive(
            baseFollowsActive: true,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionA,
            previousWindowIDs: ["@1", "@2", "@3", "@9", "@12"],
            newActiveWindowID: "@12",
            newActiveWindowName: failedForkName,
            newActiveWindowPaneIDs: ["%12"]
        ))

        // 3d. tmux restart & recreated room isolation (#1b): old Fork records for @3 / %3 in server1 / sessionA
        //     must NOT suppress a normal new window reusing @3 / %3 after tmux restarts (server2) or after
        //     recreating the same-named room (server1, sessionB), while legacy nil-server Hosts stay compatible.
        let followAfterTmuxRestart = guardState.shouldFollowActive(
            baseFollowsActive: true,
            hostID: hostID,
            sessionName: "work",
            serverID: server2,
            sessionID: sessionB,
            previousWindowIDs: ["@1", "@2"],
            newActiveWindowID: "@3",
            newActiveWindowName: "terminal 3",
            newActiveWindowPaneIDs: ["%3"]
        )
        #expect(followAfterTmuxRestart)
        #expect(WorkspaceTerminalSelection.leftWindowID(
            current: "@2",
            orderedIDs: ["@1", "@2", "@3"],
            activeID: "@3",
            rightSide: [],
            followsActive: followAfterTmuxRestart,
            owns: { _ in true }
        ) == "@3")

        let followAfterRecreatedRoom = guardState.shouldFollowActive(
            baseFollowsActive: true,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionB,
            previousWindowIDs: ["@1", "@2"],
            newActiveWindowID: "@3",
            newActiveWindowName: "terminal 3",
            newActiveWindowPaneIDs: ["%3"]
        )
        #expect(followAfterRecreatedRoom)

        // Legacy Host without workspaceIdentity (serverID == nil on both sides) still suppresses its late Fork.
        let legacyRequestID = UUID()
        let legacyForkName = "Main-20261228-231530-789"
        guardState.begin(requestID: legacyRequestID, hostID: hostID, sessionName: "legacy", serverID: nil, sessionID: nil, expectedWindowName: legacyForkName)
        guardState.end(requestID: legacyRequestID)
        #expect(!guardState.shouldFollowActive(
            baseFollowsActive: true,
            hostID: hostID,
            sessionName: "legacy",
            serverID: nil,
            sessionID: nil,
            previousWindowIDs: ["@1"],
            newActiveWindowID: "@2",
            newActiveWindowName: legacyForkName,
            newActiveWindowPaneIDs: ["%2"]
        ))

        // 3e. Two-frame mixed-identity snapshot (#1a): A & B have verified workspaceIdentity in server1/sessionA,
        //     while the newly created Fork window arrives active on Frame 1 with workspaceIdentity == nil, then
        //     receives workspaceIdentity on Frame 2. Covers both in-flight and post-partial-failure arrivals
        //     without breaking tmux-restart / recreated-room isolation.
        let idA = WorkspacePaneIdentity(serverID: server1, sessionID: sessionA, windowID: UUID(), paneID: UUID())
        let idB = WorkspacePaneIdentity(serverID: server1, sessionID: sessionA, windowID: UUID(), paneID: UUID())
        let idFork = WorkspacePaneIdentity(serverID: server1, sessionID: sessionA, windowID: UUID(), paneID: UUID())

        // In-flight mixed-identity two-frame sequence
        let mixedInFlightID = UUID()
        let mixedInFlightName = "Main-20261228-231540-111"
        guardState.begin(
            requestID: mixedInFlightID,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionA,
            expectedWindowName: mixedInFlightName
        )
        let frame1Scope = QuickForkInstanceScope.resolve(
            hostID: hostID,
            sessionName: "work",
            activeIdentities: [],
            roomIdentities: [idA, idB]
        )
        #expect(frame1Scope.serverID == server1 && frame1Scope.sessionID == sessionA)
        let followMixedInFlightFrame1 = guardState.shouldFollowActive(
            baseFollowsActive: true,
            hostID: hostID,
            sessionName: "work",
            serverID: frame1Scope.serverID,
            sessionID: frame1Scope.sessionID,
            previousWindowIDs: ["@1", "@2"],
            newActiveWindowID: "@15",
            newActiveWindowName: mixedInFlightName,
            newActiveWindowPaneIDs: ["%15"]
        )
        #expect(!followMixedInFlightFrame1)
        let selectedFrame1 = WorkspaceTerminalSelection.leftWindowID(
            current: "@2",
            orderedIDs: ["@1", "@2", "@15"],
            activeID: "@15",
            rightSide: [],
            followsActive: followMixedInFlightFrame1,
            owns: { _ in true }
        )
        #expect(selectedFrame1 == "@2")

        // Frame 2: identity arrives for @15; active window did not change (baseFollowsActive == false), stays on B.
        let frame2Scope = QuickForkInstanceScope.resolve(
            hostID: hostID,
            sessionName: "work",
            activeIdentities: [idFork],
            roomIdentities: [idA, idB, idFork]
        )
        #expect(frame2Scope.serverID == server1 && frame2Scope.sessionID == sessionA)
        let selectedFrame2 = WorkspaceTerminalSelection.leftWindowID(
            current: selectedFrame1,
            orderedIDs: ["@1", "@2", "@15"],
            activeID: "@15",
            rightSide: [],
            followsActive: false,
            owns: { _ in true }
        )
        #expect(selectedFrame2 == "@2")
        guardState.end(requestID: mixedInFlightID)

        // Post-partial-failure mixed-identity two-frame sequence
        let mixedFailedID = UUID()
        let mixedFailedName = "Main-20261228-231545-222"
        guardState.begin(
            requestID: mixedFailedID,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionA,
            expectedWindowName: mixedFailedName
        )
        guardState.end(requestID: mixedFailedID)
        let followMixedFailedFrame1 = guardState.shouldFollowActive(
            baseFollowsActive: true,
            hostID: hostID,
            sessionName: "work",
            serverID: frame1Scope.serverID,
            sessionID: frame1Scope.sessionID,
            previousWindowIDs: ["@1", "@2", "@15"],
            newActiveWindowID: "@16",
            newActiveWindowName: mixedFailedName,
            newActiveWindowPaneIDs: ["%16"]
        )
        #expect(!followMixedFailedFrame1)
        #expect(WorkspaceTerminalSelection.leftWindowID(
            current: "@2",
            orderedIDs: ["@1", "@2", "@15", "@16"],
            activeID: "@16",
            rightSide: [],
            followsActive: followMixedFailedFrame1,
            owns: { _ in true }
        ) == "@2")

        // Mixed-identity room fallback after tmux restart (siblings belong to server2/sessionB) still preserves #1b isolation.
        let restartedSibling = WorkspacePaneIdentity(serverID: server2, sessionID: sessionB, windowID: UUID(), paneID: UUID())
        let restartedFrameScope = QuickForkInstanceScope.resolve(
            hostID: hostID,
            sessionName: "work",
            activeIdentities: [],
            roomIdentities: [restartedSibling]
        )
        #expect(restartedFrameScope.serverID == server2 && restartedFrameScope.sessionID == sessionB)
        #expect(guardState.shouldFollowActive(
            baseFollowsActive: true,
            hostID: hostID,
            sessionName: "work",
            serverID: restartedFrameScope.serverID,
            sessionID: restartedFrameScope.sessionID,
            previousWindowIDs: ["@1", "@2"],
            newActiveWindowID: "@3",
            newActiveWindowName: "terminal 3",
            newActiveWindowPaneIDs: ["%3"]
        ))
        // Conflicting/unverified room panes never fabricate an arbitrary serverID.
        let conflictingScope = QuickForkInstanceScope.resolve(
            hostID: hostID,
            sessionName: "work",
            activeIdentities: [],
            roomIdentities: [idA, restartedSibling]
        )
        #expect(conflictingScope.serverID == nil && conflictingScope.sessionID == nil)

        // 4. Preserved paths: normal followsActive still works for existing-window switches,
        //    unrelated rooms, post-Fork non-Fork windows, and later external switches to @3.
        let secondRequest = UUID()
        guardState.begin(
            requestID: secondRequest,
            hostID: hostID,
            sessionName: "work",
            serverID: server1,
            sessionID: sessionA,
            expectedWindowName: "Main-20261228-231600-000"
        )
        #expect(guardState.shouldFollowActive(
            baseFollowsActive: true, hostID: hostID, sessionName: "work", serverID: server1, sessionID: sessionA,
            previousWindowIDs: existing, newActiveWindowID: "@2",
            newActiveWindowName: "B", newActiveWindowPaneIDs: ["%2"]
        ))
        #expect(guardState.shouldFollowActive(
            baseFollowsActive: true, hostID: hostID, sessionName: "other-room", serverID: server1, sessionID: sessionB,
            previousWindowIDs: ["@10"], newActiveWindowID: "@11",
            newActiveWindowName: "Main-20261228-231600-000", newActiveWindowPaneIDs: ["%11"]
        ))
        guardState.end(requestID: secondRequest)
        #expect(guardState.shouldFollowActive(
            baseFollowsActive: true, hostID: hostID, sessionName: "work", serverID: server1, sessionID: sessionA,
            previousWindowIDs: ["@1", "@2", "@3"], newActiveWindowID: "@4",
            newActiveWindowName: "terminal 5", newActiveWindowPaneIDs: ["%4"]
        ))
        #expect(guardState.shouldFollowActive(
            baseFollowsActive: true, hostID: hostID, sessionName: "work", serverID: server1, sessionID: sessionA,
            previousWindowIDs: ["@1", "@2", "@3"], newActiveWindowID: "@3",
            newActiveWindowName: forkWindowName, newActiveWindowPaneIDs: ["%3"]
        ))
    }

    @Test("QuickForkTracking catches round-trip navigation and split changes while ignoring remote in-place terminal clicks")
    func trackingDetectsRoundTripTabSwitchAndSplitReopenWithoutSelfInterrupting() throws {
        func snapshot(
            hostID: String? = nil,
            active: String? = "@1",
            isRightFocused: Bool = false,
            isSplit: Bool = false,
            rightSide: Set<TabDragPayload> = [],
            selectedRight: TabDragPayload? = nil,
            focusedPaneID: String? = "%1",
            detachedRev: Int? = 1,
            navRev: Int = 5
        ) -> QuickForkInteractionSnapshot {
            QuickForkInteractionSnapshot(
                hostID: hostID,
                sessionName: "work",
                activeTerminalWindowID: active,
                isRightPaneFocused: isRightFocused,
                isSplit: isSplit,
                rightSide: rightSide,
                selectedRight: selectedRight,
                focusedPaneID: focusedPaneID,
                detachedSelectionRevision: detachedRev,
                navigationRevision: navRev
            )
        }

        // 1. Round-trip A -> B -> A must stay interrupted even when final state matches origin.
        let originSplitOn = QuickForkOrigin(
            hostID: nil, sessionName: "work", sourceWindowID: "@1",
            sourceOnRight: false, wasSplit: false, opensInSplit: true, focusedPaneID: "%1"
        )
        var roundTrip = QuickForkTracking(requestID: UUID(), origin: originSplitOn, initialSnapshot: snapshot())
        roundTrip.observe(snapshot(active: "@2", detachedRev: 2, navRev: 6))
        roundTrip.observe(snapshot(active: "@1", detachedRev: 3, navRev: 7))
        #expect(roundTrip.didUserInterrupt)
        let finalLiveAtA = QuickForkLiveState(
            hostID: nil, sessionName: "work", activeTerminalWindowID: "@1",
            isRightPaneFocused: false, isSplit: false, ownsSourceWindow: true, sourceStillOnRight: false, focusedPaneID: "%1"
        )
        #expect(originSplitOn.placementDecision(live: finalLiveAtA, didUserInterrupt: roundTrip.didUserInterrupt) == .background)

        // 2. Even a synchronous A -> B -> A within one tick is caught by navigationRevision / markUserInterrupted.
        var syncRoundTrip = QuickForkTracking(requestID: UUID(), origin: originSplitOn, initialSnapshot: snapshot(navRev: 5))
        syncRoundTrip.observe(snapshot(active: "@1", navRev: 7))
        #expect(syncRoundTrip.didUserInterrupt)

        // 3. Closing a split and opening a different split while waiting must stay interrupted.
        let splitOrigin = QuickForkOrigin(
            hostID: nil, sessionName: "work", sourceWindowID: "@1",
            sourceOnRight: false, wasSplit: true, opensInSplit: true, focusedPaneID: "%1"
        )
        let initialSplitSnap = snapshot(isSplit: true, rightSide: [.window("@2")], selectedRight: .window("@2"))
        var splitReopen = QuickForkTracking(requestID: UUID(), origin: splitOrigin, initialSnapshot: initialSplitSnap)
        splitReopen.observe(snapshot(isSplit: false, rightSide: [], selectedRight: nil))
        splitReopen.observe(snapshot(isSplit: true, rightSide: [.window("@9")], selectedRight: .window("@9")))
        #expect(splitReopen.didUserInterrupt)

        // 4. Real WorkbenchSplitFocusView in-place left/right clicks on a remote terminal increment
        //    WorkbenchTabStore's recovery counter WITHOUT changing navigationRevision or flipping
        //    didUserInterrupt, while clicking the OTHER split side flips isRightPaneFocused and interrupts.
        _ = NSApplication.shared
        let focusWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 800, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        focusWindow.isReleasedWhenClosed = false
        let focusView = WorkbenchSplitFocusView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        let tabStore = WorkbenchTabStore()
        let remoteTabs = tabStore.tabs(hostID: "remote-a", session: "work")
        remoteTabs.rightSide = [.window("@2")]
        remoteTabs.selectedRight = .window("@2")
        remoteTabs.splitRatio = 0.5
        remoteTabs.isRightPaneFocused = false
        focusView.tabs = remoteTabs
        focusView.onInteraction = { tabStore.userDidSelectTab(hostID: "remote-a", session: "work") }
        focusWindow.contentView = focusView
        defer {
            focusView.stop()
            focusWindow.close()
        }

        func remoteSnap() -> QuickForkInteractionSnapshot {
            snapshot(
                hostID: "remote-a",
                active: remoteTabs.isRightPaneFocused ? remoteTabs.selectedRight?.windowId : "@1",
                isRightFocused: remoteTabs.isRightPaneFocused,
                isSplit: remoteTabs.isSplit,
                rightSide: remoteTabs.rightSide,
                selectedRight: remoteTabs.selectedRight,
                focusedPaneID: remoteTabs.isRightPaneFocused ? "%2" : "%1",
                navRev: 0
            )
        }
        func dispatchClick(_ type: NSEvent.EventType, x: CGFloat) throws {
            let event = try #require(NSEvent.mouseEvent(
                with: type,
                location: NSPoint(x: x, y: 120),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: focusWindow.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            ))
            focusView.record(event)
        }

        let remoteOrigin = QuickForkOrigin(
            hostID: "remote-a", sessionName: "work", sourceWindowID: "@1",
            sourceOnRight: false, wasSplit: true, opensInSplit: false, focusedPaneID: "%1"
        )
        var remoteInPlace = QuickForkTracking(requestID: UUID(), origin: remoteOrigin, initialSnapshot: remoteSnap())
        let revBefore = tabStore.tabSelectionRevision(hostID: "remote-a", session: "work")
        try dispatchClick(.leftMouseDown, x: 150)
        try dispatchClick(.rightMouseDown, x: 180)
        #expect(tabStore.tabSelectionRevision(hostID: "remote-a", session: "work") == revBefore + 2)
        #expect(!remoteTabs.isRightPaneFocused)
        remoteInPlace.observe(remoteSnap())
        #expect(!remoteInPlace.didUserInterrupt)
        let remoteLive = QuickForkLiveState(
            hostID: "remote-a", sessionName: "work", activeTerminalWindowID: "@1",
            isRightPaneFocused: false, isSplit: true, ownsSourceWindow: true, sourceStillOnRight: false, focusedPaneID: "%1"
        )
        #expect(remoteOrigin.placementDecision(live: remoteLive, didUserInterrupt: remoteInPlace.didUserInterrupt) == .foregroundLeftTab)

        // Clicking the OTHER split side changes isRightPaneFocused and MUST interrupt (even if clicked back left).
        try dispatchClick(.leftMouseDown, x: 650)
        #expect(remoteTabs.isRightPaneFocused)
        remoteInPlace.observe(remoteSnap())
        try dispatchClick(.leftMouseDown, x: 150)
        #expect(!remoteTabs.isRightPaneFocused)
        remoteInPlace.observe(remoteSnap())
        #expect(remoteInPlace.didUserInterrupt)
        #expect(remoteOrigin.placementDecision(live: remoteLive, didUserInterrupt: remoteInPlace.didUserInterrupt) == .background)

        // 5. Temporary app blur (focusedPaneID -> nil -> "%1") without navigation does NOT interrupt.
        var blurOnly = QuickForkTracking(requestID: UUID(), origin: originSplitOn, initialSnapshot: snapshot())
        blurOnly.observe(snapshot(focusedPaneID: nil))
        blurOnly.observe(snapshot(focusedPaneID: "%1"))
        #expect(!blurOnly.didUserInterrupt)
        #expect(originSplitOn.placementDecision(live: finalLiveAtA, didUserInterrupt: blurOnly.didUserInterrupt) == .foregroundSplitBesideSource)
    }

    @Test("Quick Fork ownership check never steals a claimed or explicitly returned-to-main tab and handles failed adoption")
    func ownershipResolutionNeverStealsClaimedTabAndHandlesFailedAdoption() throws {
        let manager = DetachedTerminalWindows()
        let d1Source = try #require(DetachedTerminalTarget(hostID: nil, windowID: "@1"))
        let createdFork = try #require(DetachedTerminalTarget(hostID: nil, windowID: "@3"))
        let draggedBackFork = try #require(DetachedTerminalTarget(hostID: nil, windowID: "@4"))
        let closedDetachedFork = try #require(DetachedTerminalTarget(hostID: nil, windowID: "@5"))
        let unadoptedFork = try #require(DetachedTerminalTarget(hostID: nil, windowID: "@6"))
        let sessionFor: (DetachedTerminalTarget) -> String? = { _ in "work" }

        // D1 owns @1; user drags newly visible @3 into its own detached window D2 before Fork returns.
        let requestID = UUID()
        manager.quickForkWindowGuard.begin(requestID: requestID, hostID: nil, sessionName: "work", expectedWindowName: "Main-20261228-231700-000")
        manager.reserve(d1Source)
        manager.reserve(createdFork)
        let d1 = try #require(manager.workspace(containing: d1Source))
        let d2 = try #require(manager.workspace(containing: createdFork))
        #expect(d1.id != d2.id)

        let origin = QuickForkOrigin(
            hostID: nil, sessionName: "work", sourceWindowID: "@1",
            sourceOnRight: false, wasSplit: false, opensInSplit: false, focusedPaneID: "%1"
        )
        let live = QuickForkLiveState(
            hostID: nil, sessionName: "work", activeTerminalWindowID: "@1",
            isRightPaneFocused: false, isSplit: false, ownsSourceWindow: true, sourceStillOnRight: false, focusedPaneID: "%1"
        )

        // 1. Detached window D1 sees @3 is owned by D2 -> claimedElsewhere; merge with allowStealingFromOtherWorkspace=false refuses to steal or close D2.
        let detachedResolution = origin.resolveOwnership(
            currentWorkspaceID: d1.id,
            createdWindowOwnerID: manager.owner(hostID: nil, windowID: "@3"),
            wasExplicitlyReturnedToMain: manager.quickForkWindowGuard.wasExplicitlyReturnedToMain(
                requestID: requestID, hostID: nil, windowID: "@3"
            ),
            live: live
        )
        #expect(detachedResolution == .claimedElsewhere)
        #expect(!manager.merge(createdFork, into: d1.id, select: false, allowStealingFromOtherWorkspace: false, session: sessionFor))
        #expect(manager.workspaces[d2.id] != nil)
        #expect(manager.owner(hostID: nil, windowID: "@3") == d2.id)
        #expect(!d1.members.contains(createdFork))

        // 2. Main window (currentWorkspaceID == nil) also sees @3 is owned by D2 -> claimedElsewhere.
        let mainResolution = origin.resolveOwnership(
            currentWorkspaceID: nil,
            createdWindowOwnerID: manager.owner(hostID: nil, windowID: "@3"),
            live: live
        )
        #expect(mainResolution == .claimedElsewhere)

        // 3. User returns @3 from D2 to Main Window via Return to Main Window:
        //    owner() becomes nil, yet D1 must NOT reclaim @3 (returns .claimedElsewhere).
        manager.returnToMain(createdFork)
        #expect(manager.owner(hostID: nil, windowID: "@3") == nil)
        #expect(manager.quickForkWindowGuard.wasExplicitlyReturnedToMain(requestID: requestID, hostID: nil, windowID: "@3"))
        let returnedResolution = origin.resolveOwnership(
            currentWorkspaceID: d1.id,
            createdWindowOwnerID: manager.owner(hostID: nil, windowID: "@3"),
            wasExplicitlyReturnedToMain: manager.quickForkWindowGuard.wasExplicitlyReturnedToMain(
                requestID: requestID, hostID: nil, windowID: "@3"
            ),
            live: live,
            didUserInterrupt: true
        )
        #expect(returnedResolution == .claimedElsewhere)
        #expect(!d1.members.contains(createdFork))

        // 3b. User drags @4 from another detached window back to Main via transfer(..., to: nil) / returnToMain(_ drag:):
        //     D1 also refuses to reclaim @4.
        manager.reserve(draggedBackFork)
        let d3 = try #require(manager.workspace(containing: draggedBackFork))
        let dragBack = WorkbenchTabDrag(workspaceID: d3.id, hostID: nil, sessionName: "work", tab: .window("@4"))
        #expect(manager.transfer(dragBack, to: nil, session: sessionFor))
        #expect(manager.owner(hostID: nil, windowID: "@4") == nil)
        #expect(manager.quickForkWindowGuard.wasExplicitlyReturnedToMain(requestID: requestID, hostID: nil, windowID: "@4"))
        let draggedBackResolution = origin.resolveOwnership(
            currentWorkspaceID: d1.id,
            createdWindowOwnerID: manager.owner(hostID: nil, windowID: "@4"),
            wasExplicitlyReturnedToMain: manager.quickForkWindowGuard.wasExplicitlyReturnedToMain(
                requestID: requestID, hostID: nil, windowID: "@4"
            ),
            live: live
        )
        #expect(draggedBackResolution == .claimedElsewhere)

        // 3c. User closes detached window D4 containing @5 (returning @5 to Main):
        //     D1 also refuses to reclaim @5.
        manager.reserve(closedDetachedFork)
        let d4 = try #require(manager.workspace(containing: closedDetachedFork))
        let d4Window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        d4Window.isReleasedWhenClosed = false
        manager.attach(d4Window, toWorkspace: d4.id)
        manager.didClose(closedDetachedFork, window: d4Window)
        #expect(manager.owner(hostID: nil, windowID: "@5") == nil)
        #expect(manager.quickForkWindowGuard.wasExplicitlyReturnedToMain(requestID: requestID, hostID: nil, windowID: "@5"))
        let closedDetachedResolution = origin.resolveOwnership(
            currentWorkspaceID: d1.id,
            createdWindowOwnerID: manager.owner(hostID: nil, windowID: "@5"),
            wasExplicitlyReturnedToMain: manager.quickForkWindowGuard.wasExplicitlyReturnedToMain(
                requestID: requestID, hostID: nil, windowID: "@5"
            ),
            live: live
        )
        #expect(closedDetachedResolution == .claimedElsewhere)

        // 3d. Preserved adoption path: unadopted new Fork @6 never moved to main is still adopted into D1,
        //     and ending requestID clears request-scoped return markers.
        #expect(!manager.quickForkWindowGuard.wasExplicitlyReturnedToMain(requestID: requestID, hostID: nil, windowID: unadoptedFork.windowID))
        let unadoptedResolution = origin.resolveOwnership(
            currentWorkspaceID: d1.id,
            createdWindowOwnerID: manager.owner(hostID: nil, windowID: unadoptedFork.windowID),
            wasExplicitlyReturnedToMain: manager.quickForkWindowGuard.wasExplicitlyReturnedToMain(
                requestID: requestID, hostID: nil, windowID: unadoptedFork.windowID
            ),
            live: live
        )
        #expect(unadoptedResolution == .proceed(decision: .foregroundLeftTab, needsAdoption: true))
        manager.quickForkWindowGuard.end(requestID: requestID)
        #expect(!manager.quickForkWindowGuard.wasExplicitlyReturnedToMain(requestID: requestID, hostID: nil, windowID: "@3"))

        // 4. Closed workspace fails adoption cleanly (returns false instead of presenting foreground).
        #expect(!manager.merge(createdFork, into: UUID(), select: true, allowStealingFromOtherWorkspace: false, session: sessionFor))

        // 5. Preserved drag-transfer path: default merge (allowStealingFromOtherWorkspace: true) still transfers @3 into D1.
        manager.reserve(createdFork)
        #expect(manager.merge(createdFork, into: d1.id, select: false, session: sessionFor))
        #expect(manager.owner(hostID: nil, windowID: "@3") == d1.id)
    }

    @Test("QuickForkProgressOverlay renders forking/completed HUD, passes real overlapping hitTest through, cancels stale timer, and auto-dismisses")
    func quickForkProgressOverlayRendersPhasesAutoDismissesAndIgnoresStaleTimer() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        let model = QuickForkOverlayHostModel()
        let host = NSHostingView(rootView: QuickForkOverlayTestContainer(model: model, dismissDelay: .milliseconds(250)))
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 640, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        func settle() async throws {
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
        }

        try await settle()
        #expect(findAXNode(identifier: "quick-fork-progress-hud", in: host) == nil)
        let probeView = try #require(model.probeView)

        // 1. Forking HUD renders immediately with phase label, non-zero frame, and passes overlapping hitTest straight to the underneath view.
        let first = try #require(QuickForkProgressState.begin(current: model.progress, sourceTabName: "Main", opensInSplit: false))
        model.progress = first
        try await settle()
        let forkingNode = try #require(findAXNode(identifier: "quick-fork-progress-hud", in: host))
        let forkingLabel = (forkingNode.value(forKey: "accessibilityLabel") as? String) ?? ""
        #expect(forkingLabel.contains("Forking Main…"))
        #expect(forkingLabel.contains("New Tab"))
        let frameValue = forkingNode.value(forKey: "accessibilityFrame") as? NSValue
        let hudScreenFrame = try #require(frameValue?.rectValue)
        #expect(hudScreenFrame.width >= 180 && hudScreenFrame.height >= 36)

        let hudWindowRect = window.convertFromScreen(hudScreenFrame)
        let hudInHost = host.convert(hudWindowRect, from: nil)
        let probeInHost = host.convert(probeView.bounds, from: probeView)
        let overlapPoint = CGPoint(x: hudInHost.midX, y: hudInHost.midY)
        #expect(probeInHost.intersects(hudInHost))
        #expect(probeInHost.contains(overlapPoint))
        #expect(host.hitTest(overlapPoint) === probeView)

        // 2. Background completion shows "Created in background"; re-triggering before 250ms cancels the old timer.
        model.progress = QuickForkProgressState.finish(current: model.progress, requestID: first.id, outcome: .createdInBackground)
        try await settle()
        let bgNode = try #require(findAXNode(identifier: "quick-fork-progress-hud", in: host))
        let bgLabel = (bgNode.value(forKey: "accessibilityLabel") as? String) ?? ""
        #expect(bgLabel.contains("Forked Main"))
        #expect(bgLabel.contains("Created in background"))

        let second = try #require(QuickForkProgressState.begin(current: model.progress, sourceTabName: "API", opensInSplit: true))
        model.progress = second
        try await Task.sleep(for: .milliseconds(320))
        host.layoutSubtreeIfNeeded()
        #expect(model.progress?.id == second.id)
        #expect(model.progress?.isForking == true)
        let secondNode = try #require(findAXNode(identifier: "quick-fork-progress-hud", in: host))
        let secondLabel = (secondNode.value(forKey: "accessibilityLabel") as? String) ?? ""
        #expect(secondLabel.contains("Forking API…"))
        #expect(secondLabel.contains("Split View"))

        // 3. Completing second Fork auto-dismisses after dismissDelay and removes HUD.
        model.progress = QuickForkProgressState.finish(current: model.progress, requestID: second.id, outcome: .presentedForeground)
        try await Task.sleep(for: .milliseconds(400))
        host.layoutSubtreeIfNeeded()
        #expect(model.progress == nil)
        #expect(findAXNode(identifier: "quick-fork-progress-hud", in: host) == nil)
    }

    private func findAXNode(identifier: String, in root: Any) -> NSObject? {
        var queue: [Any] = [root]
        var visited: Set<ObjectIdentifier> = []
        while !queue.isEmpty {
            let current = queue.removeFirst()
            guard let object = current as? NSObject else { continue }
            guard visited.insert(ObjectIdentifier(object)).inserted else { continue }
            let idSelector = NSSelectorFromString("accessibilityIdentifier")
            if object.responds(to: idSelector), let id = object.value(forKey: "accessibilityIdentifier") as? String, id == identifier {
                return object
            }
            let childrenSelector = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: childrenSelector), let children = object.value(forKey: "accessibilityChildren") as? [Any] {
                queue.append(contentsOf: children)
            }
            if let view = object as? NSView {
                queue.append(contentsOf: view.subviews)
            }
        }
        return nil
    }
}

@Observable
@MainActor
private final class QuickForkOverlayHostModel {
    var progress: QuickForkProgressState?
    @ObservationIgnored weak var probeView: NSView?
}

private final class QuickForkHitProbeView: NSView { }

private struct QuickForkHitProbeRepresentable: NSViewRepresentable {
    let onMake: @MainActor (NSView) -> Void

    func makeNSView(context: Context) -> QuickForkHitProbeView {
        let view = QuickForkHitProbeView()
        onMake(view)
        return view
    }

    func updateNSView(_ nsView: QuickForkHitProbeView, context: Context) {
        onMake(nsView)
    }
}

@MainActor
private struct QuickForkOverlayTestContainer: View {
    @Bindable var model: QuickForkOverlayHostModel
    let dismissDelay: Duration

    var body: some View {
        QuickForkHitProbeRepresentable { view in
            model.probeView = view
        }
        .frame(width: 640, height: 320)
        .overlay(alignment: .top) {
            QuickForkProgressOverlay(progress: $model.progress, dismissDelay: dismissDelay)
        }
    }
}
