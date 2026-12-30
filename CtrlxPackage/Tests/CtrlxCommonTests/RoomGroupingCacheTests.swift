import ConcurrencyExtras
import CtrlxNetworking
import Foundation
import Observation
import Testing
@testable import CtrlxCommon

@MainActor
struct RoomGroupingCacheTests {
    @Test("Agent status without tmux metadata never creates a blank session", arguments: [false, true])
    func statusBeforeMetadata(fullSnapshot: Bool) {
        let store = RoomStore()
        let real = PaneState(
            paneId: "%1", sessionName: "experience-model",
            agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle)
        )
        var pending = PaneState(
            paneId: "%99", agentSession: .init(paneId: "%99", pluginID: "codex", state: .working)
        )
        store.handleStateUpdate(.init(
            pairId: "host", paneStates: fullSnapshot ? ["%1": real, "%99": pending] : ["%1": real]
        ))
        if !fullSnapshot {
            store.handleAgentStatus(.init(
                pairId: "host", sessionId: "%99", pluginId: "codex", state: .working, timestamp: Date()
            ))
        }

        #expect(store.windows(for: "host").map(\.sessionName) == ["experience-model"])
        #expect(store.rooms(for: "host").map(\.sessionName) == ["experience-model"])
        #expect(store.panes(for: "host").map(\.paneId) == ["%1"])
        #expect(store.room(named: "", hostId: "host") == nil)
        #expect(store.room(named: "experience-model", hostId: "host")?.agentSession?.state == .idle)
        #expect(store.paneState(for: "%99", hostId: "host")?.agentSession?.state == .working)

        pending.sessionName = "new-work"
        store.handleStateUpdate(.init(pairId: "host", paneStates: ["%1": real, "%99": pending]))
        #expect(store.rooms(for: "host").map(\.sessionName) == ["experience-model", "new-work"])
        #expect(Set(store.panes(for: "host").map(\.paneId)) == ["%1", "%99"])
        #expect(store.room(named: "new-work", hostId: "host")?.agentSession?.state == .working)
    }

    @Test("Warm grouping stays observed and invalidates for status, handled state, replacement and disconnection")
    func hostLifetime() {
        let store = RoomStore()
        var pane = PaneState(paneId: "%1", sessionName: "work", agentSession: .init(paneId: "%1", state: .doneWorking(summary: nil)))
        for host in ["home", "office"] {
            store.handleStateUpdate(.init(pairId: host, paneStates: ["%1": pane]))
        }
        _ = store.rooms(for: "home")
        _ = store.rooms(for: "office")
        let changes = LockIsolated(0)
        withObservationTracking { _ = store.rooms(for: "home") } onChange: { changes.withValue { $0 += 1 } }
        store.markRoomHandled(paneId: "%1", hostId: "home")
        #expect(changes.value == 1)
        #expect(store.room(named: "work", hostId: "home")?.agentSession?.state == .idle)
        #expect(store.room(named: "work", hostId: "office")?.agentSession?.state == .doneWorking(summary: nil))
        pane.sessionName = "renamed"
        pane.width = 120
        pane.workspaceIdentity = .init(serverID: "new-server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        store.handleStateUpdate(.init(pairId: "home", paneStates: ["%1": pane]))
        #expect(store.room(named: "work", hostId: "home") == nil)
        #expect(store.room(named: "renamed", hostId: "home")?.windows.first?.panes.first?.width == 120)
        #expect(store.windows(for: "home").first?.panes.first?.workspaceIdentity == pane.workspaceIdentity)
        store.clearRooms(for: "home")
        #expect(store.rooms(for: "home").isEmpty)
        #expect(store.room(named: "renamed", hostId: "home") == nil)
        #expect(store.rooms(for: "office").first?.sessionName == "work")
    }

    @Test("Independent resource sessions are present in cold and warm targeted lookups")
    func resourceOnly() {
        let store = RoomStore()
        let resource = ResourceRoom(id: UUID(), name: "files", directory: "/repo")
        store.handleStateUpdate(.init(pairId: "home", paneStates: [:], independentResources: .init(rooms: [resource])))
        #expect(store.room(named: "files", hostId: "home")?.resourceRoom == resource)
        #expect(store.room(named: "files", hostId: "office") == nil)
        #expect(store.rooms(for: "home").first?.resourceRoom == resource)
        #expect(store.room(named: "files", hostId: "home")?.windows.isEmpty == true)
        store.handleStateUpdate(.init(pairId: "home", paneStates: [:]))
        #expect(store.room(named: "files", hostId: "home") == nil)
        #expect(store.rooms(for: "home").isEmpty)
    }

    @Test("All sort modes compute each session's keys once", arguments: SidebarSortMode.allCases)
    func sortKeysOnce(mode: SidebarSortMode) {
        let items = (0..<128).reversed().map { $0 }
        var calls: [Int: Int] = [:]
        let sorted = mode.sorted(items) { item in
            calls[item, default: 0] += 1
            return .init(sessionName: String(format: "%03d", item), primaryLabel: String(format: "%03d", item), hasClaude: false, statusPriority: 3, statusPriorityIdleFirst: 3, latestEventTimestamp: nil)
        }
        #expect(calls.count == items.count)
        #expect(calls.values.allSatisfy { $0 == 1 })
        #expect(sorted == Array(0..<128))
    }
}
