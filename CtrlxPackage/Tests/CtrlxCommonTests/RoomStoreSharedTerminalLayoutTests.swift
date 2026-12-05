import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
@Suite("RoomStore shared terminal layouts")
struct RoomStoreSharedTerminalLayoutTests {
    @Test("A layout commit reply cannot cross Host, tmux or session replacement", arguments: ["same", "pair", "host", "server", "session", "missing", "legacy", "stale"])
    func commitReplyIdentity(change: String) {
        let store = RoomStore()
        let host = UUID()
        let identity = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        var current = identity
        if change == "session" {
            current.sessionID = UUID()
        }
        if change == "server" {
            current.serverID = "2:2"
        }
        let original = SharedTerminalLayout(leftWindowId: "@1", splitRatio: 0.5, revision: 3)
        store.handleStateUpdate(.init(
            pairId: "host", paneStates: ["%1": .init(paneId: "%1", sessionName: "work", tmuxWindowId: "@1", workspaceIdentity: current)],
            sharedTerminalLayouts: change == "missing" ? [:] : ["work": original],
            workspaceIdentity: .init(hostID: change == "host" ? UUID() : host, serverID: current.serverID)
        ))
        let reply = SharedTerminalLayout(leftWindowId: "@1", splitRatio: 0.6, revision: change == "stale" ? 2 : 4)
        let binding: ViewerWorkspaceInputBinding = change == "legacy" ? .legacy(pairID: "host") : .session(
            pairID: change == "pair" ? "other" : "host", hostID: host, identity: identity
        )
        store.acceptSharedTerminalLayout(reply, sessionName: "work", binding: binding)
        #expect(store.sharedTerminalLayout(for: "host", sessionName: "work") == (change == "same" ? reply : change == "missing" ? nil : original))
        #expect(store.sharedTerminalLayout(for: "other", sessionName: "work") == nil)
    }

    @Test
    func tabGroupsRejectAnOlderSnapshotAndStayScopedToTheHost() {
        let store = RoomStore()
        let session = UUID()
        let original = RoomTabLayout()
        let edited = RoomTabLayout(order: [.window(UUID())], revision: 2)
        store.handleStateUpdate(.init(pairId: "first", paneStates: [:], sessionTabLayouts: [session: edited]))
        store.handleStateUpdate(.init(pairId: "first", paneStates: [:], sessionTabLayouts: [session: original]))
        store.handleStateUpdate(.init(pairId: "second", paneStates: [:], sessionTabLayouts: [session: original]))

        #expect(store.roomTabLayoutsByHost["first"]?[session] == edited)
        #expect(store.roomTabLayoutsByHost["second"]?[session] == original)
        store.clearRooms(for: "first")
        #expect(store.roomTabLayoutsByHost["first"] == nil)
    }

    @Test("An advertised layout is stored and cleared with its host")
    func storesAndClears() {
        let store = RoomStore()
        let layout = SharedTerminalLayout(
            leftWindowId: "@1",
            rightWindowIds: ["@2"],
            selectedRightWindowId: "@2",
            splitRatio: 0.5,
            revision: 1
        )

        store.handleStateUpdate(SessionStateMessage(
            pairId: "host-1",
            paneStates: [:],
            sharedTerminalLayouts: ["coding": layout]
        ))

        #expect(store.supportsSharedTerminalLayouts(for: "host-1"))
        #expect(store.sharedTerminalLayout(for: "host-1", sessionName: "coding") == layout)

        store.clearRooms(for: "host-1")
        #expect(!store.supportsSharedTerminalLayouts(for: "host-1"))
        #expect(store.sharedTerminalLayout(for: "host-1", sessionName: "coding") == nil)
    }

    @Test("An absent field identifies an older host")
    func detectsLegacyHost() {
        let store = RoomStore()
        store.handleStateUpdate(SessionStateMessage(
            pairId: "host-1",
            paneStates: [:],
            sharedTerminalLayouts: [:]
        ))
        #expect(store.supportsSharedTerminalLayouts(for: "host-1"))

        store.handleStateUpdate(SessionStateMessage(pairId: "host-1", paneStates: [:]))
        #expect(!store.supportsSharedTerminalLayouts(for: "host-1"))
    }

    @Test("Feature support does not authorize writes before this session has a Host layout")
    func waitsForPerSessionAuthority() {
        let store = RoomStore()
        store.handleStateUpdate(SessionStateMessage(
            pairId: "host-1",
            paneStates: [:],
            sharedTerminalLayouts: [:]
        ))

        #expect(store.supportsSharedTerminalLayouts(for: "host-1"))
        #expect(!store.hasAuthoritativeSharedTerminalLayout(
            for: "host-1",
            sessionName: "background"
        ))

        store.handleStateUpdate(SessionStateMessage(
            pairId: "host-1",
            paneStates: [:],
            sharedTerminalLayouts: [
                "background": SharedTerminalLayout(
                    leftWindowId: "@1",
                    revision: 1
                ),
            ]
        ))

        #expect(store.hasAuthoritativeSharedTerminalLayout(
            for: "host-1",
            sessionName: "background"
        ))
    }

    @Test("A stale snapshot cannot roll back a Host revision")
    func rejectsRevisionRollback() {
        let store = RoomStore()
        let newest = SharedTerminalLayout(
            leftWindowId: "@2",
            rightWindowIds: ["@3"],
            selectedRightWindowId: "@3",
            splitRatio: 0.6,
            revision: 5
        )
        let stale = SharedTerminalLayout(
            leftWindowId: "@1",
            rightWindowIds: [],
            selectedRightWindowId: nil,
            splitRatio: 0.5,
            revision: 4
        )

        store.handleStateUpdate(SessionStateMessage(
            pairId: "host-1",
            paneStates: [:],
            sharedTerminalLayouts: ["coding": newest]
        ))
        store.handleStateUpdate(SessionStateMessage(
            pairId: "host-1",
            paneStates: [:],
            sharedTerminalLayouts: ["coding": stale]
        ))

        #expect(store.sharedTerminalLayout(for: "host-1", sessionName: "coding") == newest)
    }
}
