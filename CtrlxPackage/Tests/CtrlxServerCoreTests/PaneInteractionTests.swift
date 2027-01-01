import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore

@MainActor
@Suite("Host per-pane interaction tracking and persistence")
struct PaneInteractionTests {
    private func makeManager(preferences: PreferencesService = .inMemory()) -> MirrorWindowManager {
        withDependencies {
            $0[PreferencesService.self] = preferences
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
    }

    private func makePaneInfo(
        paneID: String,
        sessionName: String = "ctrlx",
        windowIndex: Int = 0,
        sessionUUID: UUID,
        windowUUID: UUID,
        paneUUID: UUID?,
        orbieHostID: UUID? = nil
    ) -> PaneInfo {
        let identity = paneUUID.map {
            WorkspacePaneIdentity(serverID: "srv", sessionID: sessionUUID, windowID: windowUUID, paneID: $0)
        }
        return PaneInfo(
            paneId: paneID,
            target: "\(sessionName):\(windowIndex).0",
            sessionName: sessionName,
            windowIndex: windowIndex,
            paneIndex: 0,
            command: "codex",
            currentPath: "/tmp/\(sessionName)",
            width: 80,
            height: 24,
            isActive: true,
            isWindowActive: windowIndex == 0,
            workspaceIdentity: identity,
            orbieHostID: orbieHostID
        )
    }

    @Test("PaneInteractionStore persists milliseconds across restarts, rejects stale timestamps, and prunes by age and count")
    func storePersistenceMonotonicityAndPruning() throws {
        let prefs = PreferencesService.inMemory()
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let paneA = UUID()
        let paneB = UUID()

        try withDependencies {
            $0[PreferencesService.self] = prefs
        } operation: {
            let store = PaneInteractionStore()
            #expect(store.record(base.addingTimeInterval(0.125), for: paneA) == 1_760_000_000_125)
            // Switching pane persists immediately even within the 5s same-pane throttle.
            #expect(store.record(base.addingTimeInterval(0.450), for: paneB) == 1_760_000_000_450)
            // Stale / equal timestamp is rejected.
            #expect(store.record(base.addingTimeInterval(0.200), for: paneB) == nil)
            #expect(store.record(base.addingTimeInterval(0.450), for: paneB) == nil)

            let reloaded = PaneInteractionStore()
            #expect(reloaded.lastInteractionMs(for: paneA) == 1_760_000_000_125)
            #expect(reloaded.lastInteractionMs(for: paneB) == 1_760_000_000_450)

            // Age pruning (30 days) on persist.
            let fresh = UUID()
            #expect(reloaded.record(base.addingTimeInterval(PaneInteractionStore.retentionInterval + 1), for: fresh) != nil)
            #expect(reloaded.lastInteractionMs(for: paneA) == nil)
            #expect(reloaded.lastInteractionMs(for: paneB) == nil)
            #expect(reloaded.lastInteractionMs(for: fresh) != nil)

            // 500-entry cap on persist.
            var ids: [UUID] = []
            for offset in 0..<(PaneInteractionStore.maximumEntries + 20) {
                let id = UUID()
                ids.append(id)
                _ = reloaded.record(
                    base.addingTimeInterval(PaneInteractionStore.retentionInterval + 10 + Double(offset)),
                    for: id
                )
            }
            #expect(reloaded.lastInteractionMs(for: ids[0]) == nil)
            let lastID = try #require(ids.last)
            #expect(reloaded.lastInteractionMs(for: lastID) != nil)
        }
    }

    @Test("Rapid same-Folder pane switches record millisecond per-pane recency without breaking the 10s session cooldown")
    func rapidSameFolderPaneSwitchesIndependentOfSessionCooldown() {
        let manager = makeManager()
        let base = Date(timeIntervalSince1970: 1_760_000_100)
        var currentTime = base
        manager.activityNow = { currentTime }
        manager.activitySleep = { _ in try await Task.sleep(for: .seconds(3_600)) }

        let sessionID = UUID()
        let paneUUID1 = UUID()
        let paneUUID2 = UUID()
        let pane1 = makePaneInfo(paneID: "%1", windowIndex: 0, sessionUUID: sessionID, windowUUID: UUID(), paneUUID: paneUUID1)
        let pane2 = makePaneInfo(paneID: "%2", windowIndex: 1, sessionUUID: sessionID, windowUUID: UUID(), paneUUID: paneUUID2)
        manager.updatePaneStates(from: [pane1, pane2])
        manager.recordSessionStateBroadcast(at: base)

        var wakeups = 0
        var wakeupSnapshots: [(Date?, Int64?, Int64?)] = []
        manager.onSessionActivityWakeup = {
            wakeups += 1
            wakeupSnapshots.append((
                manager.paneStates["%1"]?.lastUserInteractionAt,
                manager.paneStates["%1"]?.lastPaneInteractionAtMs,
                manager.paneStates["%2"]?.lastPaneInteractionAtMs
            ))
            manager.recordSessionStateBroadcast(at: currentTime)
        }

        // First interaction on %1 at T+10.100s updates both pane and session atomically before wakeup.
        currentTime = base.addingTimeInterval(10.100)
        #expect(manager.recordUserInteraction(paneID: "%1", at: currentTime))
        #expect(wakeups == 1)
        #expect(wakeupSnapshots.first?.0 == base.addingTimeInterval(10))
        #expect(wakeupSnapshots.first?.1 == 1_760_000_110_100)

        // Rapid typing inside %1 at T+10.300s (same pane, within 10s cooldown) is coalesced.
        currentTime = base.addingTimeInterval(10.300)
        #expect(!manager.recordUserInteraction(paneID: "%1", at: currentTime))
        #expect(manager.paneStates["%1"]?.lastPaneInteractionAtMs == 1_760_000_110_100)
        #expect(wakeups == 1)

        // Switching to %2 in the SAME Folder 300ms later (still same second, inside 10s room cooldown!)
        // records %2's millisecond timestamp without mutating session-level `lastUserInteractionAt`.
        currentTime = base.addingTimeInterval(10.400)
        let revisionBefore = manager.sessionActivityRevision
        #expect(manager.recordUserInteraction(paneID: "%2", at: currentTime))
        #expect(manager.paneStates["%2"]?.lastPaneInteractionAtMs == 1_760_000_110_400)
        #expect(manager.paneStates["%1"]?.lastUserInteractionAt == base.addingTimeInterval(10))
        #expect(manager.paneStates["%2"]?.lastUserInteractionAt == base.addingTimeInterval(10))
        #expect(manager.sessionActivityRevision == revisionBefore &+ 1)

        // Switching back to %1 at T+10.700s strictly outranks %2.
        currentTime = base.addingTimeInterval(10.700)
        #expect(manager.recordUserInteraction(paneID: "%1", at: currentTime))
        #expect(manager.paneStates["%1"]?.lastPaneInteractionAtMs == 1_760_000_110_700)
        #expect((manager.paneStates["%1"]?.lastPaneInteractionAtMs ?? 0) > (manager.paneStates["%2"]?.lastPaneInteractionAtMs ?? 0))
        #expect(manager.paneStates["%1"]?.lastUserInteractionAt == base.addingTimeInterval(10))
    }

    @Test("Out-of-order async probes preserve latest pane ordering and recycled %N never inherits prior timestamps")
    func outOfOrderProbesAndRecycledPaneSafety() {
        let manager = makeManager()
        let base = Date(timeIntervalSince1970: 1_760_000_200)
        manager.activitySleep = { _ in try await Task.sleep(for: .seconds(3_600)) }

        let sessionID = UUID()
        let paneUUID1 = UUID()
        let paneUUID2 = UUID()
        let orbieUUID = UUID()
        let pane1 = makePaneInfo(paneID: "%1", windowIndex: 0, sessionUUID: sessionID, windowUUID: UUID(), paneUUID: paneUUID1)
        let pane2 = makePaneInfo(paneID: "%2", windowIndex: 1, sessionUUID: sessionID, windowUUID: UUID(), paneUUID: paneUUID2)
        let orbie = makePaneInfo(paneID: "%3", sessionName: "Orbie", windowIndex: 0, sessionUUID: UUID(), windowUUID: UUID(), paneUUID: orbieUUID, orbieHostID: UUID())
        manager.updatePaneStates(from: [pane1, pane2, orbie])

        // Orbie pane interactions are ignored.
        #expect(!manager.recordPaneUserInteraction(paneID: "%3", paneUUID: orbieUUID, at: base.addingTimeInterval(1)))
        #expect(manager.paneStates["%3"]?.lastPaneInteractionAtMs == nil)

        // Probe 2 (T+0.400s for %2) finishes before Probe 1 (T+0.100s for %1).
        #expect(manager.recordPaneUserInteraction(paneID: "%2", paneUUID: paneUUID2, at: base.addingTimeInterval(0.400)))
        #expect(manager.recordPaneUserInteraction(paneID: "%1", paneUUID: paneUUID1, at: base.addingTimeInterval(0.100)))
        #expect(manager.paneStates["%2"]?.lastPaneInteractionAtMs == 1_760_000_200_400)
        #expect(manager.paneStates["%1"]?.lastPaneInteractionAtMs == 1_760_000_200_100)
        #expect((manager.paneStates["%2"]?.lastPaneInteractionAtMs ?? 0) > (manager.paneStates["%1"]?.lastPaneInteractionAtMs ?? 0))

        // Local tab click via recordPaneUserInteraction must not mutate session-level `lastUserInteractionAt`.
        #expect(manager.paneStates["%1"]?.lastUserInteractionAt == nil)
        #expect(manager.paneStates["%2"]?.lastUserInteractionAt == nil)

        // Stale probe for %2 (T+0.200s) is rejected.
        #expect(!manager.recordPaneUserInteraction(paneID: "%2", paneUUID: paneUUID2, at: base.addingTimeInterval(0.200)))
        #expect(manager.paneStates["%2"]?.lastPaneInteractionAtMs == 1_760_000_200_400)

        // Raw %1 is closed and recycled by tmux with a brand-new durable paneUUID.
        let recycledUUID = UUID()
        let recycledPane1 = makePaneInfo(paneID: "%1", windowIndex: 0, sessionUUID: sessionID, windowUUID: UUID(), paneUUID: recycledUUID)
        manager.updatePaneStates(from: [recycledPane1, pane2])
        #expect(manager.paneStates["%1"]?.lastPaneInteractionAtMs == nil)

        // A late async write carrying the old paneUUID and raw %1 must be rejected.
        #expect(!manager.recordPaneUserInteraction(paneID: "%1", paneUUID: paneUUID1, at: base.addingTimeInterval(5)))
        #expect(manager.paneStates["%1"]?.lastPaneInteractionAtMs == nil)

        // A pane without durable identity clears any previous timestamp.
        let unidentifiedPane = makePaneInfo(paneID: "%2", windowIndex: 1, sessionUUID: sessionID, windowUUID: UUID(), paneUUID: nil)
        manager.updatePaneStates(from: [recycledPane1, unidentifiedPane])
        #expect(manager.paneStates["%2"]?.lastPaneInteractionAtMs == nil)
    }

    @Test("Same-pane cooldown retains newer timestamps for cross-Host alternating access and rejects late out-of-order probes (F07)")
    func samePaneCooldownRetainsCrossHostRecency() {
        let manager = makeManager()
        let base = Date(timeIntervalSince1970: 1_760_000_300)
        var currentTime = base
        manager.activityNow = { currentTime }
        manager.activitySleep = { _ in try await Task.sleep(for: .seconds(3_600)) }

        let sessionID = UUID()
        let paneUUID1 = UUID()
        let pane1 = makePaneInfo(paneID: "%1", windowIndex: 0, sessionUUID: sessionID, windowUUID: UUID(), paneUUID: paneUUID1)
        manager.updatePaneStates(from: [pane1])
        manager.recordSessionStateBroadcast(at: base.addingTimeInterval(-10))

        var wakeups = 0
        manager.onSessionActivityWakeup = {
            wakeups += 1
            manager.recordSessionStateBroadcast(at: currentTime)
        }

        // T+0s: Host X records interaction on Agent A.
        #expect(manager.recordUserInteraction(paneID: "%1", at: currentTime))
        #expect(manager.lastPaneInteractionMs(forPaneUUID: paneUUID1) == 1_760_000_300_000)
        #expect(wakeups == 1)

        // T+2s: User visits Agent B on another Host/iOS (not known to Host X).
        // T+4s: User types in Agent A on Host X within the 10s same-room/same-pane cooldown.
        // Session cooldown return contract (`false`, no immediate wakeup) is preserved,
        // while `paneInteractions` retains T+4s so full snapshots outrank B's T+2s visit.
        currentTime = base.addingTimeInterval(4)
        #expect(!manager.recordUserInteraction(paneID: "%1", at: currentTime))
        #expect(wakeups == 1)
        #expect(manager.lastPaneInteractionMs(forPaneUUID: paneUUID1) == 1_760_000_304_000)
        #expect(manager.paneStates["%1"]?.lastUserInteractionAt == base)

        // Late out-of-order probe with T+3s cannot roll back T+4s.
        #expect(!manager.recordPaneUserInteraction(paneID: "%1", paneUUID: paneUUID1, at: base.addingTimeInterval(3)))
        #expect(manager.lastPaneInteractionMs(forPaneUUID: paneUUID1) == 1_760_000_304_000)

        // T+5s: User clicks Agent A tab on Mac -> updates live state & broadcasts immediately (5s throttle met).
        currentTime = base.addingTimeInterval(5)
        #expect(manager.recordPaneUserInteraction(paneID: "%1", paneUUID: paneUUID1, at: currentTime))
        #expect(manager.lastPaneInteractionMs(forPaneUUID: paneUUID1) == 1_760_000_305_000)
        #expect(manager.paneStates["%1"]?.lastPaneInteractionAtMs == 1_760_000_305_000)
        #expect(manager.paneStates["%1"]?.lastUserInteractionAt == base)
        #expect(wakeups == 2)
    }

    @Test("Throttled same-pane write schedules a trailing disk flush and preserves 5s real flush spacing (F07)")
    func throttledSamePaneWriteFlushesToDiskAfterWindow() async {
        let prefs = PreferencesService.inMemory()
        let base = Date(timeIntervalSince1970: 1_760_000_400)
        var wallNow = base
        let paneA = UUID()
        let sleepEntered = AsyncStream<Duration>.makeStream()
        let releaseFlush = AsyncStream<Void>.makeStream()
        defer {
            sleepEntered.continuation.finish()
            releaseFlush.continuation.finish()
        }

        await withDependencies {
            $0[PreferencesService.self] = prefs
        } operation: {
            let store = PaneInteractionStore()
            store.persistNow = { wallNow }
            store.persistSleep = { duration in
                sleepEntered.continuation.yield(duration)
                for await _ in releaseFlush.stream {
                    break
                }
            }

            // T+0s persisted immediately.
            #expect(store.record(base, for: paneA) == 1_760_000_400_000)
            #expect(PaneInteractionStore().lastInteractionMs(for: paneA) == 1_760_000_400_000)

            // T+1s is within the 5s same-pane throttle: updated in memory immediately,
            // deferred on disk until the remaining 4s window elapses.
            wallNow = base.addingTimeInterval(1)
            #expect(store.record(wallNow, for: paneA) == 1_760_000_401_000)
            #expect(store.lastInteractionMs(for: paneA) == 1_760_000_401_000)
            #expect(PaneInteractionStore().lastInteractionMs(for: paneA) == 1_760_000_400_000)

            var sleepIterator = sleepEntered.stream.makeAsyncIterator()
            #expect(await sleepIterator.next() == .milliseconds(4_000))

            // T+5s trailing flush executes and updates actual persist wall time to T+5s.
            wallNow = base.addingTimeInterval(5)
            releaseFlush.continuation.yield()
            for _ in 0..<20 where PaneInteractionStore().lastInteractionMs(for: paneA) != 1_760_000_401_000 {
                await Task.yield()
            }
            #expect(PaneInteractionStore().lastInteractionMs(for: paneA) == 1_760_000_401_000)

            // T+6s (only 1s after the T+5s actual disk flush) must stay throttled for 4s
            // instead of immediately flushing again.
            wallNow = base.addingTimeInterval(6)
            #expect(store.record(wallNow, for: paneA) == 1_760_000_406_000)
            #expect(store.lastInteractionMs(for: paneA) == 1_760_000_406_000)
            #expect(PaneInteractionStore().lastInteractionMs(for: paneA) == 1_760_000_401_000)
            #expect(await sleepIterator.next() == .milliseconds(4_000))

            wallNow = base.addingTimeInterval(10)
            releaseFlush.continuation.finish()
            for _ in 0..<20 where PaneInteractionStore().lastInteractionMs(for: paneA) != 1_760_000_406_000 {
                await Task.yield()
            }
            #expect(PaneInteractionStore().lastInteractionMs(for: paneA) == 1_760_000_406_000)
        }
    }
}
