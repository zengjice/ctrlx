import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

@Suite("Host room pinning, session_activity quantization and sidebar settings")
struct RoomPinAndActivityTests {
    @MainActor
    @Test("PaneInfo merges session_activity and window_activity before 60s quantization without affecting structural equality")
    func paneInfoPinAndQuantizedActivity() throws {
        let sep = String(PaneInfo.fieldSeparator)
        let sessionID = UUID()
        let windowID = UUID()
        let paneID = UUID()

        func line(pinned: String, sessionActivity: String, windowActivity: String? = nil) -> String {
            var fields = [
                "%1", "dev", "0", "0", "zsh", "/tmp", "120", "40", "1",
                "shell", "", "main", "1", "", "", "", "@0", "100:200",
                sessionID.uuidString, windowID.uuidString, paneID.uuidString, "$0", "",
                pinned, sessionActivity,
            ]
            if let windowActivity {
                fields.append(windowActivity)
            }
            return fields.joined(separator: sep)
        }

        let first = try #require(PaneInfo(fromTmuxOutput: line(pinned: "1", sessionActivity: "1760000025")))
        let sameBucket = try #require(PaneInfo(fromTmuxOutput: line(pinned: "1", sessionActivity: "1760000039")))
        let nextBucket = try #require(PaneInfo(fromTmuxOutput: line(pinned: "1", sessionActivity: "1760000045")))
        let unpinned = try #require(PaneInfo(fromTmuxOutput: line(pinned: "", sessionActivity: "1760000045")))
        // Background terminal output can advance window_activity while session_activity stays older.
        let newerWindowActivity = try #require(PaneInfo(
            fromTmuxOutput: line(pinned: "1", sessionActivity: "1760000025", windowActivity: "1760000105")
        ))
        // Conversely, newer session_activity wins over older window_activity.
        let newerSessionActivity = try #require(PaneInfo(
            fromTmuxOutput: line(pinned: "1", sessionActivity: "1760000165", windowActivity: "1760000025")
        ))

        #expect(first.isPinned)
        #expect(first.sessionActivityAt == Date(timeIntervalSince1970: 1_759_999_980))
        #expect(sameBucket.sessionActivityAt == first.sessionActivityAt)
        #expect(nextBucket.sessionActivityAt == Date(timeIntervalSince1970: 1_760_000_040))
        #expect(newerWindowActivity.sessionActivityAt == Date(timeIntervalSince1970: 1_760_000_100))
        #expect(newerSessionActivity.sessionActivityAt == Date(timeIntervalSince1970: 1_760_000_160))

        // Activity-only change must NOT break PaneInfo structural equality (avoids TmuxService.panes churn).
        #expect(first == nextBucket)
        #expect(first == newerWindowActivity)
        #expect(Set([first]) == Set([nextBucket]))

        // Pin change IS a structural metadata change.
        #expect(nextBucket != unpinned)

        // TmuxService.paneListFormat must query both session_activity and window_activity.
        #expect(TmuxService.paneListFormat.contains("#{session_activity}"))
        #expect(TmuxService.paneListFormat.contains("#{window_activity}"))

        // Legacy 23-field tmux output without trailing pin/activity still parses cleanly.
        let legacyLine = [
            "%1", "dev", "0", "0", "zsh", "/tmp", "120", "40", "1",
            "shell", "", "main", "1", "", "", "", "@0", "100:200",
            sessionID.uuidString, windowID.uuidString, paneID.uuidString, "$0", "",
        ].joined(separator: sep)
        let legacy = try #require(PaneInfo(fromTmuxOutput: legacyLine))
        #expect(!legacy.isPinned)
        #expect(legacy.sessionActivityAt == nil)
    }

    @MainActor
    @Test("MirrorWindowManager throttles session_activity broadcasts: wakes stale rooms, suppresses noisy 60s ticks")
    func sessionActivityBroadcastThrottling() {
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
        manager.activityNow = { currentTime }
        // Hold scheduled timer sleeps indefinitely so this test verifies explicit tick semantics.
        manager.activitySleep = { _ in
            try await Task.sleep(for: .seconds(3_600))
        }

        let pane = PaneInfo(
            paneId: "%1", target: "logs:0.0", sessionName: "logs",
            windowIndex: 0, paneIndex: 0, command: "tail", currentPath: "/tmp",
            width: 80, height: 24, isActive: true, isWindowActive: true,
            sessionActivityAt: base.addingTimeInterval(-3_600)
        )
        manager.updatePaneStates(from: [pane])
        manager.recordSessionStateBroadcast(at: base)

        var wakeups = 0
        manager.onSessionActivityWakeup = {
            wakeups += 1
            manager.recordSessionStateBroadcast(at: currentTime)
        }

        // Stale -> fresh jump (>= 15 min) after 35s triggers immediate wakeup once.
        let wakeupTime = base.addingTimeInterval(35)
        currentTime = wakeupTime
        manager.updateSessionActivities(["logs": base.addingTimeInterval(60)], now: wakeupTime)
        #expect(wakeups == 1)
        #expect(manager.paneStates["%1"]?.sessionActivityAt == base.addingTimeInterval(60))

        // Continuous 60s output ticks during the next 4 minutes update local paneStates
        // without triggering extra Relay broadcasts.
        for minute in 2...4 {
            let tick = wakeupTime.addingTimeInterval(TimeInterval((minute - 1) * 60))
            currentTime = tick
            manager.updateSessionActivities(["logs": base.addingTimeInterval(TimeInterval(minute * 60))], now: tick)
            #expect(wakeups == 1)
            #expect(manager.paneStates["%1"]?.sessionActivityAt == base.addingTimeInterval(TimeInterval(minute * 60)))
        }

        // At +5 minutes with no intervening normal broadcast, one deferred broadcast fires.
        let deferredTick = wakeupTime.addingTimeInterval(5 * 60)
        currentTime = deferredTick
        manager.updateSessionActivities(["logs": base.addingTimeInterval(6 * 60)], now: deferredTick)
        #expect(wakeups == 2)

        // Recording a normal SessionStateMessage broadcast resets the deferred timer.
        currentTime = deferredTick.addingTimeInterval(60)
        manager.updateSessionActivities(["logs": base.addingTimeInterval(7 * 60)], now: currentTime)
        currentTime = deferredTick.addingTimeInterval(120)
        manager.recordSessionStateBroadcast(at: currentTime)
        currentTime = deferredTick.addingTimeInterval(300)
        manager.updateSessionActivities(["logs": base.addingTimeInterval(8 * 60)], now: currentTime)
        #expect(wakeups == 2)
    }

    @MainActor
    @Test("Throttled cold wakeup schedules a coalesced delayed broadcast and ignores stale broadcast revisions")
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
            width: 80, height: 24, isActive: true, isWindowActive: true,
            sessionActivityAt: base.addingTimeInterval(-3_600)
        )
        manager.updatePaneStates(from: [pane])
        manager.recordSessionStateBroadcast(at: base)
        let preWakeupRevision = manager.sessionActivityRevision

        var wakeups = 0
        manager.onSessionActivityWakeup = {
            wakeups += 1
            manager.recordSessionStateBroadcast(at: currentTime)
        }

        // Cold wakeup arrives at t = +10s (inside 30s throttle window): must NOT fire immediately,
        // and must schedule a coalesced sleep for the remaining 20s.
        currentTime = base.addingTimeInterval(10)
        manager.updateSessionActivities(["bg": base.addingTimeInterval(60)], now: currentTime)
        #expect(wakeups == 0)
        #expect(manager.sessionActivityRevision > preWakeupRevision)

        // Wait for the scheduled Task to enter activitySleep.
        for _ in 0..<100 where controller.durations.count < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(controller.durations.count == 1)
        #expect(controller.durations[0] == .seconds(20))

        // An in-flight all-viewer broadcast that captured the older revision must NOT clear the pending wakeup.
        currentTime = base.addingTimeInterval(12)
        manager.recordSessionStateBroadcast(coveringRevision: preWakeupRevision, at: currentTime)
        for _ in 0..<100 where controller.durations.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(wakeups == 0)
        // Re-evaluated deadline from t = +12s is +30s (t = +42s).
        try #require(controller.durations.count == 2)
        #expect(controller.durations[1] == .seconds(30))

        // Advance clock to t = +42s and release the active timer continuation -> fires exactly once!
        currentTime = base.addingTimeInterval(42)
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
                    builtActivities.append(states["%1"]?.sessionActivityAt)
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

            let pane = PaneInfo(
                paneId: "%1", target: "bg:0.0", sessionName: "bg",
                windowIndex: 0, paneIndex: 0, command: "zsh", currentPath: "/tmp",
                width: 80, height: 24, isActive: true, isWindowActive: true,
                sessionActivityAt: base.addingTimeInterval(-3_600)
            )
            windowManager.updatePaneStates(from: [pane])
            windowManager.recordSessionStateBroadcast(coveringRevision: 0, at: base)

            // Control: standalone single-viewer read does NOT record a global broadcast.
            let standalone = await connections.requestSingleViewerSessionState()
            #expect(standalone.paneStates["%1"]?.sessionActivityAt == base.addingTimeInterval(-3_600))
            #expect(broadcastRevisions.isEmpty)

            // 1. Immediate wakeup overlapping an in-flight single-viewer snapshot (revision 0):
            gate.holdNextBuild()
            let viewerRead1 = Task { await connections.requestSingleViewerSessionState() }
            for _ in 0..<100 where gate.heldCount < 1 {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(gate.heldCount == 1)

            let freshActivity1 = base.addingTimeInterval(60)
            currentTime = base.addingTimeInterval(35)
            windowManager.updateSessionActivities(["bg": freshActivity1], now: currentTime)
            #expect(windowManager.sessionActivityRevision == 1)

            // Release the held revision-0 build; the all-viewer broadcast must build and publish revision 1.
            gate.releaseAll()
            _ = await viewerRead1.value
            for _ in 0..<100 where broadcastRevisions.last != 1 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(broadcastRevisions.contains(1))
            #expect(builtActivities.last == freshActivity1)

            // 2. Throttled delayed wakeup (t = +10s after last broadcast) overlapping another single-viewer read:
            let staleReset = base.addingTimeInterval(-3_600)
            let resetPane = PaneInfo(
                paneId: "%1", target: "bg:0.0", sessionName: "bg",
                windowIndex: 0, paneIndex: 0, command: "zsh", currentPath: "/tmp",
                width: 80, height: 24, isActive: true, isWindowActive: true,
                sessionActivityAt: staleReset
            )
            windowManager.updatePaneStates(from: [resetPane])
            let broadcast2Base = currentTime
            windowManager.recordSessionStateBroadcast(coveringRevision: 1, at: broadcast2Base)

            gate.holdNextBuild()
            let viewerRead2 = Task { await connections.requestSingleViewerSessionState() }
            for _ in 0..<100 where gate.heldCount < 1 {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(gate.heldCount == 1)

            // Arrive at +10s (throttled), then advance clock past +30s while single-viewer build is still held.
            let freshActivity2 = base.addingTimeInterval(180)
            currentTime = broadcast2Base.addingTimeInterval(10)
            windowManager.updateSessionActivities(["bg": freshActivity2], now: currentTime)
            #expect(windowManager.sessionActivityRevision == 2)

            currentTime = broadcast2Base.addingTimeInterval(35)
            // Let the short injected sleep fire and enqueue the broadcast against the held build, then release.
            try await Task.sleep(for: .milliseconds(40))
            gate.releaseAll()
            _ = await viewerRead2.value
            for _ in 0..<100 where broadcastRevisions.last != 2 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(broadcastRevisions.contains(2))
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

        // 2. Activity First with all Host directories collapsed: cycles visible Active & non-collapsed Recent.
        let activityCollapsedOrder = SidebarRoomCycling.visibleOrder(
            groupingMode: .activityFirst,
            activeRooms: [.remote(hostID: "host-b", sessionName: "hot")],
            recentRooms: [.local(sessionName: "recent-1")],
            isRecentCollapsed: false,
            localRooms: ["recent-1", "quiet-local"],
            isLocalExpanded: false,
            remoteHosts: [
                .init(hostID: "host-b", isExpanded: false, isHiddenByAlert: false, rooms: ["hot", "cold"]),
            ]
        )
        #expect(activityCollapsedOrder == [
            .init(selection: .remote(hostID: "host-b", sessionName: "hot"), scrollID: "aggregate:host-b:hot"),
            .init(selection: .local(sessionName: "recent-1"), scrollID: "aggregate:recent-1"),
        ])

        // 3. Activity First with Recent collapsed and Local expanded deduplicates rooms shown in Active.
        let activityMixedOrder = SidebarRoomCycling.visibleOrder(
            groupingMode: .activityFirst,
            activeRooms: [.local(sessionName: "a1")],
            recentRooms: [.local(sessionName: "a2")],
            isRecentCollapsed: true,
            localRooms: ["a1", "a2"],
            isLocalExpanded: true,
            remoteHosts: [
                .init(hostID: "host-c", isExpanded: true, isHiddenByAlert: false, rooms: ["a1"]),
            ]
        )
        #expect(activityMixedOrder == [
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
                    sessionActivityAt: nil,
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
                    sessionActivityAt: nil,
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
                    sessionActivityAt: nil,
                    localLastVisitedAt: visits.lastVisited(host: .local, sessionName: "C"),
                    searchableTexts: ["C"],
                    payload: c
                ),
            ]
            let layout = CrossHostRoomGrouping.layout(inputs, now: now)
            return SidebarRoomCycling.visibleOrder(
                groupingMode: .activityFirst,
                activeRooms: layout.activeRooms.map(\.payload),
                recentRooms: layout.recentRooms.map(\.payload),
                isRecentCollapsed: false,
                localRooms: ["A", "C"],
                isLocalExpanded: false,
                remoteHosts: [.init(hostID: "h1", isExpanded: false, isHiddenByAlert: false, rooms: ["B"])]
            )
        }

        // Verify both Recent (unpinned) and Active (pinned) rooms traverse A -> B -> C -> A -> B -> C -> A.
        for pinned in [false, true] {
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
                    liveItems: liveItems(pinned: pinned),
                    current: current,
                    direction: 1,
                    now: now
                ))
                current = next.selection
                switch current {
                case let .local(name): visits.record(host: .local, sessionName: name, at: now)
                case let .remote(hostID, name): visits.record(host: .remote(hostID: hostID), sessionName: name, at: now)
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
                    liveItems: liveItems(pinned: pinned),
                    current: current,
                    direction: -1,
                    now: now
                ))
                current = prev.selection
                switch current {
                case let .local(name): visits.record(host: .local, sessionName: name, at: now)
                case let .remote(hostID, name): visits.record(host: .remote(hostID: hostID), sessionName: name, at: now)
                }
                reversePath.append(current)
            }
            #expect(reversePath == [c, b, a])

            // After pausing past the inactivity timeout, cycling restarts from the current live visual order.
            // Most recently visited was A -> B -> C (with A newest, B second, C oldest), so live order is [A, B, C].
            now = now.addingTimeInterval(SidebarRoomCycling.CycleSession.inactivityTimeout + 1)
            // Make C the newest visually before pressing next while still on B.
            visits.record(host: .local, sessionName: "C", at: now.addingTimeInterval(-2))
            visits.record(host: .remote(hostID: "h1"), sessionName: "B", at: now.addingTimeInterval(-1))
            // Live order is now [B, C, A]; pressing next from B after timeout goes to C (not A).
            let afterPause = try #require(SidebarRoomCycling.nextInCycle(
                session: &cycle,
                liveItems: liveItems(pinned: pinned),
                current: b,
                direction: 1,
                now: now
            ))
            #expect(afterPause.selection == c)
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

            // Activity revision remains 0 throughout (resource pin is a metadata write, not session_activity).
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
    }
}
