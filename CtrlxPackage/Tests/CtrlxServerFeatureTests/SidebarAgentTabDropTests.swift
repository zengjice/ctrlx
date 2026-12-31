#if os(macOS)
    @testable import CtrlxCore
    import AppKit
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerFeature

    @MainActor
    @Suite(.serialized)
    struct SidebarAgentTabDropTests {
        let host = UUID()
        let source = WorkspacePaneIdentity(serverID: "10:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let target = UUID()

        private func options(hostID: UUID? = nil, identity: WorkspacePaneIdentity? = nil, paneID: String = "%1", targetID: UUID? = nil, name: String = "to") throws -> AgentTabMoveOptions {
            let identity = identity ?? source
            var pane = PaneState(paneId: paneID, sessionName: "from", tmuxWindowId: "@1", workspaceIdentity: identity)
            pane.agentSession = .init(paneId: paneID, pluginID: "codex")
            let rooms = [
                ResourceRoom(id: identity.sessionID, name: "from", directory: "/tmp"),
                ResourceRoom(id: targetID ?? target, name: name, directory: "/other"),
            ]
            let moves = AgentTabMoveCatalog(paneIDs: [identity.paneID], roomIDs: Set(rooms.map(\.id)), disappearingRoomIDs: [])
            return try #require(AgentTabMoveOptions(pane: pane, hostID: hostID ?? host, rooms: rooms, moves: moves))
        }

        private func drag(pairID: String? = nil) throws -> SidebarTabDrag {
            try SidebarTabDrag(
                drag: WorkbenchTabDrag(workspaceID: nil, hostID: pairID, sessionName: "from", tab: .window("@1")),
                options: options()
            )
        }

        @Test("Only a different ordinary Room on the same Host can accept the Tab")
        func scopedRoom() throws {
            let local = try drag()
            let remote = try drag(pairID: "HK")
            #expect(local.accepts(.local(sessionName: "to"), id: target))
            #expect(!local.accepts(.local(sessionName: "from"), id: source.sessionID))
            #expect(!local.accepts(.local(sessionName: "to"), id: UUID()))
            #expect(!local.accepts(.local(sessionName: "renamed"), id: target))
            #expect(!local.accepts(.remote(hostID: "HK", sessionName: "to"), id: target))
            #expect(remote.accepts(.remote(hostID: "HK", sessionName: "to"), id: target))
            #expect(!remote.accepts(.local(sessionName: "to"), id: target))
            #expect(!remote.accepts(.remote(hostID: "other", sessionName: "to"), id: target))
        }

        @Test("Disconnect, stale pane and same-name Room replacement cannot redirect an in-flight drag")
        func staleSource() throws {
            let tab = try drag()
            let replacement = WorkspacePaneIdentity(serverID: "11:101", sessionID: source.sessionID, windowID: source.windowID, paneID: source.paneID)
            let stale: [AgentTabMoveOptions?] = try [nil, options(hostID: UUID()), options(paneID: "%2"), options(identity: replacement)]
            for options in stale {
                #expect(!tab.isCurrent(options, roomID: target))
                #expect(!tab.isCurrent(options, roomID: nil))
            }
            let recreated = try options(targetID: UUID())
            let renamed = try options(name: "different")
            #expect(!tab.isCurrent(recreated, roomID: target))
            #expect(!tab.isCurrent(renamed, roomID: target))
        }

        @Test("Sidebar drops scroll past Rooms or offline Hosts on the first drag", arguments: [(0, 0), (24, 0), (0, 24)])
        func sidebarList(extraRows: Int, offlineHosts: Int) async throws {
            _ = NSApplication.shared
            let remote = try drag(pairID: "HK")
            var moves: [(String?, UUID?)] = []
            var current: AgentTabMoveOptions? = remote.options
            var rooms = remote.options.rooms
            rooms.insert(contentsOf: (0..<extraRows).map { ResourceRoom(id: UUID(), name: "Room \($0)", directory: "/tmp") }, at: 1)
            let list = List {
                ForEach(0..<offlineHosts, id: \.self) { index in
                    Text("Host \(index) offline")
                }
                Text("Host")
                RoomReorderableRows(
                    sessions: rooms, sessionName: \.name,
                    selection: { .remote(hostID: "HK", sessionName: $0.name) }, roomID: { $0.id },
                    onMove: { _, _ in Issue.record("A Tab drop reordered Rooms") }, rowBackground: { _ in nil }
                ) { room in
                    Text(room.name)
                }
            }
            .listStyle(.sidebar)
            .overlay {
                SidebarAgentTabDrop(currentOptions: { _ in current }) { _, pairID, roomID in
                    moves.append((pairID, roomID))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
            }
            .frame(width: 260, height: 420)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 260, height: 420), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let hosting = NSHostingView(rootView: list)
            window.contentView = hosting
            func descendant<ViewType: NSView>(_ type: ViewType.Type, in view: NSView) -> ViewType? {
                if let result = view as? ViewType {
                    return result
                }
                for child in view.subviews {
                    if let result = descendant(type, in: child) {
                        return result
                    }
                }
                return nil
            }
            // Wait for native rows without requiring any Room to be visible.
            let last = rooms.count + offlineHosts
            for _ in 0..<100 {
                hosting.layoutSubtreeIfNeeded()
                if let table = descendant(NSTableView.self, in: hosting), table.numberOfRows == last + 1, table.rowView(atRow: 2, makeIfNecessary: false) != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let view = try #require(descendant(SidebarAgentTabDrop.DropView.self, in: hosting))
            let table = try #require(descendant(NSTableView.self, in: hosting))
            if offlineHosts > 0 {
                #expect(descendant(SidebarSelectionBackgroundView.self, in: table) == nil)
            }
            func point(_ row: Int) -> CGPoint {
                let rect = view.convert(table.rect(ofRow: row), from: table)
                return CGPoint(x: 3, y: rect.midY)
            }
            let first = point(1)
            let hitPoint = hosting.convert(first, from: view)
            #expect(hosting.hitTest(hitPoint) !== view)
            let tab = WindowTabDragSource.DragView()
            tab.tab = remote.drag.tab
            var detached = false
            tab.detach = { _ in detached = true }
            let release = window.convertPoint(toScreen: view.convert(first, to: nil))
            tab.beginTabDrag(remote.drag)
            #expect(hosting.hitTest(hitPoint) === view)
            #expect(view.updateTarget(at: first, source: tab).isEmpty)
            tab.finishDrag(at: release, operation: [], mouseReleased: true)
            #expect(!detached)
            #expect(hosting.hitTest(hitPoint) !== view)

            tab.dragContext = WorkbenchTabContext(
                workspaceID: nil, hostID: "HK", sessionName: "from", onRejected: { },
                roomMoveOptions: { _ in remote.options }, receive: { _, _, _ in false }
            )
            tab.beginTabDrag(remote.drag)
            #expect(view.updateTarget(at: point(0), source: tab).isEmpty)
            #expect(view.updateTarget(at: first, source: tab).isEmpty)
            let needsScroll = extraRows > 0 || offlineHosts > 0
            if needsScroll {
                #expect(!view.bounds.contains(point(last)))
                let edge = CGPoint(x: 130, y: view.bounds.maxY - 2)
                for _ in 0..<80 {
                    _ = view.updateTarget(at: edge, source: tab)
                    hosting.layoutSubtreeIfNeeded()
                    if point(last).y <= view.bounds.maxY - 16, table.rowView(atRow: last, makeIfNecessary: false) != nil {
                        break
                    }
                    await Task.yield()
                }
                #expect(view.bounds.contains(point(last)))
            }
            let row = point(last)
            #expect(view.updateTarget(at: row, source: tab) == .move)
            #expect(view.performDrop(at: row, source: tab))
            #expect(!view.performDrop(at: row, source: tab))
            if !needsScroll {
                let blank = CGPoint(x: 130, y: 370)
                #expect(view.updateTarget(at: row, source: tab) == .move)
                #expect(!view.performDrop(at: blank, source: tab))
                #expect(view.updateTarget(at: blank, source: tab) == .move)
                #expect(view.performDrop(at: blank, source: tab))
            }
            #expect(view.updateTarget(at: row, source: tab) == .move)
            current = nil
            #expect(!view.performDrop(at: row, source: tab))
            tab.finishDrag(at: CGPoint(x: 600, y: 600), operation: [], mouseReleased: true)
            #expect(detached)
            #expect(tab.roomDrag == nil)
            try #require(moves.count == (needsScroll ? 1 : 2))
            #expect(moves[0].0 == "HK" && moves[0].1 == target)
            if !needsScroll {
                #expect(moves[1].0 == "HK" && moves[1].1 == nil)
            }
        }

        @Test("Unified Room tab drags promote fallback rows (#8a) and offline/distinct-dir same-Host drops reject physical move (#8b)")
        func unifiedRoomDragPromotesFallbackAndRejectsCrossDirPhysicalMove() async throws {
            _ = NSApplication.shared
            let remote = try drag(pairID: "HK")
            var physicalMoves: [(String?, UUID?)] = []
            var promotions: [(WorkbenchTabDrag, SidebarRoomSelection, UUID)] = []
            var allowPromotion = false
            var allowPhysicalMove = false

            let list = List {
                Text("Host")
                RoomReorderableRows(
                    sessions: remote.options.rooms,
                    sessionName: \.name,
                    selection: { .remote(hostID: "HK", sessionName: $0.name) },
                    roomID: { $0.id },
                    onMove: { _, _ in Issue.record("Unexpected reorder") },
                    rowBackground: { _ in nil }
                ) { room in
                    Text(room.name)
                }
            }
            .listStyle(.sidebar)
            .overlay {
                SidebarAgentTabDrop(
                    currentOptions: { _ in remote.options },
                    move: { _, pairID, roomID in
                        physicalMoves.append((pairID, roomID))
                    },
                    canPromoteFallbackRoom: { _, _, _ in allowPromotion },
                    promoteFallbackRoom: { drag, selection, roomID in
                        promotions.append((drag, selection, roomID))
                    },
                    canPhysicallyMoveTab: { _, _, _ in allowPhysicalMove }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
            }
            .frame(width: 260, height: 240)

            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 260, height: 240), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let hosting = NSHostingView(rootView: list)
            window.contentView = hosting

            func descendant<ViewType: NSView>(_ type: ViewType.Type, in view: NSView) -> ViewType? {
                if let result = view as? ViewType { return result }
                for child in view.subviews {
                    if let result = descendant(type, in: child) { return result }
                }
                return nil
            }
            for _ in 0..<100 {
                hosting.layoutSubtreeIfNeeded()
                if let table = descendant(NSTableView.self, in: hosting), table.numberOfRows == 3, table.rowView(atRow: 2, makeIfNecessary: false) != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let view = try #require(descendant(SidebarAgentTabDrop.DropView.self, in: hosting))
            let table = try #require(descendant(NSTableView.self, in: hosting))
            let targetRowPoint = CGPoint(x: 12, y: view.convert(table.rect(ofRow: 2), from: table).midY)

            // 1. #8b: Offline or distinct/unknown directory cannot promote AND cannot fall back to physical move.
            let fallbackTab = WindowTabDragSource.DragView()
            fallbackTab.tab = remote.drag.tab
            fallbackTab.dragContext = WorkbenchTabContext(
                workspaceID: nil, hostID: "HK", sessionName: "from", onRejected: { },
                roomMoveOptions: { _ in remote.options }, receive: { _, _, _ in false }
            )
            fallbackTab.beginTabDrag(remote.drag)
            #expect(view.updateTarget(at: targetRowPoint, source: fallbackTab).isEmpty)
            #expect(!view.performDrop(at: targetRowPoint, source: fallbackTab))
            #expect(physicalMoves.isEmpty)
            #expect(promotions.isEmpty)

            // 2. Preserved path (#8b): confirmed same-directory physical move succeeds even when promotion is off.
            allowPhysicalMove = true
            #expect(view.updateTarget(at: targetRowPoint, source: fallbackTab) == .move)
            #expect(view.performDrop(at: targetRowPoint, source: fallbackTab))
            #expect(physicalMoves.count == 1)
            fallbackTab.finishDrag(at: .zero, operation: .move, mouseReleased: true)

            // 3. #8a: Unified Room tab drag (explicitDrag, roomDrag == nil) promotes fallback row via both DragView & pasteboard path.
            allowPhysicalMove = false
            allowPromotion = true
            let roomDragPayload = WorkbenchTabDrag(
                workspaceID: nil,
                hostID: "OFFICE",
                sessionName: "other-host",
                tab: .window("@9"),
                agentID: AgentID(hostID: UUID(), paneID: UUID())
            )
            let roomTab = WindowTabDragSource.DragView()
            roomTab.explicitDrag = roomDragPayload
            roomTab.allowsDetach = false
            roomTab.beginTabDrag(roomDragPayload)
            #expect(roomTab.roomDrag == nil)
            #expect(view.updateTarget(at: targetRowPoint, source: roomTab) == .move)
            #expect(view.performDrop(at: targetRowPoint, source: roomTab))
            roomTab.finishDrag(at: .zero, operation: .move, mouseReleased: true)

            // Also verify direct pasteboard WorkbenchTabDrag entry point.
            #expect(view.updateTarget(at: targetRowPoint, workbenchDrag: roomDragPayload) == .move)
            #expect(view.performDrop(at: targetRowPoint, workbenchDrag: roomDragPayload))
            #expect(promotions.count == 2)
            #expect(promotions[0].2 == target)
            #expect(physicalMoves.count == 1)
        }
    }
#endif
