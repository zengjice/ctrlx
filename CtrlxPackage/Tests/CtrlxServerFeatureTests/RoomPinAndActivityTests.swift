import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerFeature
@testable import CtrlxServerRuntime
@testable import CtrlxServerWorkflows

@Suite("Host room pinning, user interaction recency and sidebar settings")
struct RoomPinAndActivityTests {
    @MainActor
    @Test("PaneInfo parses @ctrlx-pinned and TmuxService omits noisy tmux activity columns")
    func paneInfoPinAndNoTmuxActivityPolling() throws {
        let sep = String(PaneInfo.fieldSeparator)
        let sessionID = UUID()
        let windowID = UUID()
        let paneID = UUID()

        func line(pinned: String, trailing: [String] = []) -> String {
            var fields = [
                "%1", "dev", "0", "0", "zsh", "/tmp", "120", "40", "1",
                "shell", "", "main", "1", "", "", "", "@0", "100:200",
                sessionID.uuidString, windowID.uuidString, paneID.uuidString, "$0", "",
                pinned, "", "", "",
            ]
            fields.append(contentsOf: trailing)
            return fields.joined(separator: sep)
        }

        let pinned = try #require(PaneInfo(fromTmuxOutput: line(pinned: "1")))
        let pinnedWithTrailing = try #require(PaneInfo(fromTmuxOutput: line(pinned: "1", trailing: ["1760000025", "1760000105"])))
        let unpinned = try #require(PaneInfo(fromTmuxOutput: line(pinned: "")))

        #expect(pinned.isPinned)
        #expect(pinnedWithTrailing.isPinned)
        #expect(!unpinned.isPinned)
        #expect(pinned == pinnedWithTrailing)
        #expect(pinned != unpinned)

        // Plan A: TmuxService must NOT poll noisy tmux session_activity / window_activity.
        #expect(!TmuxService.paneListFormat.contains("#{session_activity}"))
        #expect(!TmuxService.paneListFormat.contains("#{window_activity}"))
        #expect(TmuxService.paneListFormat.contains("#{@ctrlx-pinned}"))

        // Legacy 23-field tmux output without trailing pin still parses cleanly.
        let legacyLine = [
            "%1", "dev", "0", "0", "zsh", "/tmp", "120", "40", "1",
            "shell", "", "main", "1", "", "", "", "@0", "100:200",
            sessionID.uuidString, windowID.uuidString, paneID.uuidString, "$0", "",
        ].joined(separator: sep)
        let legacy = try #require(PaneInfo(fromTmuxOutput: legacyLine))
        #expect(!legacy.isPinned)
    }

    @MainActor
    @Test("MirrorWindowManager tracks 1s user interaction recency, coalesces same-room typing, and wakes immediately on room switch")
    func userInteractionRecencyAndBroadcastThrottling() {
        let manager = withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let settings = AppSettings()
            let tmux = TmuxService()
            return MirrorWindowManager(
                settings: settings,
                tmuxService: tmux,
                paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                editorSessionManager: EditorSessionManager()
            )
        }

        let base = Date(timeIntervalSince1970: 1_760_000_000)
        var currentTime = base
        manager.activityNow = { currentTime }
        // Hold scheduled timer sleeps indefinitely so this test verifies explicit tick semantics.
        manager.activitySleep = { _ in
            try await Task.sleep(for: .seconds(3_600))
        }

        let callieIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let ctrlxIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let orbieIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let calliePane = PaneInfo(
            paneId: "%1", target: "callie:0.0", sessionName: "callie",
            windowIndex: 0, paneIndex: 0, command: "agy", currentPath: "/tmp/callie",
            width: 80, height: 24, isActive: true, isWindowActive: true,
            workspaceIdentity: callieIdentity
        )
        let ctrlxPane = PaneInfo(
            paneId: "%2", target: "ctrlx:0.0", sessionName: "ctrlx",
            windowIndex: 0, paneIndex: 0, command: "zsh", currentPath: "/tmp/ctrlx",
            width: 80, height: 24, isActive: true, isWindowActive: true,
            workspaceIdentity: ctrlxIdentity
        )
        let orbiePane = PaneInfo(
            paneId: "%3", target: "Orbie:0.0", sessionName: "Orbie",
            windowIndex: 0, paneIndex: 0, command: "bash", currentPath: "/tmp",
            width: 80, height: 24, isActive: true, isWindowActive: true,
            workspaceIdentity: orbieIdentity, orbieHostID: UUID()
        )
        manager.updatePaneStates(from: [calliePane, ctrlxPane, orbiePane])
        manager.recordSessionStateBroadcast(at: base)

        var wakeups = 0
        manager.onSessionActivityWakeup = {
            wakeups += 1
            manager.recordSessionStateBroadcast(at: currentTime)
        }

        // Orbie system room interactions are ignored and never trigger wakeups.
        currentTime = base.addingTimeInterval(10)
        #expect(!manager.recordUserInteraction(paneID: "%3", at: currentTime))
        #expect(manager.paneStates["%3"]?.lastUserInteractionAt == nil)
        #expect(wakeups == 0)

        // Interact with `callie` at T+10s -> recorded & wakes Viewers immediately (elapsed >= 5s).
        #expect(manager.recordUserInteraction(paneID: "%1", at: currentTime))
        #expect(manager.paneStates["%1"]?.lastUserInteractionAt == base.addingTimeInterval(10))
        #expect(wakeups == 1)

        // Rapid typing inside `callie` at T+12s and T+14s (within 10s same-room cooldown) is coalesced.
        currentTime = base.addingTimeInterval(12)
        #expect(!manager.recordUserInteraction(paneID: "%1", at: currentTime))
        currentTime = base.addingTimeInterval(14)
        #expect(!manager.recordUserInteraction(paneID: "%1", at: currentTime))
        #expect(manager.paneStates["%1"]?.lastUserInteractionAt == base.addingTimeInterval(10))
        #expect(wakeups == 1)

        // Switching to `ctrlx` at T+15s (only 5s later, same minute!) immediately records T+15s
        // and wakes Viewers -> `ctrlx` (T+15s) strictly outranks `callie` (T+10s).
        currentTime = base.addingTimeInterval(15)
        #expect(manager.recordUserInteraction(paneID: "%2", at: currentTime))
        #expect(manager.paneStates["%2"]?.lastUserInteractionAt == base.addingTimeInterval(15))
        #expect(wakeups == 2)

        // Continued typing in `ctrlx` every 15s updates local state after the 10s cooldown
        // without triggering extra broadcasts until the 60s deferred interval elapses.
        for offset in [30.0, 45.0, 60.0] {
            currentTime = base.addingTimeInterval(offset)
            #expect(manager.recordUserInteraction(paneID: "%2", at: currentTime))
            #expect(manager.paneStates["%2"]?.lastUserInteractionAt == base.addingTimeInterval(offset))
            #expect(wakeups == 2)
        }

        // At T+75s (60s after last broadcast at T+15s), one deferred broadcast fires.
        currentTime = base.addingTimeInterval(75)
        #expect(manager.recordUserInteraction(paneID: "%2", at: currentTime))
        #expect(wakeups == 3)

        // A normal SessionStateMessage broadcast resets the deferred timer.
        currentTime = base.addingTimeInterval(90)
        #expect(manager.recordUserInteraction(paneID: "%2", at: currentTime))
        currentTime = base.addingTimeInterval(100)
        manager.recordSessionStateBroadcast(at: currentTime)
        currentTime = base.addingTimeInterval(140)
        #expect(manager.recordUserInteraction(paneID: "%2", at: currentTime))
        #expect(wakeups == 3)
    }

    @MainActor
    @Test("Throttled room-switch wakeup schedules a coalesced delayed broadcast and ignores stale broadcast revisions")
    func throttledColdWakeupCoalescesDelayedBroadcast() async throws {
        final class ControlledSleep: @unchecked Sendable {
            private let lock = NSLock()
            private var nextID = 0
            private var continuations: [Int: CheckedContinuation<Void, Error>] = [:]
            private var cancelledIDs: Set<Int> = []
            private(set) var durations: [Duration] = []

            func sleep(_ duration: Duration) async throws {
                let id = lock.withLock { () -> Int in
                    durations.append(duration)
                    nextID += 1
                    return nextID
                }
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        let shouldCancel = lock.withLock { () -> Bool in
                            if Task.isCancelled || cancelledIDs.remove(id) != nil {
                                return true
                            }
                            continuations[id] = continuation
                            return false
                        }
                        if shouldCancel {
                            continuation.resume(throwing: CancellationError())
                        }
                    }
                } onCancel: {
                    let pending = self.lock.withLock { () -> CheckedContinuation<Void, Error>? in
                        if let existing = self.continuations.removeValue(forKey: id) {
                            return existing
                        }
                        self.cancelledIDs.insert(id)
                        return nil
                    }
                    pending?.resume(throwing: CancellationError())
                }
            }

            func resumeLatest() {
                let pending = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    guard let key = continuations.keys.max() else { return nil }
                    return continuations.removeValue(forKey: key)
                }
                pending?.resume()
            }

            func cancelAll() {
                let all = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
                    let values = Array(continuations.values)
                    continuations.removeAll()
                    return values
                }
                for continuation in all {
                    continuation.resume(throwing: CancellationError())
                }
            }
        }

        let manager = withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let settings = AppSettings()
            let tmux = TmuxService()
            return MirrorWindowManager(
                settings: settings,
                tmuxService: tmux,
                paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                editorSessionManager: EditorSessionManager()
            )
        }

        let base = Date(timeIntervalSince1970: 1_760_000_040)
        var currentTime = base
        let controller = ControlledSleep()
        defer { controller.cancelAll() }

        manager.activityNow = { currentTime }
        manager.activitySleep = { duration in
            try await controller.sleep(duration)
        }

        let pane = PaneInfo(
            paneId: "%1", target: "bg:0.0", sessionName: "bg",
            windowIndex: 0, paneIndex: 0, command: "zsh", currentPath: "/tmp",
            width: 80, height: 24, isActive: true, isWindowActive: true
        )
        manager.updatePaneStates(from: [pane])
        manager.recordSessionStateBroadcast(at: base)
        let preWakeupRevision = manager.sessionActivityRevision

        var wakeups = 0
        manager.onSessionActivityWakeup = {
            wakeups += 1
            manager.recordSessionStateBroadcast(at: currentTime)
        }

        // Interaction arrives at t = +2s (inside 5s immediate throttle window): must NOT fire immediately,
        // and must schedule a coalesced sleep for the remaining 3s.
        currentTime = base.addingTimeInterval(2)
        #expect(manager.recordUserInteraction(paneID: "%1", at: currentTime))
        #expect(wakeups == 0)
        #expect(manager.sessionActivityRevision > preWakeupRevision)

        // Wait for the scheduled Task to enter activitySleep.
        for _ in 0..<100 where controller.durations.count < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(controller.durations.count == 1)
        #expect(controller.durations[0] == .seconds(3))

        // An in-flight all-viewer broadcast that captured the older revision must NOT clear the pending wakeup.
        currentTime = base.addingTimeInterval(3)
        manager.recordSessionStateBroadcast(coveringRevision: preWakeupRevision, at: currentTime)
        for _ in 0..<100 where controller.durations.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(wakeups == 0)
        // Re-evaluated deadline from t = +3s is +5s (t = +8s).
        try #require(controller.durations.count == 2)
        #expect(controller.durations[1] == .seconds(5))

        // Advance clock to t = +8s and release the active timer continuation -> fires exactly once!
        currentTime = base.addingTimeInterval(8)
        controller.resumeLatest()
        for _ in 0..<100 where wakeups < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(wakeups == 1)
    }

    @MainActor
    @Test("Resource-only room pinning works via CLI and remote API and survives recreating its first terminal")
    func resourceOnlyPinningSurvivesTerminalRecreation() async throws {
        guard let tmuxPath = TmuxBinaryLocator.liveValue.find() else {
            return
        }
        // Keep the Unix socket path short to stay well under macOS's 104-byte sun_path limit.
        let tempDir = URL(fileURLWithPath: "/tmp/cx-pin-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let socketPath = tempDir.appendingPathComponent("tmux.sock").path
        defer {
            let kill = Process()
            kill.executableURL = URL(fileURLWithPath: tmuxPath)
            kill.arguments = ["-S", socketPath, "kill-server"]
            try? kill.run()
            kill.waitUntilExit()
            try? FileManager.default.removeItem(at: tempDir)
        }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .liveValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = tmuxPath
            settings.tmuxSocket = socketPath
            let coordinator = AppCoordinator(settings: settings)

            // 1. Create a real tmux room, capture its stable ResourceRoom ID, and attach a File tab so it
            // survives as a resource-only room when its tmux session closes.
            let created = try await coordinator.tmuxService.createSession(
                baseName: "pin-res",
                width: 120,
                height: 40,
                workingDirectory: tempDir.path
            )
            let initialPanes = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: initialPanes)
            coordinator.updateResourceRooms(initialPanes)
            let roomID = try #require(initialPanes.first(where: { $0.sessionName == created.sessionName })?.workspaceIdentity?.sessionID)
            let session = try coordinator.resourceRooms.resolve(roomID)
            _ = try coordinator.hostFileTabs.open(session: session, directory: tempDir.path)
            coordinator.refreshResourceRooms()

            // Close the tmux session so "pin-res" becomes a pure resource-only room.
            try await coordinator.tmuxService.killSession(created.sessionName)
            let emptyPanes = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: emptyPanes)
            coordinator.updateResourceRooms(emptyPanes)
            #expect(emptyPanes.isEmpty)
            #expect(try coordinator.resourceRooms.resolve(roomID).isPinned == nil)

            // 2. CLI set-pinned (#4) must work on the resource-only room.
            try await coordinator.setCLISessionPinned(true, sessionId: created.sessionName, paneId: nil)
            #expect(try coordinator.resourceRooms.resolve(roomID).isPinned == true)
            #expect(coordinator.tmuxService.resourceRooms.first(where: { $0.id == roomID })?.isPinned == true)

            // 3. Remote setRoomPinned with matching resourceSessionID (#3) toggles cleanly, while
            // mismatched name or unknown ID is rejected.
            try await coordinator.setRoomPinned(false, for: created.sessionName, resourceSessionID: roomID)
            #expect(try coordinator.resourceRooms.resolve(roomID).isPinned == nil)
            try await coordinator.setRoomPinned(true, for: created.sessionName, resourceSessionID: roomID)
            #expect(try coordinator.resourceRooms.resolve(roomID).isPinned == true)

            await #expect(throws: Error.self) {
                try await coordinator.setRoomPinned(false, for: "wrong-name", resourceSessionID: roomID)
            }
            await #expect(throws: Error.self) {
                try await coordinator.setRoomPinned(false, for: created.sessionName, resourceSessionID: UUID())
            }
            #expect(try coordinator.resourceRooms.resolve(roomID).isPinned == true)

            // 4. Re-adding a terminal to the pinned resource-only room (#5) must inherit @ctrlx-pinned
            // atomically so the first refreshPanes() + updateResourceRooms() retains isPinned == true.
            _ = try await coordinator.tmuxService.newWindow(
                sessionName: created.sessionName,
                workingDirectory: tempDir.path,
                resourceSessionID: roomID
            )
            let recreatedPanes = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: recreatedPanes)
            coordinator.updateResourceRooms(recreatedPanes)
            let recreatedPane = try #require(recreatedPanes.first(where: { $0.sessionName == created.sessionName }))
            #expect(recreatedPane.workspaceIdentity?.sessionID == roomID)
            #expect(recreatedPane.isPinned == true)
            #expect(try coordinator.resourceRooms.resolve(roomID).isPinned == true)

            // 5. Unpinned control: unpin via CLI, close terminal, recreate terminal -> must remain unpinned.
            try await coordinator.setCLISessionPinned(false, sessionId: created.sessionName, paneId: nil)
            try await coordinator.tmuxService.killSession(created.sessionName)
            let clearedPanes = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: clearedPanes)
            coordinator.updateResourceRooms(clearedPanes)
            #expect(try coordinator.resourceRooms.resolve(roomID).isPinned == nil)

            _ = try await coordinator.tmuxService.newWindow(
                sessionName: created.sessionName,
                workingDirectory: tempDir.path,
                resourceSessionID: roomID
            )
            let unpinnedPanes = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: unpinnedPanes)
            coordinator.updateResourceRooms(unpinnedPanes)
            let unpinnedPane = try #require(unpinnedPanes.first(where: { $0.sessionName == created.sessionName }))
            #expect(unpinnedPane.isPinned == false)
            #expect(try coordinator.resourceRooms.resolve(roomID).isPinned == nil)
        }
    }

    @MainActor
    @Test("HostResourceRoomStore tracks pin state for both live tmux rooms and resource-only rooms")
    func resourceRoomStorePinning() {
        let store = HostResourceRoomStore()
        let roomID = UUID()
        let identity = WorkspacePaneIdentity(serverID: "srv", sessionID: roomID, windowID: UUID(), paneID: UUID())
        let pinnedPane = PaneInfo(
            paneId: "%1", target: "docs:0.0", sessionName: "docs",
            windowIndex: 0, paneIndex: 0, command: "zsh", currentPath: "/tmp",
            width: 80, height: 24, isActive: true, isWindowActive: true,
            isPinned: true, workspaceIdentity: identity
        )
        store.update([pinnedPane])
        #expect(store.sessions.first?.isPinned == true)

        // Retain as resource-only after tmux panes close and toggle pin directly.
        store.retainResources(in: [roomID])
        store.update([])
        #expect(store.sessions.first?.isPinned == true)
        #expect(store.setPinned(false, for: "docs"))
        #expect(store.sessions.first?.isPinned == nil)
        #expect(store.setPinned(true, for: "docs"))
        #expect(store.sessions.first?.isPinned == true)
    }

    @Test("WorkspaceTmuxRecovery captures and restores @ctrlx-pinned across restarts")
    func workspaceRecoveryPreservesPinnedOption() async throws {
        let sessionID = UUID()
        let windowID = UUID()
        let paneID = UUID()
        let layout = #"{"V":2,"L":{"t":"p","w":120,"h":40,"x":0,"y":0,"a":true,"i":1,"I":"%0"}}"#
        let capturedLine = [
            "123:456", "$0", "pinned-work", sessionID.uuidString, "", "", "",
            "@0", "0", "main", "1", layout, windowID.uuidString,
            "%0", "/tmp", "1", paneID.uuidString, "", "", "", "0", "", "", "", "1",
        ].joined(separator: "\u{1f}")

        let captureRecovery = WorkspaceTmuxRecovery(run: { _ in
            ProcessResult(exitCode: 0, stdout: Data((capturedLine + "\n").utf8), stderr: Data())
        }, shell: { ("exec /bin/sh", []) }, system: .liveValue)

        let state = try await captureRecovery.capture()
        let session = try #require(state.sessions.first)
        #expect(session.pinned == true)

        // Round-trip through JSON snapshot encoding.
        let decoded = try JSONDecoder().decode(WorkspaceRecoverySession.self, from: JSONEncoder().encode(session))
        #expect(decoded.pinned == true)
    }

    @MainActor
    @Test("AppSettings persists macOS sidebar grouping, collapsed hosts, and visit history")
    func macOSSidebarGroupingSettings() {
        let prefs = PreferencesService.inMemory()
        withDependencies {
            $0[PreferencesService.self] = prefs
        } operation: {
            let settings = AppSettings()
            #expect(settings.effectiveSidebarGroupingMode == .byHost)

            // Local-only users can explicitly opt into Activity First and keep it across reloads.
            settings.sidebarGroupingMode = .activityFirst
            #expect(settings.effectiveSidebarGroupingMode == .activityFirst)
            let localReloaded = AppSettings()
            #expect(localReloaded.sidebarGroupingMode == .activityFirst)
            #expect(localReloaded.effectiveSidebarGroupingMode == .activityFirst)
            settings.sidebarGroupingMode = nil
            #expect(settings.effectiveSidebarGroupingMode == .byHost)

            let remote = PairedHost(
                id: "host-1", hostName: "Mac Studio", username: "dev",
                partnerPublicKey: "", partnerPublicKeyId: ""
            )
            settings.addHostPairing(remote)
            #expect(settings.effectiveSidebarGroupingMode == .activityFirst)

            settings.sidebarGroupingMode = .byHost
            settings.toggleSidebarHostExpanded("host-1")
            settings.isRecentRoomsSectionCollapsed = true
            let visit = Date(timeIntervalSince1970: 1_760_000_120)
            settings.recordRoomVisit(host: .remote(hostID: "host-1"), sessionName: "api", at: visit)
            settings.replaceRemoteRoomName("api", with: "api-v2", for: "host-1")

            let reloaded = AppSettings()
            #expect(reloaded.sidebarGroupingMode == .byHost)
            #expect(!reloaded.isSidebarHostExpanded("host-1"))
            #expect(reloaded.isRecentRoomsSectionCollapsed)
            #expect(reloaded.lastVisitedRoom(host: .remote(hostID: "host-1"), sessionName: "api-v2") == visit)

            reloaded.removeHostPairing(id: "host-1")
            #expect(reloaded.isSidebarHostExpanded("host-1"))
            #expect(reloaded.lastVisitedRoom(host: .remote(hostID: "host-1"), sessionName: "api-v2") == nil)
        }
    }

    @MainActor
    @Test("AppSettings recentRoomsRetention defaults to 30m, persists all 8 presets, falls back on invalid values, and Off preserves history and collapse preference")
    func recentRoomsRetentionPersistenceFallbackAndOffPreservation() {
        let preferences = PreferencesService.inMemory()
        withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            let settings = AppSettings()
            #expect(settings.recentRoomsRetention == .minutes30)

            let now = Date(timeIntervalSince1970: 1_760_000_000)
            let visitAt = now.addingTimeInterval(-45 * 60)
            settings.recordRoomVisit(host: .local, sessionName: "work", at: visitAt)
            settings.isRecentRoomsSectionCollapsed = true

            for preset in RecentRoomsRetention.allCases {
                settings.recentRoomsRetention = preset
                let reloaded = AppSettings()
                #expect(reloaded.recentRoomsRetention == preset)
            }

            // Turning Off preserves visit history and collapsed preference; re-enabling restores the room.
            settings.recentRoomsRetention = .off
            let afterOff = AppSettings()
            #expect(afterOff.recentRoomsRetention == .off)
            #expect(afterOff.isRecentRoomsSectionCollapsed)
            #expect(afterOff.lastVisitedRoom(host: .local, sessionName: "work") == visitAt)

            let input = CrossHostRoomInput(
                key: CrossHostRoomKey(host: .local, sessionName: "work"),
                hostDisplayName: "This Mac",
                hostOrderIndex: 0,
                isHostOnline: true,
                isOrbie: false,
                isPinned: false,
                displayedState: .idle,
                hasPendingQuestions: false,
                hasProgress: false,
                hasActiveWorkflow: false,
                hasWorkflowAttention: false,
                lastAgentActivityAt: nil,
                lastUserInteractionAt: nil,
                localLastVisitedAt: afterOff.lastVisitedRoom(host: .local, sessionName: "work"),
                searchableTexts: ["work"],
                payload: SidebarRoomSelection.local(sessionName: "work")
            )
            let offLayout = CrossHostRoomGrouping.layout([input], now: now, recentWindow: afterOff.recentRoomsRetention.window)
            #expect(offLayout.recentRooms.isEmpty)
            #expect(offLayout.allEntries.count == 1)
            let offOrder = SidebarRoomCycling.visibleOrder(
                groupingMode: .activityFirst,
                pinnedRooms: [],
                activeRooms: [],
                recentRooms: offLayout.recentRooms.map(\.payload),
                isRecentCollapsed: false,
                localRooms: ["work"],
                isLocalExpanded: false,
                remoteHosts: []
            )
            #expect(offOrder.isEmpty)

            afterOff.recentRoomsRetention = .hours1
            let reenabled = AppSettings()
            #expect(reenabled.recentRoomsRetention == .hours1)
            #expect(reenabled.isRecentRoomsSectionCollapsed)
            #expect(reenabled.lastVisitedRoom(host: .local, sessionName: "work") == visitAt)

            let onLayout = CrossHostRoomGrouping.layout([input], now: now, recentWindow: reenabled.recentRoomsRetention.window)
            #expect(onLayout.recentRooms.map(\.key.sessionName) == ["work"])
            let onOrder = SidebarRoomCycling.visibleOrder(
                groupingMode: .activityFirst,
                pinnedRooms: [],
                activeRooms: [],
                recentRooms: onLayout.recentRooms.map(\.payload),
                isRecentCollapsed: false,
                localRooms: ["work"],
                isLocalExpanded: false,
                remoteHosts: []
            )
            #expect(onOrder.map(\.selection) == [.local(sessionName: "work")])

            // Unknown or corrupted persisted string falls back cleanly to default 30m.
            preferences.setString("corrupted-retention", AppSettings.Keys.recentRoomsRetention.rawValue)
            #expect(AppSettings().recentRoomsRetention == .minutes30)
        }
    }

    @MainActor
    @Test("Overlapping single-viewer snapshot build does not lose immediate or throttled activity wakeup broadcasts")
    func singleViewerSnapshotOverlapStillBroadcastsLatestActivityRevision() async throws {
        final class SnapshotGate: @unchecked Sendable {
            private let lock = NSLock()
            private var heldContinuations: [CheckedContinuation<Void, Never>] = []
            private var shouldHoldNext = false
            private var buildCount = 0

            func holdNextBuild() {
                lock.withLock { shouldHoldNext = true }
            }

            func enterBuild() async -> Int {
                let (index, hold) = lock.withLock { () -> (Int, Bool) in
                    buildCount += 1
                    let shouldHold = shouldHoldNext
                    shouldHoldNext = false
                    return (buildCount, shouldHold)
                }
                if hold {
                    await withCheckedContinuation { continuation in
                        lock.withLock { heldContinuations.append(continuation) }
                    }
                }
                return index
            }

            var heldCount: Int {
                lock.withLock { heldContinuations.count }
            }

            func releaseAll() {
                let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    let items = heldContinuations
                    heldContinuations.removeAll()
                    return items
                }
                for continuation in pending {
                    continuation.resume()
                }
            }
        }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let settings = AppSettings()
            let tmux = TmuxService()
            let windowManager = MirrorWindowManager(
                settings: settings,
                tmuxService: tmux,
                paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                editorSessionManager: EditorSessionManager()
            )
            let keyPair = StoredKeyPair.generateNew()
            let connections = ConnectedViewerManager(
                settings: settings,
                e2eeService: E2EEService(keyPair: keyPair),
                keyPair: keyPair
            )

            let base = Date(timeIntervalSince1970: 1_760_000_040)
            var currentTime = base
            var broadcastRevisions: [UInt64] = []
            var builtActivities: [Date?] = []
            let gate = SnapshotGate()
            defer { gate.releaseAll() }

            windowManager.activityNow = { currentTime }
            windowManager.activitySleep = { _ in
                try await Task.sleep(for: .milliseconds(25))
            }

            connections.onWillBuildSessionState = { [weak windowManager] in
                windowManager?.sessionActivityRevision ?? 0
            }
            connections.onSessionStateRequest = { [weak windowManager] in
                let paneStates = await MainActor.run { () -> [String: PaneState] in
                    let states = windowManager?.paneStates ?? [:]
                    builtActivities.append(states["%1"]?.lastUserInteractionAt)
                    return states
                }
                _ = await gate.enterBuild()
                return SessionStateMessage(pairId: "", paneStates: paneStates)
            }
            connections.onDidBroadcastSessionState = { [weak windowManager] revision in
                broadcastRevisions.append(revision)
                windowManager?.recordSessionStateBroadcast(coveringRevision: revision, at: currentTime)
            }
            windowManager.onSessionActivityWakeup = { [weak connections] in
                connections?.enqueueSessionStateBroadcast()
            }

            let pane1 = PaneInfo(
                paneId: "%1", target: "bg:0.0", sessionName: "bg",
                windowIndex: 0, paneIndex: 0, command: "zsh", currentPath: "/tmp",
                width: 80, height: 24, isActive: true, isWindowActive: true
            )
            let pane2 = PaneInfo(
                paneId: "%2", target: "other:0.0", sessionName: "other",
                windowIndex: 0, paneIndex: 0, command: "zsh", currentPath: "/tmp",
                width: 80, height: 24, isActive: true, isWindowActive: true
            )
            windowManager.updatePaneStates(from: [pane1, pane2])
            windowManager.recordSessionStateBroadcast(coveringRevision: 0, at: base)

            // Control: standalone single-viewer read does NOT record a global broadcast.
            let standalone = await connections.requestSingleViewerSessionState()
            #expect(standalone.paneStates["%1"]?.lastUserInteractionAt == nil)
            #expect(broadcastRevisions.isEmpty)

            // 1. Immediate wakeup overlapping an in-flight single-viewer snapshot (revision 0):
            gate.holdNextBuild()
            let viewerRead1 = Task { await connections.requestSingleViewerSessionState() }
            for _ in 0..<100 where gate.heldCount < 1 {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(gate.heldCount == 1)

            let freshActivity1 = base.addingTimeInterval(10)
            currentTime = freshActivity1
            #expect(windowManager.recordUserInteraction(paneID: "%1", at: currentTime))
            #expect(windowManager.sessionActivityRevision == 1)

            // Release the held revision-0 build; the all-viewer broadcast must build and publish revision 1.
            gate.releaseAll()
            _ = await viewerRead1.value
            for _ in 0..<100 where broadcastRevisions.last != 1 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(broadcastRevisions.contains(1))
            #expect(builtActivities.last == freshActivity1)

            // 2. Throttled delayed wakeup (t = +2s after last broadcast) overlapping another single-viewer read:
            // Switch to `other` first so switching back to `bg` triggers an immediate throttled wakeup.
            let broadcast2Base = currentTime
            gate.holdNextBuild()
            let viewerRead2 = Task { await connections.requestSingleViewerSessionState() }
            for _ in 0..<100 where gate.heldCount < 1 {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(gate.heldCount == 1)

            // Switch to `other` at +1s, then back to `bg` at +2s (inside 5s throttle window).
            currentTime = broadcast2Base.addingTimeInterval(1)
            #expect(windowManager.recordUserInteraction(paneID: "%2", at: currentTime))
            let freshActivity2 = broadcast2Base.addingTimeInterval(2)
            currentTime = freshActivity2
            #expect(windowManager.recordUserInteraction(paneID: "%1", at: currentTime))
            #expect(windowManager.sessionActivityRevision == 3)

            currentTime = broadcast2Base.addingTimeInterval(8)
            // Let the short injected sleep fire and enqueue the broadcast against the held build, then release.
            try await Task.sleep(for: .milliseconds(40))
            gate.releaseAll()
            _ = await viewerRead2.value
            for _ in 0..<100 where broadcastRevisions.last != 3 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(broadcastRevisions.contains(3))
            #expect(builtActivities.last == freshActivity2)
        }
    }

    @Test("SidebarRoomCycling skips collapsed or alert-hidden hosts, deduplicates Active/Recent, and wraps cleanly")
    func sidebarKeyboardCyclingVisibleOrder() {
        // 1. Grouped by Host: Host A (Local) expanded, Host B collapsed, Host C expanded.
        let byHostOrder = SidebarRoomCycling.visibleOrder(
            groupingMode: .byHost,
            activeRooms: [.remote(hostID: "host-b", sessionName: "b1")],
            recentRooms: [],
            isRecentCollapsed: false,
            localRooms: ["a1", "a2"],
            isLocalExpanded: true,
            remoteHosts: [
                .init(hostID: "host-b", isExpanded: false, isHiddenByAlert: false, rooms: ["b1", "b2"]),
                .init(hostID: "host-alert", isExpanded: true, isHiddenByAlert: true, rooms: ["alert-1"]),
                .init(hostID: "host-c", isExpanded: true, isHiddenByAlert: false, rooms: ["c1"]),
            ]
        )
        #expect(byHostOrder.map(\.selection) == [
            .local(sessionName: "a1"),
            .local(sessionName: "a2"),
            .remote(hostID: "host-c", sessionName: "c1"),
        ])
        // Forward from end of A skips collapsed B & alert host -> lands on C, then wraps to a1.
        #expect(SidebarRoomCycling.adjacentItem(in: byHostOrder, current: .local(sessionName: "a2"), direction: 1)?.selection == .remote(hostID: "host-c", sessionName: "c1"))
        #expect(SidebarRoomCycling.adjacentItem(in: byHostOrder, current: .remote(hostID: "host-c", sessionName: "c1"), direction: 1)?.selection == .local(sessionName: "a1"))
        // Backward from a1 wraps to c1, then a2.
        #expect(SidebarRoomCycling.adjacentItem(in: byHostOrder, current: .local(sessionName: "a1"), direction: -1)?.selection == .remote(hostID: "host-c", sessionName: "c1"))
        #expect(SidebarRoomCycling.adjacentItem(in: byHostOrder, current: .remote(hostID: "host-c", sessionName: "c1"), direction: -1)?.selection == .local(sessionName: "a2"))

        // 2. Activity First with all Host directories collapsed: cycles visible Pinned, Active, & non-collapsed Recent.
        let activityCollapsedOrder = SidebarRoomCycling.visibleOrder(
            groupingMode: .activityFirst,
            pinnedRooms: [.local(sessionName: "pinned-1")],
            activeRooms: [.remote(hostID: "host-b", sessionName: "hot")],
            recentRooms: [.local(sessionName: "recent-1")],
            isRecentCollapsed: false,
            localRooms: ["pinned-1", "recent-1", "quiet-local"],
            isLocalExpanded: false,
            remoteHosts: [
                .init(hostID: "host-b", isExpanded: false, isHiddenByAlert: false, rooms: ["hot", "cold"]),
            ]
        )
        #expect(activityCollapsedOrder == [
            .init(selection: .local(sessionName: "pinned-1"), scrollID: "aggregate:pinned-1"),
            .init(selection: .remote(hostID: "host-b", sessionName: "hot"), scrollID: "aggregate:host-b:hot"),
            .init(selection: .local(sessionName: "recent-1"), scrollID: "aggregate:recent-1"),
        ])

        // 3. Activity First with Recent collapsed and Local expanded deduplicates rooms shown in Pinned/Active.
        let activityMixedOrder = SidebarRoomCycling.visibleOrder(
            groupingMode: .activityFirst,
            pinnedRooms: [.local(sessionName: "p1")],
            activeRooms: [.local(sessionName: "a1")],
            recentRooms: [.local(sessionName: "a2")],
            isRecentCollapsed: true,
            localRooms: ["p1", "a1", "a2"],
            isLocalExpanded: true,
            remoteHosts: [
                .init(hostID: "host-c", isExpanded: true, isHiddenByAlert: false, rooms: ["a1"]),
            ]
        )
        #expect(activityMixedOrder == [
            .init(selection: .local(sessionName: "p1"), scrollID: "aggregate:p1"),
            .init(selection: .local(sessionName: "a1"), scrollID: "aggregate:a1"),
            .init(selection: .local(sessionName: "a2"), scrollID: "a2"),
            .init(selection: .remote(hostID: "host-c", sessionName: "a1"), scrollID: "remote:host-c:a1"),
        ])
    }

    @Test("SidebarRoomCycling highlights selected local resource-only rooms while respecting preference and remote isolation")
    func localResourceOnlySelectionHighlight() {
        #expect(SidebarRoomCycling.isLocalRoomHighlighted(
            sessionName: "files-only",
            currentLocalRoomName: "files-only",
            highlightEnabled: true
        ))
        // Remote room selected (currentLocalRoomName == nil) must never highlight same-named local room.
        #expect(!SidebarRoomCycling.isLocalRoomHighlighted(
            sessionName: "files-only",
            currentLocalRoomName: nil,
            highlightEnabled: true
        ))
        // Preference disabled suppresses highlight.
        #expect(!SidebarRoomCycling.isLocalRoomHighlighted(
            sessionName: "files-only",
            currentLocalRoomName: "files-only",
            highlightEnabled: false
        ))
        // Different local room selected does not highlight.
        #expect(!SidebarRoomCycling.isLocalRoomHighlighted(
            sessionName: "files-only",
            currentLocalRoomName: "other",
            highlightEnabled: true
        ))
    }

    @Test("Continuous cycling in Activity First traverses all visible rooms without oscillating when visit timestamps update")
    func continuousCyclingInActivityFirstTraversesAllVisibleRooms() throws {
        var visits = RoomVisitHistory()
        var now = Date(timeIntervalSince1970: 1_760_000_000)

        let a = SidebarRoomSelection.local(sessionName: "A")
        let b = SidebarRoomSelection.remote(hostID: "h1", sessionName: "B")
        let c = SidebarRoomSelection.local(sessionName: "C")

        // Seed initial visit order: A (newest) > B > C (oldest), all within the 30m Recent window.
        visits.record(host: .local, sessionName: "C", at: now.addingTimeInterval(-300))
        visits.record(host: .remote(hostID: "h1"), sessionName: "B", at: now.addingTimeInterval(-200))
        visits.record(host: .local, sessionName: "A", at: now.addingTimeInterval(-100))

        func liveItems(pinned: Bool) -> [SidebarRoomCycling.Item] {
            let inputs: [CrossHostRoomInput<SidebarRoomSelection>] = [
                CrossHostRoomInput(
                    key: CrossHostRoomKey(host: .local, sessionName: "A"),
                    hostDisplayName: "This Mac",
                    hostOrderIndex: 0,
                    isHostOnline: true,
                    isOrbie: false,
                    isPinned: pinned,
                    displayedState: .idle,
                    hasPendingQuestions: false,
                    hasProgress: false,
                    hasActiveWorkflow: false,
                    hasWorkflowAttention: false,
                    lastAgentActivityAt: nil,
                    lastUserInteractionAt: nil,
                    localLastVisitedAt: visits.lastVisited(host: .local, sessionName: "A"),
                    searchableTexts: ["A"],
                    payload: a
                ),
                CrossHostRoomInput(
                    key: CrossHostRoomKey(host: .remote(hostID: "h1"), sessionName: "B"),
                    hostDisplayName: "Studio",
                    hostOrderIndex: 1,
                    isHostOnline: true,
                    isOrbie: false,
                    isPinned: pinned,
                    displayedState: .idle,
                    hasPendingQuestions: false,
                    hasProgress: false,
                    hasActiveWorkflow: false,
                    hasWorkflowAttention: false,
                    lastAgentActivityAt: nil,
                    lastUserInteractionAt: nil,
                    localLastVisitedAt: visits.lastVisited(host: .remote(hostID: "h1"), sessionName: "B"),
                    searchableTexts: ["B"],
                    payload: b
                ),
                CrossHostRoomInput(
                    key: CrossHostRoomKey(host: .local, sessionName: "C"),
                    hostDisplayName: "This Mac",
                    hostOrderIndex: 0,
                    isHostOnline: true,
                    isOrbie: false,
                    isPinned: pinned,
                    displayedState: .idle,
                    hasPendingQuestions: false,
                    hasProgress: false,
                    hasActiveWorkflow: false,
                    hasWorkflowAttention: false,
                    lastAgentActivityAt: nil,
                    lastUserInteractionAt: nil,
                    localLastVisitedAt: visits.lastVisited(host: .local, sessionName: "C"),
                    searchableTexts: ["C"],
                    payload: c
                ),
            ]
            let layout = CrossHostRoomGrouping.layout(inputs, now: now)
            return SidebarRoomCycling.visibleOrder(
                groupingMode: .activityFirst,
                pinnedRooms: layout.pinnedRooms.map(\.payload),
                activeRooms: layout.activeRooms.map(\.payload),
                recentRooms: layout.recentRooms.map(\.payload),
                isRecentCollapsed: false,
                localRooms: ["A", "C"],
                isLocalExpanded: false,
                remoteHosts: [.init(hostID: "h1", isExpanded: false, isHiddenByAlert: false, rooms: ["B"])]
            )
        }

        // 1. Recent (unpinned) rooms sort by recency, so continuous cycling freezes [A, B, C]
        //    and adopts the updated recency order [B, C, A] only after inactivity timeout.
        do {
            visits = RoomVisitHistory()
            now = Date(timeIntervalSince1970: 1_760_000_000)
            visits.record(host: .local, sessionName: "C", at: now.addingTimeInterval(-300))
            visits.record(host: .remote(hostID: "h1"), sessionName: "B", at: now.addingTimeInterval(-200))
            visits.record(host: .local, sessionName: "A", at: now.addingTimeInterval(-100))

            var cycle: SidebarRoomCycling.CycleSession?
            var current: SidebarRoomSelection = a
            var forwardPath: [SidebarRoomSelection] = [current]

            for _ in 0..<6 {
                now = now.addingTimeInterval(0.5)
                let next = try #require(SidebarRoomCycling.nextInCycle(
                    session: &cycle,
                    liveItems: liveItems(pinned: false),
                    current: current,
                    direction: 1,
                    now: now
                ))
                current = next.selection
                switch current {
                case let .local(name): visits.record(host: .local, sessionName: name, at: now)
                case let .remote(hostID, name): visits.record(host: .remote(hostID: hostID), sessionName: name, at: now)
                case .workspaceRoom: break
                }
                forwardPath.append(current)
            }
            #expect(forwardPath == [a, b, c, a, b, c, a])

            // Reverse cycling immediately from A traverses C -> B -> A.
            var reversePath: [SidebarRoomSelection] = []
            for _ in 0..<3 {
                now = now.addingTimeInterval(0.5)
                let prev = try #require(SidebarRoomCycling.nextInCycle(
                    session: &cycle,
                    liveItems: liveItems(pinned: false),
                    current: current,
                    direction: -1,
                    now: now
                ))
                current = prev.selection
                switch current {
                case let .local(name): visits.record(host: .local, sessionName: name, at: now)
                case let .remote(hostID, name): visits.record(host: .remote(hostID: hostID), sessionName: name, at: now)
                case .workspaceRoom: break
                }
                reversePath.append(current)
            }
            #expect(reversePath == [c, b, a])

            // After pausing past the inactivity timeout, cycling restarts from the current live visual order.
            now = now.addingTimeInterval(SidebarRoomCycling.CycleSession.inactivityTimeout + 1)
            visits.record(host: .local, sessionName: "C", at: now.addingTimeInterval(-2))
            visits.record(host: .remote(hostID: "h1"), sessionName: "B", at: now.addingTimeInterval(-1))
            // Live order is now [B, C, A]; pressing next from B after timeout goes to C (not A).
            let afterPause = try #require(SidebarRoomCycling.nextInCycle(
                session: &cycle,
                liveItems: liveItems(pinned: false),
                current: b,
                direction: 1,
                now: now
            ))
            #expect(afterPause.selection == c)
        }

        // 2. Pinned rooms stay in fixed spatial order [A, C, B] (host 0: A, C -> host 1: B)
        //    regardless of visit timestamps, both during continuous cycling and after timeout.
        do {
            visits = RoomVisitHistory()
            now = Date(timeIntervalSince1970: 1_760_000_000)
            visits.record(host: .local, sessionName: "C", at: now.addingTimeInterval(-300))
            visits.record(host: .remote(hostID: "h1"), sessionName: "B", at: now.addingTimeInterval(-200))
            visits.record(host: .local, sessionName: "A", at: now.addingTimeInterval(-100))

            var cycle: SidebarRoomCycling.CycleSession?
            var current: SidebarRoomSelection = a
            var forwardPath: [SidebarRoomSelection] = [current]

            for _ in 0..<6 {
                now = now.addingTimeInterval(0.5)
                let next = try #require(SidebarRoomCycling.nextInCycle(
                    session: &cycle,
                    liveItems: liveItems(pinned: true),
                    current: current,
                    direction: 1,
                    now: now
                ))
                current = next.selection
                switch current {
                case let .local(name): visits.record(host: .local, sessionName: name, at: now)
                case let .remote(hostID, name): visits.record(host: .remote(hostID: hostID), sessionName: name, at: now)
                case .workspaceRoom: break
                }
                forwardPath.append(current)
            }
            #expect(forwardPath == [a, c, b, a, c, b, a])

            now = now.addingTimeInterval(SidebarRoomCycling.CycleSession.inactivityTimeout + 1)
            visits.record(host: .remote(hostID: "h1"), sessionName: "B", at: now)
            // Even when B was just visited, pinned spatial order remains [A, C, B], so next after B wraps to A.
            let afterPause = try #require(SidebarRoomCycling.nextInCycle(
                session: &cycle,
                liveItems: liveItems(pinned: true),
                current: b,
                direction: 1,
                now: now
            ))
            #expect(afterPause.selection == a)
        }
    }

    @MainActor
    @Test("Resource-only room pin/unpin during in-flight single-viewer or broadcast snapshots publishes the latest pinned state")
    func resourceOnlyPinMutationDuringInFlightSnapshotBroadcastsLatestState() async throws {
        final class BuildGate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuations: [CheckedContinuation<Void, Never>] = []
            private var holdNext = false
            private var count = 0

            func holdNextBuild() {
                lock.withLock { holdNext = true }
            }

            func enterBuild() async {
                let shouldHold = lock.withLock { () -> Bool in
                    count += 1
                    let hold = holdNext
                    holdNext = false
                    return hold
                }
                if shouldHold {
                    await withCheckedContinuation { continuation in
                        lock.withLock { continuations.append(continuation) }
                    }
                }
            }

            var heldCount: Int {
                lock.withLock { continuations.count }
            }

            var buildCount: Int {
                lock.withLock { count }
            }

            func releaseAll() {
                let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    let items = continuations
                    continuations.removeAll()
                    return items
                }
                for continuation in pending {
                    continuation.resume()
                }
            }
        }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let settings = AppSettings()
            let keyPair = StoredKeyPair.generateNew()
            let connections = ConnectedViewerManager(
                settings: settings,
                e2eeService: E2EEService(keyPair: keyPair),
                keyPair: keyPair
            )
            let store = HostResourceRoomStore()
            let roomID = UUID()
            store.restore([ResourceRoom(id: roomID, name: "docs", directory: "/tmp")])
            store.retainResources(in: [roomID])

            let gate = BuildGate()
            defer { gate.releaseAll() }

            var builtPinnedStates: [Bool] = []
            var broadcastCallbacks = 0

            // Activity revision remains 0 throughout (resource pin is a metadata write, not user interaction).
            connections.onWillBuildSessionState = { 0 }
            connections.onSessionStateRequest = {
                let snapshot = await MainActor.run { () -> SessionStateMessage in
                    let rooms = store.sessions
                    builtPinnedStates.append(rooms.first(where: { $0.id == roomID })?.isPinned == true)
                    return SessionStateMessage(
                        pairId: "",
                        paneStates: [:],
                        supportsSessionPinning: true,
                        independentResources: .init(rooms: rooms)
                    )
                }
                await gate.enterBuild()
                return snapshot
            }
            connections.onDidBroadcastSessionState = { _ in
                broadcastCallbacks += 1
            }

            // Control: two concurrent single-viewer reads without any write share one build and fire no broadcast.
            gate.holdNextBuild()
            let readA = Task { await connections.requestSingleViewerSessionState() }
            for _ in 0..<100 where gate.heldCount < 1 {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(gate.heldCount == 1)
            let readB = Task { await connections.requestSingleViewerSessionState() }
            await Task.yield()
            gate.releaseAll()
            _ = await (readA.value, readB.value)
            #expect(gate.buildCount == 1)
            #expect(broadcastCallbacks == 0)

            // 1. Single-viewer read overlaps resource-only Pin: broadcast must rebuild and publish isPinned == true.
            gate.holdNextBuild()
            let singleRead1 = Task { await connections.requestSingleViewerSessionState() }
            for _ in 0..<100 where gate.heldCount < 1 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(store.setPinned(true, id: roomID))
            let broadcast1 = connections.enqueueSessionStateBroadcast()
            gate.releaseAll()
            _ = await singleRead1.value
            await broadcast1.value
            #expect(builtPinnedStates.last == true)
            #expect(broadcastCallbacks == 1)

            // 2. Single-viewer read overlaps resource-only Unpin: broadcast must rebuild and publish isPinned == nil.
            gate.holdNextBuild()
            let singleRead2 = Task { await connections.requestSingleViewerSessionState() }
            for _ in 0..<100 where gate.heldCount < 1 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(store.setPinned(false, id: roomID))
            let broadcast2 = connections.enqueueSessionStateBroadcast()
            gate.releaseAll()
            _ = await singleRead2.value
            await broadcast2.value
            #expect(builtPinnedStates.last == false)
            #expect(broadcastCallbacks == 2)

            // 3. Single-viewer read overlaps Pin -> Unpin back-to-back: final broadcast reflects final unpinned state.
            gate.holdNextBuild()
            let singleRead3 = Task { await connections.requestSingleViewerSessionState() }
            for _ in 0..<100 where gate.heldCount < 1 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(store.setPinned(true, id: roomID))
            _ = connections.enqueueSessionStateBroadcast()
            #expect(store.setPinned(false, id: roomID))
            let broadcast3 = connections.enqueueSessionStateBroadcast()
            gate.releaseAll()
            _ = await singleRead3.value
            await broadcast3.value
            #expect(builtPinnedStates.last == false)

            // 4. In-flight Broadcast 1 (pinned) overlaps Unpin -> Broadcast 2: final broadcast reflects unpinned state.
            #expect(store.setPinned(true, id: roomID))
            gate.holdNextBuild()
            let inFlightBroadcast = connections.enqueueSessionStateBroadcast()
            for _ in 0..<100 where gate.heldCount < 1 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(store.setPinned(false, id: roomID))
            let followUpBroadcast = connections.enqueueSessionStateBroadcast()
            gate.releaseAll()
            await inFlightBroadcast.value
            await followUpBroadcast.value
            #expect(builtPinnedStates.last == false)
        }
    }

    @MainActor
    @Test("Unpinning a terminal room updates both paneStates and independentResources before broadcasting to Viewers")
    func unpinningTerminalRoomSynchronizesResourceCatalogBeforeBroadcast() async throws {
        guard let tmuxPath = TmuxBinaryLocator.liveValue.find() else {
            return
        }
        let tempDir = URL(fileURLWithPath: "/tmp/cx-pin-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let socketPath = tempDir.appendingPathComponent("tmux.sock").path
        defer {
            let kill = Process()
            kill.executableURL = URL(fileURLWithPath: tmuxPath)
            kill.arguments = ["-S", socketPath, "kill-server"]
            try? kill.run()
            kill.waitUntilExit()
            try? FileManager.default.removeItem(at: tempDir)
        }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .liveValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = tmuxPath
            settings.tmuxSocket = socketPath
            let coordinator = AppCoordinator(settings: settings)

            let keyPair = StoredKeyPair.generateNew()
            let connections = ConnectedViewerManager(
                settings: settings,
                e2eeService: E2EEService(keyPair: keyPair),
                keyPair: keyPair
            )
            var snapshots: [SessionStateMessage] = []
            connections.onSessionStateRequest = { [weak coordinator] in
                await MainActor.run {
                    guard let coordinator else {
                        return SessionStateMessage(pairId: "", paneStates: [:])
                    }
                    let snapshot = SessionStateMessage(
                        pairId: "host",
                        paneStates: coordinator.windowManager.paneStates,
                        supportsSessionPinning: true,
                        independentResources: coordinator.independentResourceCatalog
                    )
                    snapshots.append(snapshot)
                    return snapshot
                }
            }
            coordinator.windowManager.onSessionMetadataChanged = { [weak connections] in
                await connections?.pushSessionStateToAll()
            }
            coordinator.connectedViewerManager = connections

            let created = try await coordinator.tmuxService.createSession(
                baseName: "term-unpin",
                width: 120,
                height: 40,
                workingDirectory: tempDir.path
            )
            let panes = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: panes)
            coordinator.updateResourceRooms(panes)
            let pane = try #require(panes.first(where: { $0.sessionName == created.sessionName }))
            let identity = try #require(pane.workspaceIdentity)

            func viewerIsPinned(in snapshot: SessionStateMessage) -> Bool? {
                let windows = TmuxWindow.groupPanes(Array(snapshot.paneStates.values))
                let rooms = RemoteRoom.groupWindows(windows, resources: snapshot.independentResources?.rooms ?? [])
                return rooms.first(where: { $0.sessionName == created.sessionName })?.isPinned
            }

            @MainActor
            func localSidebarIsPinned() -> Bool? {
                let allWindows = LocalTmuxWindow.groupPanes(coordinator.tmuxService.panes)
                let rooms = LocalRoom.groupWindows(allWindows, resources: coordinator.tmuxService.resourceRooms)
                return rooms.first(where: { $0.sessionName == created.sessionName })?.isPinned(paneStates: coordinator.windowManager.paneStates)
            }

            // 1. Standard tmux room path: pin, refresh panes (so cached PaneInfo.isPinned == true), then unpin without refreshing panes.
            try await coordinator.setRoomPinned(true, for: created.sessionName, expectedWorkspacePane: identity)
            try #require(snapshots.count == 1)
            let pinnedSnapshot = try #require(snapshots.last)
            #expect(pinnedSnapshot.paneStates[pane.paneId]?.isPinned == true)
            #expect(pinnedSnapshot.independentResources?.rooms.first(where: { $0.id == identity.sessionID })?.isPinned == true)
            #expect(viewerIsPinned(in: pinnedSnapshot) == true)
            #expect(localSidebarIsPinned() == true)

            let refreshedPinnedPanes = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: refreshedPinnedPanes)
            coordinator.updateResourceRooms(refreshedPinnedPanes)
            #expect(coordinator.tmuxService.panes.first(where: { $0.paneId == pane.paneId })?.isPinned == true)

            try await coordinator.setRoomPinned(false, for: created.sessionName, expectedWorkspacePane: identity)
            try #require(snapshots.count == 2)
            let unpinnedSnapshot = try #require(snapshots.last)
            #expect(unpinnedSnapshot.paneStates[pane.paneId]?.isPinned == nil)
            #expect(unpinnedSnapshot.independentResources?.rooms.first(where: { $0.id == identity.sessionID })?.isPinned == nil)
            #expect(viewerIsPinned(in: unpinnedSnapshot) == false)
            // Even while TmuxService.panes still caches stale PaneInfo.isPinned == true, local sidebar & CLI must see false immediately.
            #expect(coordinator.tmuxService.panes.first(where: { $0.paneId == pane.paneId })?.isPinned == true)
            #expect(localSidebarIsPinned() == false)

            // 2. Resource-ID path when room also has tmux panes: pin, refresh panes, then unpin.
            try await coordinator.setRoomPinned(true, for: created.sessionName, resourceSessionID: identity.sessionID)
            try #require(snapshots.count == 3)
            #expect(try viewerIsPinned(in: #require(snapshots.last)) == true)
            let refreshedForResource = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: refreshedForResource)
            coordinator.updateResourceRooms(refreshedForResource)

            try await coordinator.setRoomPinned(false, for: created.sessionName, resourceSessionID: identity.sessionID)
            try #require(snapshots.count == 4)
            let unpinnedResourceSnapshot = try #require(snapshots.last)
            #expect(unpinnedResourceSnapshot.paneStates[pane.paneId]?.isPinned == nil)
            #expect(unpinnedResourceSnapshot.independentResources?.rooms.first(where: { $0.id == identity.sessionID })?.isPinned == nil)
            #expect(viewerIsPinned(in: unpinnedResourceSnapshot) == false)
            #expect(localSidebarIsPinned() == false)

            // 3. CLI path: pin, refresh panes, then unpin without another refreshPanes().
            try await coordinator.setCLISessionPinned(true, sessionId: created.sessionName, paneId: nil)
            let refreshedForCLI = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: refreshedForCLI)
            coordinator.updateResourceRooms(refreshedForCLI)
            #expect(localSidebarIsPinned() == true)

            try await coordinator.setCLISessionPinned(false, sessionId: created.sessionName, paneId: nil)
            #expect(localSidebarIsPinned() == false)
        }
    }

    @Test("LocalRoom.isPinned prefers identity-matched PaneState over stale PaneInfo while preserving cold-start fallback")
    func localRoomIsPinnedPrefersIdentityMatchedPaneState() {
        let sessionID = UUID()
        let windowID = UUID()
        let paneID = UUID()
        let identity = WorkspacePaneIdentity(serverID: "1:1", sessionID: sessionID, windowID: windowID, paneID: paneID)
        let stalePinnedPane = PaneInfo(
            paneId: "%1",
            target: "work:0.0",
            sessionName: "work",
            windowIndex: 0,
            paneIndex: 0,
            command: "zsh",
            currentPath: "/tmp",
            width: 80,
            height: 24,
            isActive: true,
            isWindowActive: true,
            isPinned: true,
            workspaceIdentity: identity
        )
        let room = LocalRoom.groupWindows(LocalTmuxWindow.groupPanes([stalePinnedPane]))[0]

        // Cold-start fallback when paneStates has no entry yet.
        #expect(room.isPinned(paneStates: [:]) == true)

        // Identity-matched PaneState with cleared isPinned overrides stale PaneInfo.isPinned == true.
        let clearedState = PaneState(
            paneId: "%1",
            target: "work:0.0",
            sessionName: "work",
            isPinned: nil,
            workspaceIdentity: identity
        )
        #expect(room.isPinned(paneStates: ["%1": clearedState]) == false)

        // Mismatched identity (reused numeric %1 from an older pane) must NOT override PaneInfo.isPinned.
        let foreignIdentity = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let foreignClearedState = PaneState(
            paneId: "%1",
            target: "work:0.0",
            sessionName: "work",
            isPinned: nil,
            workspaceIdentity: foreignIdentity
        )
        #expect(room.isPinned(paneStates: ["%1": foreignClearedState]) == true)

        // Freshly pinned PaneState overrides stale PaneInfo.isPinned == false before next refresh.
        let unpinnedPane = PaneInfo(
            paneId: "%1",
            target: "work:0.0",
            sessionName: "work",
            windowIndex: 0,
            paneIndex: 0,
            command: "zsh",
            currentPath: "/tmp",
            width: 80,
            height: 24,
            isActive: true,
            isWindowActive: true,
            isPinned: false,
            workspaceIdentity: identity
        )
        let unpinnedRoom = LocalRoom.groupWindows(LocalTmuxWindow.groupPanes([unpinnedPane]))[0]
        let pinnedState = PaneState(
            paneId: "%1",
            target: "work:0.0",
            sessionName: "work",
            isPinned: true,
            workspaceIdentity: identity
        )
        #expect(unpinnedRoom.isPinned(paneStates: ["%1": pinnedState]) == true)
    }

    @Test("Manual reordering, automatic-order restore, and sort-mode changes immediately reset keyboard cycling order")
    func manualReorderImmediatelyResetsKeyboardCyclingOrder() throws {
        let a = SidebarRoomSelection.local(sessionName: "A")
        let b = SidebarRoomSelection.local(sessionName: "B")
        let c = SidebarRoomSelection.local(sessionName: "C")
        let r1 = SidebarRoomSelection.remote(hostID: "h1", sessionName: "R1")
        let r2 = SidebarRoomSelection.remote(hostID: "h1", sessionName: "R2")
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        func makeItems(_ selections: [SidebarRoomSelection]) -> [SidebarRoomCycling.Item] {
            selections.map { selection in
                switch selection {
                case let .local(name): .init(selection: selection, scrollID: name)
                case let .remote(hostID, name): .init(selection: selection, scrollID: SidebarRoomCycling.remoteScrollID(hostID: hostID, sessionName: name))
                case let .workspaceRoom(id): .init(selection: selection, scrollID: SidebarRoomCycling.workspaceRoomScrollID(id: id))
                }
            }
        }

        // 1. Grouped by Host: never caches stale order across manual local/remote reorder or restore within 5s.
        var byHostCycle: SidebarRoomCycling.CycleSession?
        let initialByHost = makeItems([a, b, c, r1, r2])
        let step1 = try #require(SidebarRoomCycling.nextInCycle(
            session: &byHostCycle,
            liveItems: initialByHost,
            current: a,
            direction: 1,
            groupingMode: .byHost,
            now: now
        ))
        #expect(step1.selection == b)
        #expect(byHostCycle == nil)

        // Within 1 second, user drags C before B ([A, C, B, R2, R1]): next from B must jump to R2 (not stale C).
        let reorderedByHost = makeItems([a, c, b, r2, r1])
        let step2 = try #require(SidebarRoomCycling.nextInCycle(
            session: &byHostCycle,
            liveItems: reorderedByHost,
            current: b,
            direction: 1,
            groupingMode: .byHost,
            now: now.addingTimeInterval(1)
        ))
        #expect(step2.selection == r2)

        // Restoring automatic order ([A, B, C, R1, R2]) immediately takes effect on the very next press.
        let step3 = try #require(SidebarRoomCycling.nextInCycle(
            session: &byHostCycle,
            liveItems: initialByHost,
            current: r2,
            direction: 1,
            groupingMode: .byHost,
            now: now.addingTimeInterval(2)
        ))
        #expect(step3.selection == a)

        // 2. Activity First: changing local order, remote order, host order, or sort mode within 5s invalidates cycle cache.
        var activityCycle: SidebarRoomCycling.CycleSession?
        let context1 = SidebarRoomCycling.OrderContext(
            localSessionOrder: ["A", "B", "C"],
            remoteSessionOrderByHost: ["h1": ["R1", "R2"]],
            pairedHostIDs: ["h1"],
            sortMode: .statusPriority
        )
        let firstActivityStep = try #require(SidebarRoomCycling.nextInCycle(
            session: &activityCycle,
            liveItems: makeItems([a, b, c]),
            current: a,
            direction: 1,
            groupingMode: .activityFirst,
            orderContext: context1,
            now: now
        ))
        #expect(firstActivityStep.selection == b)
        #expect(activityCycle?.orderContext == context1)

        // User drags C ahead of B within 1s (localSessionOrder changed): must immediately follow [A, C, B] (next after B is A).
        let context2 = SidebarRoomCycling.OrderContext(
            localSessionOrder: ["A", "C", "B"],
            remoteSessionOrderByHost: ["h1": ["R1", "R2"]],
            pairedHostIDs: ["h1"],
            sortMode: .statusPriority
        )
        let afterLocalDrag = try #require(SidebarRoomCycling.nextInCycle(
            session: &activityCycle,
            liveItems: makeItems([a, c, b]),
            current: b,
            direction: 1,
            groupingMode: .activityFirst,
            orderContext: context2,
            now: now.addingTimeInterval(1)
        ))
        #expect(afterLocalDrag.selection == a)

        // Changing sortMode or remoteSessionOrderByHost within 1s also invalidates cache immediately.
        let context3 = SidebarRoomCycling.OrderContext(
            localSessionOrder: [],
            remoteSessionOrderByHost: ["h1": ["R2", "R1"]],
            pairedHostIDs: ["h1"],
            sortMode: .alphabetical
        )
        let afterSortChange = try #require(SidebarRoomCycling.nextInCycle(
            session: &activityCycle,
            liveItems: makeItems([a, b, c]),
            current: a,
            direction: 1,
            groupingMode: .activityFirst,
            orderContext: context3,
            now: now.addingTimeInterval(2)
        ))
        #expect(afterSortChange.selection == b)
        #expect(activityCycle?.orderContext == context3)

        // Pinning B (e.g. from iOS or CLI) within 1s invalidates the cached [A, B, C] order:
        // advancing from B must land on A under [B, A, C], whereas reusing the stale cache would land on C.
        let context4 = SidebarRoomCycling.OrderContext(
            localSessionOrder: [],
            remoteSessionOrderByHost: ["h1": ["R2", "R1"]],
            pairedHostIDs: ["h1"],
            sortMode: .alphabetical,
            pinnedRooms: [b]
        )
        let afterPinChange = try #require(SidebarRoomCycling.nextInCycle(
            session: &activityCycle,
            liveItems: makeItems([b, a, c]),
            current: b,
            direction: 1,
            groupingMode: .activityFirst,
            orderContext: context4,
            now: now.addingTimeInterval(3)
        ))
        #expect(afterPinChange.selection == a)
        #expect(activityCycle?.orderedSelections == [b, a, c])
        #expect(activityCycle?.orderContext == context4)
    }

    @MainActor
    @Test("RoomInteractionStore persists across Host restart, follows renames, isolates recreated names, and keeps untouched rooms quiet")
    func userInteractionPersistenceAndIdentityIsolation() {
        let prefs = PreferencesService.inMemory()
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let ctrlxSessionID = UUID()
        let reelSessionID = UUID()
        let recreatedCtrlxSessionID = UUID()

        let ctrlxPane = PaneInfo(
            paneId: "%1", target: "ctrlx:0.0", sessionName: "ctrlx",
            windowIndex: 0, paneIndex: 0, command: "zsh", currentPath: "/tmp/ctrlx",
            width: 80, height: 24, isActive: true, isWindowActive: true,
            workspaceIdentity: .init(serverID: "srv", sessionID: ctrlxSessionID, windowID: UUID(), paneID: UUID())
        )
        let reelPane = PaneInfo(
            paneId: "%2", target: "reel:0.0", sessionName: "reel",
            windowIndex: 0, paneIndex: 0, command: "bash", currentPath: "/tmp/reel",
            width: 80, height: 24, isActive: true, isWindowActive: true,
            workspaceIdentity: .init(serverID: "srv", sessionID: reelSessionID, windowID: UUID(), paneID: UUID())
        )

        withDependencies {
            $0[PreferencesService.self] = prefs
        } operation: {
            let tmux = TmuxService()
            let manager = MirrorWindowManager(
                settings: AppSettings(),
                tmuxService: tmux,
                paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                editorSessionManager: EditorSessionManager()
            )
            manager.updatePaneStates(from: [ctrlxPane, reelPane])
            #expect(manager.recordUserInteraction(paneID: "%1", at: base.addingTimeInterval(42)))
        }

        // Simulate Host restart with fresh MirrorWindowManager sharing the same PreferencesService.
        withDependencies {
            $0[PreferencesService.self] = prefs
        } operation: {
            let tmux = TmuxService()
            let restarted = MirrorWindowManager(
                settings: AppSettings(),
                tmuxService: tmux,
                paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                editorSessionManager: EditorSessionManager()
            )
            // Rename `ctrlx` -> `ctrlx-v2` while keeping the same durable sessionID.
            let renamedCtrlx = PaneInfo(
                paneId: "%1", target: "ctrlx-v2:0.0", sessionName: "ctrlx-v2",
                windowIndex: 0, paneIndex: 0, command: "zsh", currentPath: "/tmp/ctrlx",
                width: 80, height: 24, isActive: true, isWindowActive: true,
                workspaceIdentity: ctrlxPane.workspaceIdentity
            )
            // Recreate a brand-new session named `ctrlx` with a new sessionID.
            let recreatedCtrlx = PaneInfo(
                paneId: "%9", target: "ctrlx:0.0", sessionName: "ctrlx",
                windowIndex: 0, paneIndex: 0, command: "zsh", currentPath: "/tmp/ctrlx-new",
                width: 80, height: 24, isActive: true, isWindowActive: true,
                workspaceIdentity: .init(serverID: "srv", sessionID: recreatedCtrlxSessionID, windowID: UUID(), paneID: UUID())
            )
            restarted.updatePaneStates(from: [renamedCtrlx, reelPane, recreatedCtrlx])

            // Interacted room restores its persisted timestamp across restart and rename.
            #expect(restarted.paneStates["%1"]?.lastUserInteractionAt == base.addingTimeInterval(42))
            // Untouched room stays quiet (nil) across restart — never polluted by App startup.
            #expect(restarted.paneStates["%2"]?.lastUserInteractionAt == nil)
            // Brand-new room reusing the old name never inherits the old room's interaction time.
            #expect(restarted.paneStates["%9"]?.lastUserInteractionAt == nil)

            // LocalRoom.lastUserInteractionAt guards against stale pane ID reuse with mismatched identity.
            let foreignIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let localWithReusedPaneID = LocalRoom(
                sessionName: "ctrlx-v2",
                windows: [LocalTmuxWindow(
                    id: "ctrlx-v2:0",
                    sessionName: "ctrlx-v2",
                    windowIndex: 0,
                    windowName: "main",
                    windowLayout: "",
                    isWindowActive: true,
                    panes: [PaneInfo(
                        paneId: "%1", target: "ctrlx-v2:0.0", sessionName: "ctrlx-v2",
                        windowIndex: 0, paneIndex: 0, command: "zsh", currentPath: "/tmp",
                        width: 80, height: 24, isActive: true, isWindowActive: true,
                        workspaceIdentity: foreignIdentity
                    )]
                )]
            )
            #expect(localWithReusedPaneID.lastUserInteractionAt(paneStates: restarted.paneStates) == nil)
        }
    }

    @MainActor
    @Test("Pure resource-only room syncs lastUserInteractionAt synchronously before broadcast and survives pane updates")
    func resourceOnlyRoomUserInteractionSync() throws {
        let prefs = PreferencesService.inMemory()
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let roomID = UUID()

        try withDependencies {
            $0[PreferencesService.self] = prefs
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator(settings: AppSettings())
            coordinator.windowManager.activityNow = { base.addingTimeInterval(30) }
            let docsRoom = ResourceRoom(id: roomID, name: "docs", directory: "/tmp")
            coordinator.resourceRooms.restore([docsRoom])
            _ = try coordinator.hostFileTabs.open(session: docsRoom, directory: "/tmp")
            coordinator.refreshResourceRooms()

            var resourceTimestampAtWakeup: Date?
            coordinator.windowManager.onSessionActivityWakeup = {
                resourceTimestampAtWakeup = coordinator.independentResourceCatalog.rooms
                    .first { $0.id == roomID }?.lastUserInteractionAt
            }

            coordinator.recordRoomUserInteraction(sessionName: "docs", sessionID: roomID)

            // ResourceRoom must already hold the new timestamp synchronously when wakeup fires.
            #expect(resourceTimestampAtWakeup == base.addingTimeInterval(30))
            #expect(coordinator.resourceRooms.sessions.first { $0.id == roomID }?.lastUserInteractionAt == base.addingTimeInterval(30))
            #expect(coordinator.tmuxService.resourceRooms.first { $0.id == roomID }?.lastUserInteractionAt == base.addingTimeInterval(30))

            // LocalRoom exposes resource-only interaction recency even with zero tmux panes.
            let localDocs = LocalRoom(
                sessionName: "docs",
                windows: [],
                resourceRoom: coordinator.resourceRooms.sessions.first { $0.id == roomID }
            )
            #expect(localDocs.lastUserInteractionAt(paneStates: [:]) == base.addingTimeInterval(30))

            // Subsequent pane refreshes preserve the persisted interaction timestamp on ResourceRoom.
            coordinator.updateResourceRooms([])
            #expect(coordinator.resourceRooms.sessions.first { $0.id == roomID }?.lastUserInteractionAt == base.addingTimeInterval(30))
        }
    }

    @Test("Terminal and resource interaction filters exclude passive focus, scroll, and read-only operations")
    func userInteractionClassificationFilters() {
        // Real terminal editing/navigation commands count as user interaction.
        #expect(TmuxCommandExecutor.isUserInteraction(.sendKeystroke(.init([.text("a")]))))
        #expect(TmuxCommandExecutor.isUserInteraction(.pasteTerminalText(.init(text: "hello"))))
        #expect(TmuxCommandExecutor.isUserInteraction(.sendRawInput(.init(data: Data("ls\n".utf8)))))
        #expect(TmuxCommandExecutor.isUserInteraction(.sendRawInput(.init(data: Data("\u{1b}[<0;10;5M".utf8))))) // mouse click
        #expect(TmuxCommandExecutor.isUserInteraction(.cancelOperation))
        #expect(TmuxCommandExecutor.isUserInteraction(.splitTmuxPane(.init(direction: .horizontal))))
        #expect(TmuxCommandExecutor.isUserInteraction(.selectTmuxPane))
        #expect(TmuxCommandExecutor.isUserInteraction(.selectTmuxWindow))
        #expect(TmuxCommandExecutor.isUserInteraction(.resizeTmuxPane(.init(width: 120, height: 40, userInitiated: true))))

        // Passive focus reports, scroll wheel, mouse hover, empty input, automatic resize, and probes do NOT count.
        #expect(!TmuxCommandExecutor.isUserInteraction(.sendKeystroke(.init([]))))
        #expect(!TmuxCommandExecutor.isUserInteraction(.pasteTerminalText(.init(text: ""))))
        #expect(!TmuxCommandExecutor.isUserInteraction(.sendRawInput(.init(data: Data("\u{1b}[I".utf8))))) // focus in
        #expect(!TmuxCommandExecutor.isUserInteraction(.sendRawInput(.init(data: Data("\u{1b}[O".utf8))))) // focus out
        #expect(!TmuxCommandExecutor.isUserInteraction(.sendRawInput(.init(data: Data("\u{1b}[<64;10;5M".utf8))))) // wheel up
        #expect(!TmuxCommandExecutor.isUserInteraction(.sendRawInput(.init(data: Data("\u{1b}[<35;10;5M".utf8))))) // mouse move
        #expect(!TmuxCommandExecutor.isUserInteraction(.resizeTmuxPane(.init(width: 120, height: 40, userInitiated: false))))
        #expect(!TmuxCommandExecutor.isUserInteraction(.startTerminalStream(.init(leaseId: UUID()))))
        #expect(!TmuxCommandExecutor.isUserInteraction(.stopTerminalStream(.init(leaseId: UUID()))))
        #expect(!TmuxCommandExecutor.isUserInteraction(.expandCodexQuestions(.init(expectedCount: 1, expectedQuestionID: "q1"))))

        // Resource operation predicates separate user mutations from passive frame/list/release operations.
        #expect(AppCoordinator.isBrowserUserInteraction(.navigate("https://example.com")))
        #expect(AppCoordinator.isBrowserUserInteraction(.text("hi")))
        #expect(AppCoordinator.isBrowserUserInteraction(.pointer(.init(.down, x: 10, y: 10, button: .left))))
        #expect(!AppCoordinator.isBrowserUserInteraction(.takeControl))
        #expect(!AppCoordinator.isBrowserUserInteraction(.pointer(.init(.move, x: 10, y: 10))))
        #expect(!AppCoordinator.isBrowserUserInteraction(.pointer(.init(.scroll, x: 10, y: 10, deltaY: 20))))
        #expect(!AppCoordinator.isBrowserUserInteraction(.pointer(.init(.up, x: 10, y: 10, button: .left))))
        #expect(!AppCoordinator.isBrowserUserInteraction(.frame))
        #expect(!AppCoordinator.isBrowserUserInteraction(.releaseControl))
        #expect(!AppCoordinator.isBrowserUserInteraction(.fit(width: 800, height: 600)))

        #expect(AppCoordinator.isSimulatorUserInteraction(.takeControl))
        #expect(AppCoordinator.isSimulatorUserInteraction(.copy))
        #expect(!AppCoordinator.isSimulatorUserInteraction(.releaseControl))
        #expect(!AppCoordinator.isSimulatorUserInteraction(.readClipboard))

        #expect(AppCoordinator.isFileBrowserUserInteraction(.saveMarkdown(path: "/tmp/a.md", revision: "1", data: Data())))
        #expect(AppCoordinator.isFileBrowserUserInteraction(.upload(.finish(id: UUID(), sha256: "abc"))))
        #expect(AppCoordinator.isFileBrowserUserInteraction(.tabs(.open(sessionName: "dev", new: false))))
        #expect(!AppCoordinator.isFileBrowserUserInteraction(.upload(.begin(id: UUID(), directory: "/tmp", name: "a.txt", size: 4))))
        #expect(!AppCoordinator.isFileBrowserUserInteraction(.upload(.append(id: UUID(), offset: 0, data: Data("test".utf8)))))
        #expect(!AppCoordinator.isFileBrowserUserInteraction(.upload(.cancel(id: UUID()))))
        #expect(!AppCoordinator.isFileBrowserUserInteraction(.list(path: "/tmp", offset: 0, includeHidden: false)))
        #expect(!AppCoordinator.isFileBrowserUserInteraction(.read(path: "/tmp/a.md", offset: 0, revision: "1")))
    }

    @MainActor
    @Test("Linked pane changing session ownership never leaks prior room interaction timestamp into the new room (P2-01)")
    func linkedPaneSessionChangeIsolatesInteractionHistory() {
        let prefs = PreferencesService.inMemory()
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let sessionA = UUID()
        let sessionB = UUID()
        let sharedWindowID = UUID()
        let sharedPaneUUID = UUID()
        let preIdentitySession = UUID()

        withDependencies {
            $0[PreferencesService.self] = prefs
        } operation: {
            let tmux = TmuxService()
            let manager = MirrorWindowManager(
                settings: AppSettings(),
                tmuxService: tmux,
                paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                editorSessionManager: EditorSessionManager()
            )

            // Room A has an interaction on shared physical pane `%5`.
            let paneInA = PaneInfo(
                paneId: "%5", target: "roomA:0.0", sessionName: "roomA",
                windowIndex: 0, tmuxWindowId: "@5", paneIndex: 0, command: "zsh", currentPath: "/tmp/a",
                width: 80, height: 24, isActive: true, isWindowActive: true,
                workspaceIdentity: .init(serverID: "srv", sessionID: sessionA, windowID: sharedWindowID, paneID: sharedPaneUUID)
            )
            // Control: pane with no identity yet interacts before identity assignment.
            let preIdentityPane = PaneInfo(
                paneId: "%8", target: "pre:0.0", sessionName: "pre",
                windowIndex: 0, tmuxWindowId: "@8", paneIndex: 0, command: "zsh", currentPath: "/tmp/pre",
                width: 80, height: 24, isActive: true, isWindowActive: true
            )
            manager.updatePaneStates(from: [paneInA, preIdentityPane])
            #expect(manager.recordUserInteraction(paneID: "%5", at: base.addingTimeInterval(100)))
            #expect(manager.recordUserInteraction(paneID: "%8", at: base.addingTimeInterval(110)))

            // Now tmux unlinks `%5` from roomA so it is owned by untouched roomB (same physical paneID, new sessionID).
            // Simultaneously, `%8` receives its first durable identity for `"pre"`.
            let paneInB = PaneInfo(
                paneId: "%5", target: "roomB:0.0", sessionName: "roomB",
                windowIndex: 0, tmuxWindowId: "@5", paneIndex: 0, command: "zsh", currentPath: "/tmp/a",
                width: 80, height: 24, isActive: true, isWindowActive: true,
                workspaceIdentity: .init(serverID: "srv", sessionID: sessionB, windowID: sharedWindowID, paneID: sharedPaneUUID)
            )
            let preWithIdentity = PaneInfo(
                paneId: "%8", target: "pre:0.0", sessionName: "pre",
                windowIndex: 0, tmuxWindowId: "@8", paneIndex: 0, command: "zsh", currentPath: "/tmp/pre",
                width: 80, height: 24, isActive: true, isWindowActive: true,
                workspaceIdentity: .init(serverID: "srv", sessionID: preIdentitySession, windowID: UUID(), paneID: UUID())
            )
            manager.updatePaneStates(from: [paneInB, preWithIdentity])

            // Room B must remain untouched (nil), NOT inherit Room A's timestamp.
            #expect(manager.paneStates["%5"]?.lastUserInteractionAt == nil)
            #expect(manager.lastUserInteraction(forSessionID: sessionB) == nil)
            // Room A keeps its persisted record; pre-identity room migrated cleanly on first identity assignment.
            #expect(manager.lastUserInteraction(forSessionID: sessionA) == base.addingTimeInterval(100))
            #expect(manager.paneStates["%8"]?.lastUserInteractionAt == base.addingTimeInterval(110))
            #expect(manager.lastUserInteraction(forSessionID: preIdentitySession) == base.addingTimeInterval(110))
        }

        // Reloading after Host restart confirms Room B was never persisted with Room A's interaction time.
        withDependencies {
            $0[PreferencesService.self] = prefs
        } operation: {
            let tmux = TmuxService()
            let reloaded = MirrorWindowManager(
                settings: AppSettings(),
                tmuxService: tmux,
                paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                editorSessionManager: EditorSessionManager()
            )
            #expect(reloaded.lastUserInteraction(forSessionID: sessionB) == nil)
            #expect(reloaded.lastUserInteraction(forSessionID: sessionA) == base.addingTimeInterval(100))
            #expect(reloaded.lastUserInteraction(forSessionID: preIdentitySession) == base.addingTimeInterval(110))
        }
    }

    @MainActor
    @Test("Window-level remote commands (selectTmuxWindow, resizeTmuxPane) record room interaction via live tmux target resolution (P2-03, P2-09)")
    func windowTargetUserInteractionResolution() async {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        var now = base
        let devSessionID = UUID()
        let orbieSessionID = UUID()
        let orbieHostID = UUID()
        let devIdentity = WorkspacePaneIdentity(serverID: "100:200", sessionID: devSessionID, windowID: UUID(), paneID: UUID())
        let staleIdentity = WorkspacePaneIdentity(serverID: "100:200", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let mismatchedPaneSameWindow = WorkspacePaneIdentity(
            serverID: "100:200",
            sessionID: devSessionID,
            windowID: devIdentity.windowID,
            paneID: UUID()
        )
        let shouldFailTmux = LockIsolated(false)

        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if shouldFailTmux.value {
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("can't find target\n".utf8))
                }
                if arguments.contains("if-shell") {
                    guard
                        let targetFlag = arguments.firstIndex(of: "-t"),
                        targetFlag + 2 < arguments.count else {
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("bad args".utf8))
                    }
                    let target = arguments[targetFlag + 1]
                    let condition = arguments[targetFlag + 2]
                    if target == "%99" {
                        return ProcessResult(
                            exitCode: 0,
                            stdout: Data("orbie\u{1F}\(orbieSessionID.uuidString)\u{1F}\(orbieHostID.uuidString)\n".utf8),
                            stderr: Data()
                        )
                    }
                    let paneMatched = condition.contains(devIdentity.paneID.uuidString)
                    let windowMatched = condition.contains(devIdentity.windowID.uuidString)
                    if (target == "%7" && paneMatched) || (target == "@4" && windowMatched) {
                        return ProcessResult(
                            exitCode: 0,
                            stdout: Data("dev\u{1F}\(devSessionID.uuidString)\u{1F}\n".utf8),
                            stderr: Data()
                        )
                    }
                    return ProcessResult(
                        exitCode: 0,
                        stdout: Data("\(WorkspaceTerminalInputGuard.rejection)\n".utf8),
                        stderr: Data()
                    )
                }
                if arguments.contains("display-message") {
                    guard let targetFlag = arguments.firstIndex(of: "-t"), targetFlag + 1 < arguments.count else {
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("bad args".utf8))
                    }
                    let target = arguments[targetFlag + 1]
                    if target == "@4" || target == "dev:2" || target == "%7" {
                        return ProcessResult(
                            exitCode: 0,
                            stdout: Data("dev\u{1F}\(devSessionID.uuidString)\u{1F}\n".utf8),
                            stderr: Data()
                        )
                    }
                }
                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("unhandled".utf8))
            }
        } operation: {
            let coordinator = AppCoordinator(settings: AppSettings())
            coordinator.windowManager.activityNow = { now }

            let pane = PaneInfo(
                paneId: "%7", target: "dev:2.0", sessionName: "dev",
                windowIndex: 2, tmuxWindowId: "@4", paneIndex: 0, command: "zsh", currentPath: "/tmp/dev",
                width: 80, height: 24, isActive: true, isWindowActive: true,
                workspaceIdentity: devIdentity
            )
            coordinator.windowManager.updatePaneStates(from: [pane])

            // 1. Stale/unknown workspace identity must NOT fall through and falsely credit the live room on `@4`.
            now = base.addingTimeInterval(10)
            await coordinator.recordTerminalTargetUserInteraction(target: "@4", expectedWorkspacePane: staleIdentity, scope: .window)
            #expect(coordinator.windowManager.paneStates["%7"]?.lastUserInteractionAt == nil)

            // 1b. Pane-scoped command with same sessionID & windowID but mismatched paneID must NOT credit the room.
            await coordinator.recordTerminalTargetUserInteraction(target: "%7", expectedWorkspacePane: mismatchedPaneSameWindow, scope: .pane)
            #expect(coordinator.windowManager.paneStates["%7"]?.lastUserInteractionAt == nil)

            // 1c. Orbie room ownership returned by tmux is filtered out.
            await coordinator.recordTerminalTargetUserInteraction(target: "%99", expectedWorkspacePane: devIdentity, scope: .pane)
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: orbieSessionID) == nil)

            // 1d. Failed live tmux query never falls back to potentially stale in-memory caches.
            shouldFailTmux.setValue(true)
            await coordinator.recordTerminalTargetUserInteraction(target: "%7", expectedWorkspacePane: devIdentity, scope: .pane)
            #expect(coordinator.windowManager.paneStates["%7"]?.lastUserInteractionAt == nil)
            shouldFailTmux.setValue(false)

            // 2. Modern Viewer window command (`@4` + verified window identity, even if captured paneID closed) records interaction.
            now = base.addingTimeInterval(20)
            await coordinator.recordTerminalTargetUserInteraction(target: "@4", expectedWorkspacePane: mismatchedPaneSameWindow, scope: .window)
            #expect(coordinator.windowManager.paneStates["%7"]?.lastUserInteractionAt == base.addingTimeInterval(20))

            // 3. Legacy Viewer window command (`@4` without identity) resolves via tmux display-message.
            now = base.addingTimeInterval(35)
            await coordinator.recordTerminalTargetUserInteraction(target: "@4", expectedWorkspacePane: nil, scope: .window)
            #expect(coordinator.windowManager.paneStates["%7"]?.lastUserInteractionAt == base.addingTimeInterval(35))

            // 4. Legacy Viewer `session:windowIndex` target resolves via tmux display-message.
            now = base.addingTimeInterval(50)
            await coordinator.recordTerminalTargetUserInteraction(target: "dev:2", expectedWorkspacePane: nil, scope: .window)
            #expect(coordinator.windowManager.paneStates["%7"]?.lastUserInteractionAt == base.addingTimeInterval(50))

            // 5. Direct pane ID target (`%7`) continues to work.
            now = base.addingTimeInterval(65)
            await coordinator.recordTerminalTargetUserInteraction(target: "%7", expectedWorkspacePane: nil, scope: .pane)
            #expect(coordinator.windowManager.paneStates["%7"]?.lastUserInteractionAt == base.addingTimeInterval(65))
        }
    }

    @MainActor
    @Test("TmuxCommandExecutor forwards window targets and identity on selectTmuxWindow and resizeTmuxPane (P2-03)")
    func tmuxCommandExecutorWindowInteractionEndToEnd() async throws {
        guard let tmuxPath = TmuxBinaryLocator.liveValue.find() else { return }
        let tempDir = URL(fileURLWithPath: "/tmp/cx-win-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let socketPath = tempDir.appendingPathComponent("tmux.sock").path
        defer {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmuxPath)
            process.arguments = ["-S", socketPath, "kill-server"]
            try? process.run()
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let base = Date(timeIntervalSince1970: 1_760_000_000)
        var now = base

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .liveValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = tmuxPath
            settings.tmuxSocket = socketPath
            let coordinator = AppCoordinator(settings: settings)
            coordinator.windowManager.activityNow = { now }

            let created = try await coordinator.tmuxService.createSession(
                baseName: "win-act",
                width: 100,
                height: 30,
                workingDirectory: tempDir.path
            )
            let panes = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: panes)
            let pane = try #require(panes.first(where: { $0.paneId == created.paneId }))
            let windowID = try #require(pane.tmuxWindowId)

            let callbacks = LockIsolated<[(String, WorkspacePaneIdentity?, WorkspaceTerminalInputGuard.Scope)]>([])
            let executor = TmuxCommandExecutor(
                tmuxService: coordinator.tmuxService,
                didFit: { _ in },
                onPaneUserInteraction: { target, identity, scope in
                    callbacks.withValue { $0.append((target, identity, scope)) }
                },
                sendRawInputIfConnected: { _, _, _ in false }
            )

            // 1. selectTmuxWindow with window ID (`@0`) and expectedWorkspacePane:
            now = base.addingTimeInterval(20)
            let selectResp = await executor.execute(CommandMessage(
                paneId: windowID,
                command: .selectTmuxWindow,
                expectedWorkspacePane: pane.workspaceIdentity
            ))
            #expect(selectResp.success)
            let selectCallback = try #require(callbacks.value.last)
            #expect(selectCallback.0 == windowID)
            #expect(selectCallback.1 == pane.workspaceIdentity)
            #expect(selectCallback.2 == .window)
            await coordinator.recordTerminalTargetUserInteraction(
                target: selectCallback.0,
                expectedWorkspacePane: selectCallback.1,
                scope: selectCallback.2
            )
            #expect(coordinator.windowManager.paneStates[pane.paneId]?.lastUserInteractionAt == base.addingTimeInterval(20))

            // 2. resizeTmuxPane (userInitiated: true) via executeTerminal with window ID (`@0`):
            now = base.addingTimeInterval(40)
            let fitResult = await executor.executeTerminal(CommandMessage(
                paneId: windowID,
                command: .resizeTmuxPane(.init(width: 110, height: 32, userInitiated: true)),
                expectedWorkspacePane: pane.workspaceIdentity
            ))
            #expect(fitResult.response.success)
            let fitCallback = try #require(callbacks.value.last)
            #expect(fitCallback.0 == windowID)
            #expect(fitCallback.1 == pane.workspaceIdentity)
            #expect(fitCallback.2 == .window)
            await coordinator.recordTerminalTargetUserInteraction(
                target: fitCallback.0,
                expectedWorkspacePane: fitCallback.1,
                scope: fitCallback.2
            )
            #expect(coordinator.windowManager.paneStates[pane.paneId]?.lastUserInteractionAt == base.addingTimeInterval(40))
        }
    }

    @MainActor
    @Test("Moved window commands before and after pane refresh credit the destination room, never the original room (P2-09)")
    func movedWindowPreMoveBindingCreditsDestinationRoom() async throws {
        guard let tmuxPath = TmuxBinaryLocator.liveValue.find() else { return }
        let tempDir = URL(fileURLWithPath: "/tmp/cx-move-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let socketPath = tempDir.appendingPathComponent("tmux.sock").path
        defer {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmuxPath)
            process.arguments = ["-S", socketPath, "kill-server"]
            try? process.run()
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let prefs = PreferencesService.inMemory()
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        var now = base

        try await withDependencies {
            $0[PreferencesService.self] = prefs
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .liveValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = tmuxPath
            settings.tmuxSocket = socketPath
            let coordinator = AppCoordinator(settings: settings)
            coordinator.windowManager.activityNow = { now }

            // Create Room A with two windows and untouched Room B.
            let roomA = try await coordinator.tmuxService.createSession(
                baseName: "roomA",
                width: 100,
                height: 30,
                workingDirectory: tempDir.path
            )
            let movedCreatedPaneID = try await coordinator.tmuxService.newWindow(
                sessionName: roomA.sessionName,
                workingDirectory: tempDir.path
            )
            let roomB = try await coordinator.tmuxService.createSession(
                baseName: "roomB",
                width: 100,
                height: 30,
                workingDirectory: tempDir.path
            )

            let beforeMovePanes = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: beforeMovePanes)
            let stayingAPane = try #require(beforeMovePanes.first(where: { $0.paneId == roomA.paneId }))
            let movingPaneBefore = try #require(beforeMovePanes.first(where: { $0.paneId == movedCreatedPaneID }))
            let roomBBasePane = try #require(beforeMovePanes.first(where: { $0.paneId == roomB.paneId }))

            let preMoveIdentity = try #require(movingPaneBefore.workspaceIdentity)
            let stayingAIdentity = try #require(stayingAPane.workspaceIdentity)
            let roomBSessionID = try #require(roomBBasePane.workspaceIdentity?.sessionID)
            let movedWindowID = try #require(movingPaneBefore.tmuxWindowId)
            #expect(preMoveIdentity.sessionID == stayingAIdentity.sessionID)
            #expect(preMoveIdentity.sessionID != roomBSessionID)

            // Move the second window from Room A to Room B while preserving physical window/pane UUIDs.
            // Deliberately do NOT call `refreshPanes()` or `updatePaneStates(from:)` yet!
            let moveProc = Process()
            moveProc.executableURL = URL(fileURLWithPath: tmuxPath)
            moveProc.arguments = ["-S", socketPath, "move-window", "-s", movedWindowID, "-t", "\(roomB.sessionName):"]
            try moveProc.run()
            moveProc.waitUntilExit()
            try #require(moveProc.terminationStatus == 0)

            // Confirm Host caches are still stale and attribute the moved pane to Room A.
            #expect(coordinator.tmuxService.panes.first(where: { $0.paneId == movedCreatedPaneID })?.sessionName == roomA.sessionName)
            #expect(coordinator.windowManager.paneStates[movedCreatedPaneID]?.sessionName == roomA.sessionName)

            let scheduled = LockIsolated<[Task<Void, Never>]>([])
            let executor = TmuxCommandExecutor(
                tmuxService: coordinator.tmuxService,
                didFit: { _ in },
                onPaneUserInteraction: { [weak coordinator] target, identity, scope in
                    let hop = Task { @MainActor [weak coordinator] in
                        guard let coordinator else { return }
                        await coordinator.scheduleTerminalTargetUserInteraction(
                            target: target,
                            expectedWorkspacePane: identity,
                            scope: scope
                        ).value
                    }
                    scheduled.withValue { $0.append(hop) }
                },
                sendRawInputIfConnected: { _, _, _ in false }
            )

            func drainScheduledInteractions() async {
                let tasks = scheduled.withValue { current -> [Task<Void, Never>] in
                    let copy = current
                    current.removeAll()
                    return copy
                }
                for task in tasks {
                    await task.value
                }
            }

            // 1. Pre-refresh queued Viewer keystroke carrying pre-move identity (stale sessionID == roomA):
            //    must credit roomB only even while `panes` and `paneStates` still point at roomA.
            now = base.addingTimeInterval(20)
            let keyResp = await executor.execute(CommandMessage(
                paneId: movedCreatedPaneID,
                command: .sendKeystroke(.init([.text("a")])),
                expectedWorkspacePane: preMoveIdentity
            ))
            #expect(keyResp.success)
            await drainScheduledInteractions()
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: roomBSessionID) == base.addingTimeInterval(20))
            #expect(coordinator.windowManager.paneStates[roomB.paneId]?.lastUserInteractionAt == base.addingTimeInterval(20))
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: stayingAIdentity.sessionID) == nil)
            #expect(coordinator.windowManager.paneStates[roomA.paneId]?.lastUserInteractionAt == nil)

            // 2. Pre-refresh queued Viewer selectTmuxWindow carrying pre-move identity:
            now = base.addingTimeInterval(40)
            let selectResp = await executor.execute(CommandMessage(
                paneId: movedWindowID,
                command: .selectTmuxWindow,
                expectedWorkspacePane: preMoveIdentity
            ))
            #expect(selectResp.success)
            await drainScheduledInteractions()
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: roomBSessionID) == base.addingTimeInterval(40))
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: stayingAIdentity.sessionID) == nil)

            // 3. Pre-refresh queued Viewer resizeTmuxPane (userInitiated) carrying pre-move identity:
            now = base.addingTimeInterval(60)
            let fitResult = await executor.executeTerminal(CommandMessage(
                paneId: movedWindowID,
                command: .resizeTmuxPane(.init(width: 112, height: 34, userInitiated: true)),
                expectedWorkspacePane: preMoveIdentity
            ))
            #expect(fitResult.response.success)
            await drainScheduledInteractions()
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: roomBSessionID) == base.addingTimeInterval(60))
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: stayingAIdentity.sessionID) == nil)

            // 4. Refresh panes after the pre-refresh commands and verify persisted ownership survives Host reload.
            let afterMovePanes = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: afterMovePanes)
            let movedPaneAfter = try #require(afterMovePanes.first(where: { $0.paneId == movedCreatedPaneID }))
            let postMoveIdentity = try #require(movedPaneAfter.workspaceIdentity)
            #expect(movedPaneAfter.sessionName == roomB.sessionName)
            #expect(postMoveIdentity.sessionID == roomBSessionID)
            #expect(coordinator.windowManager.paneStates[movedCreatedPaneID]?.lastUserInteractionAt == base.addingTimeInterval(60))
            #expect(coordinator.windowManager.paneStates[roomA.paneId]?.lastUserInteractionAt == nil)

            let reloadedManager = MirrorWindowManager(
                settings: settings,
                tmuxService: coordinator.tmuxService,
                paneStreamManager: coordinator.paneStreamManager,
                editorSessionManager: coordinator.editorSessionManager
            )
            #expect(reloadedManager.lastUserInteraction(forSessionID: roomBSessionID) == base.addingTimeInterval(60))
            #expect(reloadedManager.lastUserInteraction(forSessionID: stayingAIdentity.sessionID) == nil)

            // 5. Post-refresh keystroke with pre-move binding continues to credit roomB only.
            now = base.addingTimeInterval(80)
            let postRefreshKeyResp = await executor.execute(CommandMessage(
                paneId: movedCreatedPaneID,
                command: .sendKeystroke(.init([.text("c")])),
                expectedWorkspacePane: preMoveIdentity
            ))
            #expect(postRefreshKeyResp.success)
            await drainScheduledInteractions()
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: roomBSessionID) == base.addingTimeInterval(80))
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: stayingAIdentity.sessionID) == nil)

            // 6. Control: completely replaced pane/window identity (even with roomA's sessionID) is rejected and updates neither room.
            now = base.addingTimeInterval(100)
            let replacedIdentity = WorkspacePaneIdentity(
                serverID: preMoveIdentity.serverID,
                sessionID: stayingAIdentity.sessionID,
                windowID: UUID(),
                paneID: UUID()
            )
            await coordinator.recordTerminalTargetUserInteraction(
                target: movedCreatedPaneID,
                expectedWorkspacePane: replacedIdentity,
                scope: .pane
            )
            await coordinator.recordTerminalTargetUserInteraction(
                target: movedWindowID,
                expectedWorkspacePane: replacedIdentity,
                scope: .window
            )
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: roomBSessionID) == base.addingTimeInterval(80))
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: stayingAIdentity.sessionID) == nil)

            // 7. Control: operating on Room A's own surviving pane still credits Room A normally.
            now = base.addingTimeInterval(120)
            let roomAResp = await executor.execute(CommandMessage(
                paneId: roomA.paneId,
                command: .sendKeystroke(.init([.text("b")])),
                expectedWorkspacePane: stayingAIdentity
            ))
            #expect(roomAResp.success)
            await drainScheduledInteractions()
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: stayingAIdentity.sessionID) == base.addingTimeInterval(120))
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: roomBSessionID) == base.addingTimeInterval(80))
        }
    }

    @MainActor
    @Test("Mac local Note paste and pane splits before pane refresh credit the destination room, never the original room (P2-09)")
    func movedWindowMacLocalNotePasteAndSplitCreditDestinationRoom() async throws {
        guard let tmuxPath = TmuxBinaryLocator.liveValue.find() else { return }
        let tempDir = URL(fileURLWithPath: "/tmp/cx-local-move-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let socketPath = tempDir.appendingPathComponent("tmux.sock").path
        defer {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmuxPath)
            process.arguments = ["-S", socketPath, "kill-server"]
            try? process.run()
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let prefs = PreferencesService.inMemory()
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        var now = base

        try await withDependencies {
            $0[PreferencesService.self] = prefs
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .liveValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomNotePasteClient.self] = .liveValue
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = tmuxPath
            settings.tmuxSocket = socketPath
            let coordinator = AppCoordinator(settings: settings)
            coordinator.windowManager.activityNow = { now }

            let roomA = try await coordinator.tmuxService.createSession(
                baseName: "roomA",
                width: 100,
                height: 30,
                workingDirectory: tempDir.path
            )
            let movedCreatedPaneID = try await coordinator.tmuxService.newWindow(
                sessionName: roomA.sessionName,
                workingDirectory: tempDir.path
            )
            let roomB = try await coordinator.tmuxService.createSession(
                baseName: "roomB",
                width: 100,
                height: 30,
                workingDirectory: tempDir.path
            )

            let beforeMovePanes = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: beforeMovePanes)
            let stayingAPane = try #require(beforeMovePanes.first(where: { $0.paneId == roomA.paneId }))
            let movingPaneBefore = try #require(beforeMovePanes.first(where: { $0.paneId == movedCreatedPaneID }))
            let roomBBasePane = try #require(beforeMovePanes.first(where: { $0.paneId == roomB.paneId }))
            let stalePaneState = try #require(coordinator.windowManager.paneStates[movedCreatedPaneID])

            let preMoveIdentity = try #require(stalePaneState.workspaceIdentity)
            let stayingAIdentity = try #require(stayingAPane.workspaceIdentity)
            let roomBSessionID = try #require(roomBBasePane.workspaceIdentity?.sessionID)
            let movedWindowID = try #require(movingPaneBefore.tmuxWindowId)

            // Move the second window from Room A to Room B without refreshing Host caches.
            let moveProc = Process()
            moveProc.executableURL = URL(fileURLWithPath: tmuxPath)
            moveProc.arguments = ["-S", socketPath, "move-window", "-s", movedWindowID, "-t", "\(roomB.sessionName):"]
            try moveProc.run()
            moveProc.waitUntilExit()
            try #require(moveProc.terminationStatus == 0)

            // Verify Host caches are still stale and point the moved pane at Room A.
            #expect(coordinator.tmuxService.panes.first(where: { $0.paneId == movedCreatedPaneID })?.sessionName == roomA.sessionName)
            #expect(coordinator.windowManager.paneStates[movedCreatedPaneID]?.sessionName == roomA.sessionName)

            // 1. Mac local Note paste via TerminalContainerView.Coordinator + WindowPaneLayoutView callback wiring:
            now = base.addingTimeInterval(20)
            let noteInteractionTask = LockIsolated<Task<Void, Never>?>(nil)
            let terminalCoordinator = TerminalContainerView.Coordinator()
            defer { terminalCoordinator.stop() }
            terminalCoordinator.start(
                paneState: stalePaneState,
                tmuxService: coordinator.tmuxService,
                paneStreamManager: coordinator.paneStreamManager,
                settings: settings,
                onStateChange: nil,
                onTitleChange: nil,
                onUserInteraction: { paneID, expectedWorkspacePane in
                    let task = coordinator.scheduleTerminalTargetUserInteraction(
                        target: paneID,
                        expectedWorkspacePane: expectedWorkspacePane,
                        scope: .pane
                    )
                    noteInteractionTask.setValue(task)
                }
            )
            let notePaste = try #require(terminalCoordinator.terminalView.onNotePaste)
            notePaste(RoomNoteContent(blocks: [.text("local-note-p209")]))
            for _ in 0..<200 where noteInteractionTask.value == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            let pastedTask = try #require(noteInteractionTask.value)
            await pastedTask.value

            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: roomBSessionID) == base.addingTimeInterval(20))
            #expect(coordinator.windowManager.paneStates[roomB.paneId]?.lastUserInteractionAt == base.addingTimeInterval(20))
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: stayingAIdentity.sessionID) == nil)
            #expect(coordinator.windowManager.paneStates[roomA.paneId]?.lastUserInteractionAt == nil)

            // 2. Mac floating PaneSplitButtons split (still BEFORE pane refresh):
            now = base.addingTimeInterval(40)
            let splitPaneID = try await coordinator.tmuxService.splitPane(
                stalePaneState.paneId,
                horizontal: true,
                expectedWorkspacePane: preMoveIdentity
            )
            #expect(!splitPaneID.isEmpty)
            await coordinator.scheduleTerminalTargetUserInteraction(
                target: stalePaneState.paneId,
                expectedWorkspacePane: preMoveIdentity,
                scope: .pane
            ).value
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: roomBSessionID) == base.addingTimeInterval(40))
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: stayingAIdentity.sessionID) == nil)

            // 3. Mac menu/shortcut split (`createTerminalBelow` with stale `target.workspacePane` after refresh):
            now = base.addingTimeInterval(60)
            let belowPaneID = try await coordinator.tmuxService.splitPane(
                stalePaneState.paneId,
                horizontal: false,
                sizeFraction: 1.0 / 6.0,
                expectedWorkspacePane: preMoveIdentity
            )
            let afterMovePanes = await coordinator.tmuxService.refreshPanes()
            coordinator.windowManager.updatePaneStates(from: afterMovePanes)
            #expect(afterMovePanes.first(where: { $0.paneId == splitPaneID })?.sessionName == roomB.sessionName)
            #expect(afterMovePanes.first(where: { $0.paneId == belowPaneID })?.sessionName == roomB.sessionName)
            await coordinator.scheduleTerminalTargetUserInteraction(
                target: stalePaneState.paneId,
                expectedWorkspacePane: preMoveIdentity,
                scope: .pane
            ).value
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: roomBSessionID) == base.addingTimeInterval(60))
            #expect(coordinator.windowManager.paneStates[movedCreatedPaneID]?.lastUserInteractionAt == base.addingTimeInterval(60))
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: stayingAIdentity.sessionID) == nil)
            #expect(coordinator.windowManager.paneStates[roomA.paneId]?.lastUserInteractionAt == nil)

            // 4. Reload persisted store to confirm Room A stayed unpolluted across Host restart.
            let reloadedManager = MirrorWindowManager(
                settings: settings,
                tmuxService: coordinator.tmuxService,
                paneStreamManager: coordinator.paneStreamManager,
                editorSessionManager: coordinator.editorSessionManager
            )
            #expect(reloadedManager.lastUserInteraction(forSessionID: roomBSessionID) == base.addingTimeInterval(60))
            #expect(reloadedManager.lastUserInteraction(forSessionID: stayingAIdentity.sessionID) == nil)

            // 5. Control: splitting Room A's own unmoved pane still credits Room A normally.
            now = base.addingTimeInterval(80)
            _ = try await coordinator.tmuxService.splitPane(
                roomA.paneId,
                horizontal: true,
                expectedWorkspacePane: stayingAIdentity
            )
            await coordinator.scheduleTerminalTargetUserInteraction(
                target: roomA.paneId,
                expectedWorkspacePane: stayingAIdentity,
                scope: .pane
            ).value
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: stayingAIdentity.sessionID) == base.addingTimeInterval(80))
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: roomBSessionID) == base.addingTimeInterval(60))
        }
    }

    @MainActor
    @Test("Mac local Note mutations record room interaction while reads stay silent (P2-04)")
    func localRoomNoteMutationRecordsInteraction() async throws {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        var now = base
        let roomID = UUID()
        let noteID = UUID()

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.date = .constant(base)
        } operation: {
            let coordinator = AppCoordinator(settings: AppSettings())
            coordinator.windowManager.activityNow = { now }
            let room = ResourceRoom(id: roomID, name: "notes-room", directory: "/tmp")
            coordinator.resourceRooms.restore([room])
            _ = try coordinator.hostFileTabs.open(session: room, directory: "/tmp")
            coordinator.refreshResourceRooms()

            let access = coordinator.roomNotesAccess(for: RoomNoteScope(hostID: nil, roomID: roomID))

            // Read-only list must not record interaction.
            now = base.addingTimeInterval(10)
            _ = try await access.load(.list)
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: roomID) == nil)

            // Saving a local note via `update` records interaction on the owning room.
            now = base.addingTimeInterval(25)
            _ = try await access.update(.save(id: noteID, text: "Plan A note", expectedText: nil), [])
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: roomID) == base.addingTimeInterval(25))
            #expect(coordinator.resourceRooms.sessions.first { $0.id == roomID }?.lastUserInteractionAt == base.addingTimeInterval(25))

            // Completing a local note via `perform` after cooldown updates the timestamp again.
            now = base.addingTimeInterval(45)
            _ = try await access.perform(.setCompleted(id: noteID, completed: true))
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: roomID) == base.addingTimeInterval(45))
        }
    }

    @MainActor
    @Test("Independent Files Markdown save and verified resourceSessionID/paneID interaction recording (P2-06, P2-07)")
    func independentFilesInteractionRecording() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/cx-files-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let mdFile = tempDir.appendingPathComponent("note.md")
        try Data("# initial\n".utf8).write(to: mdFile)

        let base = Date(timeIntervalSince1970: 1_760_000_000)
        var now = base
        let resourceRoomID = UUID()
        let terminalSessionID = UUID()
        let closedRoomID = UUID()

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .liveValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[FileBrowserClient.self] = .liveValue
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = AppCoordinator(settings: AppSettings())
            coordinator.windowManager.activityNow = { now }

            let docsRoom = ResourceRoom(id: resourceRoomID, name: "docs-only", directory: tempDir.path)
            coordinator.resourceRooms.restore([docsRoom])
            _ = try coordinator.hostFileTabs.open(session: docsRoom, directory: tempDir.path)
            coordinator.refreshResourceRooms()

            let termPane = PaneInfo(
                paneId: "%3", target: "code:0.0", sessionName: "code",
                windowIndex: 0, tmuxWindowId: "@3", paneIndex: 0, command: "zsh", currentPath: tempDir.path,
                width: 80, height: 24, isActive: true, isWindowActive: true,
                workspaceIdentity: .init(serverID: "srv", sessionID: terminalSessionID, windowID: UUID(), paneID: UUID())
            )
            coordinator.windowManager.updatePaneStates(from: [termPane])

            // 1. Local independent Files tab (paneID == nil, resourceSessionID == resourceRoomID):
            let localSource = FileBrowserSource.local(
                paneID: nil,
                tmux: coordinator.tmuxService,
                windows: coordinator.windowManager
            ) { operation in
                guard AppCoordinator.isFileBrowserUserInteraction(operation) else { return }
                coordinator.recordFileBrowserUserInteraction(
                    paneID: nil,
                    resourceSessionID: resourceRoomID
                )
            }

            // Reading file info does NOT record interaction.
            now = base.addingTimeInterval(10)
            guard case let .info(entry) = try await localSource.request(.info(path: mdFile.path)) else {
                Issue.record("Expected file info response")
                return
            }
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: resourceRoomID) == nil)

            // Saving Markdown updates the pure resource room's lastUserInteractionAt.
            now = base.addingTimeInterval(25)
            _ = try await localSource.request(.saveMarkdown(
                path: entry.path,
                revision: entry.revision,
                data: Data("# updated\n".utf8)
            ))
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: resourceRoomID) == base.addingTimeInterval(25))
            #expect(coordinator.resourceRooms.sessions.first { $0.id == resourceRoomID }?.lastUserInteractionAt == base.addingTimeInterval(25))

            // 2. Remote/upload interaction attribution rejects unknown/closed resourceSessionIDs.
            now = base.addingTimeInterval(40)
            coordinator.recordFileBrowserUserInteraction(paneID: "", resourceSessionID: closedRoomID)
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: closedRoomID) == nil)

            // 3. Remote/upload finish with live resourceSessionID and empty paneID credits the resource room.
            now = base.addingTimeInterval(55)
            coordinator.recordFileBrowserUserInteraction(paneID: "", resourceSessionID: resourceRoomID)
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: resourceRoomID) == base.addingTimeInterval(55))

            // 4. Legacy Viewer upload/save with paneID and nil resourceSessionID still credits the pane's room.
            now = base.addingTimeInterval(70)
            coordinator.recordFileBrowserUserInteraction(paneID: "%3", resourceSessionID: nil)
            #expect(coordinator.windowManager.paneStates["%3"]?.lastUserInteractionAt == base.addingTimeInterval(70))
        }
    }

    @MainActor
    @Test("Mac Room tab browsing updates only per-pane recency and HostRoomStateSnapshot overlays cooldown timestamps (F03/F07)")
    func macTabBrowsingAndSnapshotPaneInteractionOverlay() {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator(settings: AppSettings())
            let base = Date(timeIntervalSince1970: 1_760_000_500)
            var now = base
            coordinator.windowManager.activityNow = { now }
            coordinator.windowManager.activitySleep = { _ in try await Task.sleep(for: .seconds(3_600)) }

            let sessionID = UUID()
            let paneUUID1 = UUID()
            let paneUUID2 = UUID()
            let pane1 = PaneInfo(
                paneId: "%1", target: "ctrlx:0.0", sessionName: "ctrlx",
                windowIndex: 0, paneIndex: 0, command: "codex", currentPath: "/tmp/ctrlx",
                width: 80, height: 24, isActive: true, isWindowActive: true,
                workspaceIdentity: .init(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: paneUUID1)
            )
            let pane2 = PaneInfo(
                paneId: "%2", target: "ctrlx:1.0", sessionName: "ctrlx",
                windowIndex: 1, paneIndex: 0, command: "codex", currentPath: "/tmp/ctrlx",
                width: 80, height: 24, isActive: true, isWindowActive: false,
                workspaceIdentity: .init(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: paneUUID2)
            )
            coordinator.windowManager.updatePaneStates(from: [pane1, pane2])

            // 1. Mac Room tab click (browsing) updates ONLY per-pane recency and leaves
            // session-level `lastUserInteractionAt` untouched (F03).
            now = base.addingTimeInterval(15)
            coordinator.recordLocalPaneBrowsingInteraction(paneID: "%2", paneUUID: paneUUID2)
            #expect(coordinator.windowManager.paneStates["%2"]?.lastPaneInteractionAtMs == 1_760_000_515_000)
            #expect(coordinator.windowManager.paneStates["%1"]?.lastUserInteractionAt == nil)
            #expect(coordinator.windowManager.paneStates["%2"]?.lastUserInteractionAt == nil)
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: sessionID) == nil)

            // 2. Real input on %1 updates both session and pane, then rapid typing 4s later
            // inside %1 (within 10s cooldown) is overlaid onto `HostRoomStateSnapshot.make` (F07).
            now = base.addingTimeInterval(30)
            #expect(coordinator.windowManager.recordUserInteraction(paneID: "%1", at: now))
            now = base.addingTimeInterval(34)
            #expect(!coordinator.windowManager.recordUserInteraction(paneID: "%1", at: now))

            let snapshot = HostRoomStateSnapshot.make(
                windowManager: coordinator.windowManager,
                editorManager: coordinator.editorSessionManager
            )
            #expect(snapshot["%1"]?.lastPaneInteractionAtMs == 1_760_000_534_000)
            #expect(snapshot["%1"]?.lastUserInteractionAt == base.addingTimeInterval(30))
        }
    }

    @MainActor
    @Test("Mac split focus records focused local Agent, queued probes keep event time, and window-scoped select never credits split sibling (F03/F07/F10)")
    func macSplitFocusQueuedProbeAndWindowScopeAttribution() async {
        let base = Date(timeIntervalSince1970: 1_760_000_600)
        var now = base
        let sessionID = UUID()
        let windowID = UUID()
        let paneUUID1 = UUID()
        let paneUUID2 = UUID()

        let probe1Entered = AsyncStream<Void>.makeStream()
        let releaseProbe1 = AsyncStream<Void>.makeStream()
        let probeCalls = LockIsolated(0)
        defer {
            probe1Entered.continuation.finish()
            releaseProbe1.continuation.finish()
        }

        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                guard arguments.contains("display-message") else {
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                let targetIndex = arguments.firstIndex(of: "-t").map { $0 + 1 }
                let target = targetIndex.flatMap { arguments.indices.contains($0) ? arguments[$0] : nil } ?? ""
                if target == "%1" {
                    let callNumber = probeCalls.withValue { count -> Int in
                        count += 1
                        return count
                    }
                    if callNumber == 1 {
                        probe1Entered.continuation.yield()
                        for await _ in releaseProbe1.stream {
                            break
                        }
                    }
                    let line = "ctrlx\u{1F}\(sessionID.uuidString)\u{1F}\u{1F}%1\u{1F}\(paneUUID1.uuidString)\n"
                    return ProcessResult(exitCode: 0, stdout: Data(line.utf8), stderr: Data())
                }
                // Window target `@1` returns tmux's active pane `%2` (pane B) in the shared split window.
                let line = "ctrlx\u{1F}\(sessionID.uuidString)\u{1F}\u{1F}%2\u{1F}\(paneUUID2.uuidString)\n"
                return ProcessResult(exitCode: 0, stdout: Data(line.utf8), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator(settings: AppSettings())
            coordinator.windowManager.activityNow = { now }
            coordinator.windowManager.activitySleep = { _ in try await Task.sleep(for: .seconds(3_600)) }

            let pane1 = PaneInfo(
                paneId: "%1", target: "ctrlx:0.0", sessionName: "ctrlx",
                windowIndex: 0, tmuxWindowId: "@1", paneIndex: 0, command: "codex", currentPath: "/tmp/ctrlx",
                width: 80, height: 24, isActive: false, isWindowActive: true,
                workspaceIdentity: .init(serverID: "srv", sessionID: sessionID, windowID: windowID, paneID: paneUUID1)
            )
            let pane2 = PaneInfo(
                paneId: "%2", target: "ctrlx:0.1", sessionName: "ctrlx",
                windowIndex: 0, tmuxWindowId: "@1", paneIndex: 1, command: "codex", currentPath: "/tmp/ctrlx",
                width: 80, height: 24, isActive: true, isWindowActive: true,
                workspaceIdentity: .init(serverID: "srv", sessionID: sessionID, windowID: windowID, paneID: paneUUID2)
            )
            coordinator.windowManager.updatePaneStates(from: [pane1, pane2])

            // 1. F10: Window-scoped `.selectTmuxWindow` targeting `@1` must update session-level
            // `lastUserInteractionAt` without crediting tmux's active pane `%2` in the split window.
            now = base.addingTimeInterval(1)
            await coordinator.recordTerminalTargetUserInteraction(target: "@1", scope: .window)
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: sessionID) == base.addingTimeInterval(1))
            #expect(coordinator.windowManager.lastPaneInteractionMs(forPaneUUID: paneUUID1) == nil)
            #expect(coordinator.windowManager.lastPaneInteractionMs(forPaneUUID: paneUUID2) == nil)

            // 2. F07: Queued second probe for `%1` at T+2.200s must keep its event timestamp (T+2.200s)
            // even though probe 1 finishes at T+2.400s after user clicked `%2` at T+2.300s.
            now = base.addingTimeInterval(2.100)
            let task = coordinator.scheduleTerminalTargetUserInteraction(target: "%1", scope: .pane)
            for await _ in probe1Entered.stream {
                break
            }
            now = base.addingTimeInterval(2.200)
            _ = coordinator.scheduleTerminalTargetUserInteraction(target: "%1", scope: .pane)

            // F03: Mac opens `%2` in right split at T+2.300s -> activeRoute becomes `%2`,
            // recording per-pane recency for `%2` without mutating session-level `lastUserInteractionAt`.
            let localHostID = UUID()
            let route1 = WorkspaceRoomPaneRoute(
                agentID: AgentID(hostID: localHostID, paneID: paneUUID1),
                host: .local,
                pairID: nil,
                hostID: localHostID,
                hostDisplayName: "This Mac",
                sessionName: "ctrlx",
                directorySessionID: sessionID,
                workingDirectory: "/tmp/ctrlx",
                windowStableID: "@1",
                tmuxPaneID: "%1",
                title: "A",
                isOnline: true
            )
            let route2 = WorkspaceRoomPaneRoute(
                agentID: AgentID(hostID: localHostID, paneID: paneUUID2),
                host: .local,
                pairID: nil,
                hostID: localHostID,
                hostDisplayName: "This Mac",
                sessionName: "ctrlx",
                directorySessionID: sessionID,
                workingDirectory: "/tmp/ctrlx",
                windowStableID: "@1",
                tmuxPaneID: "%2",
                title: "B",
                isOnline: true
            )
            let workbenchState = WorkspaceRoomWorkbenchState()
            workbenchState.select(route1.agentID)
            now = base.addingTimeInterval(2.300)
            workbenchState.toggleSplit(for: route2.agentID, in: [route1, route2])
            if let focused = workbenchState.activeRoute(in: [route1, route2]), let paneID = focused.tmuxPaneID {
                coordinator.recordLocalPaneBrowsingInteraction(paneID: paneID, paneUUID: focused.agentID.paneID)
            }
            #expect(workbenchState.activeRoute(in: [route1, route2])?.agentID == route2.agentID)
            #expect(coordinator.windowManager.lastPaneInteractionMs(forPaneUUID: paneUUID2) == 1_760_000_602_300)
            #expect(coordinator.windowManager.lastUserInteraction(forSessionID: sessionID) == base.addingTimeInterval(1))

            // Release probe 1 at T+2.400s: queued probe 2 for `%1` must record T+2.200s (< `%2`'s T+2.300s).
            now = base.addingTimeInterval(2.400)
            releaseProbe1.continuation.finish()
            await task.value
            #expect(coordinator.windowManager.lastPaneInteractionMs(forPaneUUID: paneUUID1) == 1_760_000_602_200)
            #expect((coordinator.windowManager.lastPaneInteractionMs(forPaneUUID: paneUUID2) ?? 0) > (coordinator.windowManager.lastPaneInteractionMs(forPaneUUID: paneUUID1) ?? 0))
        }
    }
}
