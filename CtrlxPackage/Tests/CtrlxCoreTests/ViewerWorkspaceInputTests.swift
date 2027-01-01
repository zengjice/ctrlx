import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCore

struct ViewerWorkspaceInputTests {
    @Test("Agent moves need a live capability and the original Host, room, window and pane")
    func agentTabMoveCapability() throws {
        var input = ViewerWorkspaceInputState()
        let host = UUID(), target = UUID()
        let source = WorkspacePaneIdentity(serverID: "10:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        var pane = PaneState(paneId: "%1", sessionName: "from", tmuxWindowId: "@1", workspaceIdentity: source)
        pane.agentSession = .init(paneId: "%1", pluginID: "codex")
        let rooms = [
            ResourceRoom(id: source.sessionID, name: "from", directory: "/tmp"),
            ResourceRoom(id: target, name: "to", directory: "/other"),
            ResourceRoom(id: UUID(), name: "private", directory: "/tmp", orbieHostID: host),
        ]
        let moves = AgentTabMoveCatalog(paneIDs: [source.paneID], roomIDs: [source.sessionID, target], disappearingRoomIDs: [source.sessionID])
        func state(_ item: PaneState, advertised: Bool = true, authoritative: Bool = true, hostID: UUID? = nil) -> SessionStateMessage {
            SessionStateMessage(
                pairId: "",
                paneStates: ["%1": item],
                workspaceIdentity: .init(hostID: hostID ?? host, serverID: source.serverID),
                hasAuthoritativePaneSnapshot: authoritative,
                supportsWorkspaceInputIdentity: true,
                independentResources: .init(rooms: rooms),
                agentTabMoves: advertised ? moves : nil
            ).withPairId("pair")
        }
        try input.update(JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state(pane))))
        let options = try #require(input.agentTabMoveOptions(for: pane))
        #expect(options.removesSourceRoom)
        #expect(Set(options.rooms.map(\.id)) == [source.sessionID, target])
        let move = options.request(.room(target))
        #expect(try JSONDecoder().decode(CommandType.self, from: JSONEncoder().encode(move.commandType)) == move.commandType)
        #expect(input.canMoveAgentTab(move, paneID: "%1"))
        #expect(input.canMoveAgentTab(options.request(.newRoom("new")), paneID: "%1"))
        #expect(!input.canMoveAgentTab(move, paneID: "%2"))
        #expect(!input.canMoveAgentTab(options.request(.room(source.sessionID)), paneID: "%1"))
        #expect(!input.canMoveAgentTab(options.request(.room(rooms[2].id)), paneID: "%1"))
        #expect(move.movedRoute(in: input.catalog, pairID: "pair") == nil)
        input.invalidate()
        #expect(input.agentTabMoveOptions(for: pane) == nil)
        for old in [state(pane, advertised: false), state(pane, authoritative: false)] {
            input.update(old)
            #expect(input.agentTabMoveOptions(for: pane) == nil)
            #expect(!input.canMoveAgentTab(move, paneID: "%1"))
        }
        // Removing the destination folder from the advertised move catalog rejects a previously built move.
        input.update(SessionStateMessage(
            pairId: "",
            paneStates: ["%1": pane],
            workspaceIdentity: .init(hostID: host, serverID: source.serverID),
            hasAuthoritativePaneSnapshot: true,
            supportsWorkspaceInputIdentity: true,
            independentResources: .init(rooms: [rooms[0], rooms[2]]),
            agentTabMoves: AgentTabMoveCatalog(paneIDs: [source.paneID], roomIDs: [source.sessionID], disappearingRoomIDs: [source.sessionID])
        ).withPairId("pair"))
        #expect(!input.canMoveAgentTab(move, paneID: "%1"))
        #expect(input.canMoveAgentTab(options.request(.newRoom("fresh")), paneID: "%1"))
        var moved = pane
        moved.sessionName = "to"
        moved.workspaceIdentity?.sessionID = target
        input.update(state(moved))
        #expect(!input.canMoveAgentTab(move, paneID: "%1"))
        #expect(input.agentTabMoveOptions(for: pane) == nil)
        #expect(move.movedRoute(in: input.catalog, pairID: "pair")?.sessionName == "to")
        #expect(move.movedRoute(in: input.catalog, pairID: "other") == nil)
        input.update(state(moved, hostID: UUID()))
        #expect(move.movedRoute(in: input.catalog, pairID: "pair") == nil)
        moved.workspaceIdentity?.windowID = UUID()
        input.update(state(moved))
        #expect(move.movedRoute(in: input.catalog, pairID: "pair") == nil)
    }

    @Test("Conditional reads require explicit support and lose it on downgrade or disconnect", arguments: [nil, false, true] as [Bool?])
    func conditionalReadCapability(support: Bool?) throws {
        var input = ViewerWorkspaceInputState()
        #expect(!input.supportsConditionalMarkHandled)
        let state = SessionStateMessage(pairId: "", paneStates: [:], supportsConditionalMarkHandled: support).withPairId("pair")
        try input.update(JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state)))
        #expect(input.supportsConditionalMarkHandled == (support == true))
        input.invalidate()
        #expect(!input.supportsConditionalMarkHandled)
        input.update(.init(pairId: "pair", paneStates: [:], supportsConditionalMarkHandled: true))
        input.update(.init(pairId: "pair", paneStates: [:]))
        #expect(!input.supportsConditionalMarkHandled)
    }

    @Test("Guarded terminal tab closure requires the connected Host to advertise support")
    func guardedTerminalTabCloseCapability() throws {
        var input = ViewerWorkspaceInputState()
        #expect(!input.supportsGuardedTerminalTabClose)
        let state = SessionStateMessage(pairId: "", paneStates: [:], supportsGuardedTerminalTabClose: true).withPairId("pair")
        let encoded = try JSONEncoder().encode(state)
        try input.update(JSONDecoder().decode(SessionStateMessage.self, from: encoded))
        #expect(input.supportsGuardedTerminalTabClose)
        input.invalidate()
        #expect(!input.supportsGuardedTerminalTabClose)
        input.update(state)
        input.update(.init(pairId: "older Host", paneStates: [:]))
        #expect(!input.supportsGuardedTerminalTabClose)
    }

    @Test("Creation replies wait for their own Host incarnation and cannot select recycled pane IDs")
    func createdSessionBinding() {
        var input = ViewerWorkspaceInputState()
        let scope = WorkspaceIdentityScope(hostID: UUID(), serverID: "10:100")
        let identity = WorkspacePaneIdentity(serverID: "10:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let pane = PaneState(paneId: "%1", sessionName: "created", tmuxWindowId: "@1", workspaceIdentity: identity)
        #expect(input.createdSessionBinding(pane: pane, scope: scope) == nil)
        for currentScope in [scope, .init(hostID: UUID(), serverID: scope.serverID), .init(hostID: scope.hostID, serverID: "20:200")] {
            var current = pane
            current.workspaceIdentity?.serverID = currentScope.serverID ?? ""
            input.update(.init(pairId: "pair", paneStates: ["%1": current], workspaceIdentity: currentScope, supportsWorkspaceInputIdentity: true))
            let binding = input.createdSessionBinding(pane: current, scope: scope)
            #expect((binding != nil) == (currentScope == scope))
            #expect(input.createdSessionBinding(pane: current, scope: nil) == nil)
        }
        input.update(.init(pairId: "pair", paneStates: [:], workspaceIdentity: scope, supportsWorkspaceInputIdentity: true))
        #expect(input.createdSessionBinding(pane: pane, scope: scope) == nil)
        input.update(.init(pairId: "old", paneStates: [:]))
        #expect(input.createdSessionBinding(pane: pane, scope: nil) == .legacy(pairID: "old"))
        #expect(input.createdSessionBinding(pane: pane, scope: scope) == nil)
    }

    @Test("A session confirmation survives child replacement but cannot close a new session or Host")
    func sessionBinding() throws {
        var input = ViewerWorkspaceInputState()
        let host = UUID()
        let identity = WorkspacePaneIdentity(serverID: "10:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        func state(_ identity: WorkspacePaneIdentity, hostID: UUID? = nil, name: String = "project") -> SessionStateMessage {
            .init(pairId: "pair", paneStates: ["%1": .init(paneId: "%1", sessionName: name, tmuxWindowId: "@3", workspaceIdentity: identity)], workspaceIdentity: .init(hostID: hostID ?? host, serverID: identity.serverID), supportsWorkspaceInputIdentity: true)
        }
        input.update(state(identity))
        let confirmation = input.sessionBinding(name: "project")
        var changedChildren = identity
        changedChildren.windowID = UUID()
        changedChildren.paneID = UUID()
        input.update(state(changedChildren))
        #expect(try confirmation.expectedPane(current: input.sessionBinding(name: "project")) == identity)
        input.update(state(changedChildren, name: "renamed"))
        #expect(input.sessionBinding(name: "project") == .unavailable)
        #expect(try confirmation.expectedPane(current: input.sessionBinding(name: "renamed")) == identity)
        var replacement = identity
        replacement.sessionID = UUID()
        var restarted = identity
        restarted.serverID = "20:200"
        for message in [state(replacement), state(restarted), state(identity, hostID: UUID())] {
            input.update(message)
            #expect(throws: (any Error).self) { try confirmation.expectedPane(current: input.sessionBinding(name: "project")) }
        }
        input.invalidate()
        #expect(input.sessionBinding(name: "project") == .unavailable)
        input.update(.init(pairId: "old", paneStates: [:]))
        #expect(input.sessionBinding(name: "project") == .legacy(pairID: "old"))
        input.update(.init(pairId: "old", paneStates: [:], supportsWorkspaceInputIdentity: true))
        #expect(input.sessionBinding(name: "project") == .unavailable)
    }

    @Test("Window actions survive active pane replacement but reject a reconstructed window")
    func windowBinding() throws {
        var input = ViewerWorkspaceInputState()
        let host = UUID()
        let identity = WorkspacePaneIdentity(serverID: "10:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        func state(_ identity: WorkspacePaneIdentity, pane: String = "%1", hostID: UUID? = nil) -> SessionStateMessage {
            .init(pairId: "pair", paneStates: [pane: .init(paneId: pane, sessionName: "project", windowIndex: 2, tmuxWindowId: "@3", workspaceIdentity: identity)], workspaceIdentity: .init(hostID: hostID ?? host, serverID: identity.serverID), supportsWorkspaceInputIdentity: true)
        }
        input.update(state(identity))
        let binding = input.windowBinding(target: "@3")
        #expect(try binding.expectedPane(current: input.windowBinding(target: "project:2")) == identity)
        #expect(try binding.expectedPane(current: input.windowBinding(target: "%1")) == identity)
        var changedPane = identity
        changedPane.paneID = UUID()
        input.update(state(changedPane, pane: "%8"))
        #expect(try binding.expectedPane(current: input.windowBinding(target: "@3")) == identity)
        var replacement = identity
        replacement.windowID = UUID()
        var rebooted = identity
        rebooted.serverID = "20:200"
        for message in [state(replacement), state(rebooted), state(identity, hostID: UUID())] {
            input.update(message)
            #expect(throws: (any Error).self) { try binding.expectedPane(current: input.windowBinding(target: "@3")) }
        }
        input.invalidate()
        #expect(input.windowBinding(target: "@3") == .unavailable)
        input.update(.init(pairId: "old", paneStates: [:]))
        #expect(input.windowBinding(target: "old:1") == .legacy(pairID: "old"))
    }

    @Test("Legacy window identity follows surviving panes and expires on a full snapshot without the window")
    func legacyWindowContinuity() throws {
        let first = PaneState(paneId: "%0", sessionName: "work", windowIndex: 1, tmuxWindowId: "@0")
        let sibling = PaneState(paneId: "%1", sessionName: "work", windowIndex: 1, tmuxWindowId: "@0")
        let other = PaneState(paneId: "%2", sessionName: "work", windowIndex: 2, tmuxWindowId: "@1")
        var input = ViewerWorkspaceInputState()
        input.update(.init(pairId: "old", paneStates: ["%0": first, "%1": sibling, "%2": other]))
        let original = input.windowBinding(target: "@0")
        let otherWindow = input.windowBinding(target: "@1")
        #expect(original == input.windowBinding(target: "work:1"))
        #expect(original == input.windowBinding(target: "%1"))
        #expect(original != otherWindow)
        input.update(.init(pairId: "old", paneStates: ["%1": sibling, "%2": other]))
        #expect(try original.expectedPane(current: input.windowBinding(target: "@0")) == nil)

        input.update(.init(pairId: "old", paneStates: ["%2": other]))
        #expect(throws: (any Error).self) { try original.expectedPane(current: input.windowBinding(target: "@0")) }
        input.update(.init(pairId: "old", paneStates: ["%0": first, "%2": other]))
        #expect(throws: (any Error).self) { try original.expectedPane(current: input.windowBinding(target: "@0")) }
        #expect(try otherWindow.expectedPane(current: input.windowBinding(target: "@1")) == nil)
    }

    @Test("Queued input retains its original pane through disconnects, replacement and ID reuse")
    func inputBinding() throws {
        var input = ViewerWorkspaceInputState()
        #expect(input.binding(paneID: "%1") == .unavailable)
        let host = UUID()
        let original = WorkspacePaneIdentity(serverID: "10:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        func state(_ identity: WorkspacePaneIdentity, pair: String = "pair", hostID: UUID? = nil) -> SessionStateMessage {
            .init(pairId: pair, paneStates: ["%1": .init(paneId: "%1", sessionName: "project", tmuxWindowId: "@1", workspaceIdentity: identity)], workspaceIdentity: .init(hostID: hostID ?? host, serverID: identity.serverID), supportsWorkspaceInputIdentity: true)
        }
        input.update(state(original))
        let binding = input.binding(paneID: "%1")
        #expect(try binding.expectedPane(current: input.binding(paneID: "%1")) == original)
        input.invalidate()
        #expect(throws: (any Error).self) { try binding.expectedPane(current: input.binding(paneID: "%1")) }
        input.update(state(original))
        #expect(try binding.expectedPane(current: input.binding(paneID: "%1")) == original)
        var moved = original
        moved.windowID = UUID()
        moved.sessionID = UUID()
        input.update(state(moved))
        #expect(try binding.expectedPane(current: input.binding(paneID: "%1")) == original)
        for message in [state(original, pair: "another"), state(original, hostID: UUID()), state(.init(serverID: "20:200", sessionID: original.sessionID, windowID: original.windowID, paneID: original.paneID)), state(.init(serverID: original.serverID, sessionID: original.sessionID, windowID: original.windowID, paneID: UUID()))] {
            input.update(message)
            #expect(throws: (any Error).self) { try binding.expectedPane(current: input.binding(paneID: "%1")) }
        }
    }

    @Test("Old Hosts retain input support; missing new identities never downgrade to legacy")
    func capability() throws {
        var input = ViewerWorkspaceInputState()
        input.update(.init(pairId: "old", paneStates: [:]))
        let legacy = input.binding(paneID: "%1")
        #expect(try legacy.expectedPane(current: legacy) == nil)
        input.update(.init(pairId: "old", paneStates: [:], supportsWorkspaceInputIdentity: true))
        #expect(input.binding(paneID: "%1") == .unavailable)
        #expect(throws: (any Error).self) { try legacy.expectedPane(current: input.binding(paneID: "%1")) }
    }
}
