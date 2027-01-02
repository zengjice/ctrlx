import CoreTransferable
import CtrlxCommon
import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxFeature

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct IOSRoomTabDragTests {
    @Test("A shared group confirmation preserves a later private Files group drop", arguments: [false, true])
    func groupConfirmationPreservesPrivateDrop(laterEdit: Bool) async throws {
        let fixture = Fixture(destination: .groupHeader)
        let privateFile = FileBrowserTab(path: "/private")
        let privateID = RoomTabID.file(privateFile.id)
        let model = IOSPaneLinkedTabs(files: [privateFile], browsers: [], simulators: [], windows: fixture.drop.tabs.windows, storedOrder: [], ordersGroups: true)
        let workspace = IOSFileBrowserWorkspace()
        let before = model.topLevelOrder(for: fixture.drop.layout.order + [privateID], stored: [])
        workspace.topLevelTabOrder = before
        let members = Array(fixture.drop.layout.order.dropFirst())
        let drop = IOSRoomTabDrop(hostID: "host", sessionID: fixture.sessionID, tabs: model, layout: fixture.drop.layout, topLevelOrder: before, isConnected: true, destination: .row(fixture.source, members: nil))
        let provider = IOSRoomTabDrag.provider(hostID: "host", sessionID: fixture.sessionID, tab: members[0], group: members)
        let result = try await perform(drop, provider: provider, position: 4)
        guard case let .success(.moveGroup(change?, order)) = result else {
            Issue.record("Expected a shared group move")
            return
        }
        var expected = order
        if laterEdit {
            let local = IOSRoomTabDrag.provider(hostID: "host", sessionID: fixture.sessionID, tab: privateID, group: [privateID])
            let localResult = try await perform(drop, provider: local, position: 4)
            guard case let .success(.moveGroup(nil, localOrder)) = localResult else {
                Issue.record("Expected a private group move")
                return
            }
            workspace.recordGroupOrder(localOrder)
            expected = localOrder
        }
        let confirmed = try #require(model.projecting(change, in: fixture.drop.layout, topLevelOrder: before))
        workspace.recordGroupOrder(order, replacing: before)
        #expect(workspace.topLevelTabOrder == expected)
        let rows = model.sharedEntries(confirmed, topLevelOrder: workspace.topLevelTabOrder)
        #expect(rows.first?.tabs == (laterEdit ? [privateID] : members))
    }

    @Test("Group drags deliver one atomic move even without hover state", arguments: [false, true])
    func movesWholeGroup(toEnd: Bool) async throws {
        let fixture = Fixture(destination: .groupHeader)
        let members = Array(fixture.drop.layout.order.dropFirst())
        var layout = fixture.drop.layout
        if toEnd {
            let moved = layout.apply(.moveGroup(members, before: fixture.source), catalog: layout.order)
            #expect(moved)
        }
        let drop = IOSRoomTabDrop(
            hostID: "host", sessionID: fixture.sessionID, tabs: fixture.drop.tabs, layout: layout, topLevelOrder: [],
            isConnected: true, destination: toEnd ? .end : .row(fixture.source, members: nil)
        )
        let provider = IOSRoomTabDrag.provider(hostID: "host", sessionID: fixture.sessionID, tab: fixture.target, group: members)
        IOSRoomTabDrag.active = nil
        let result = try await perform(drop, provider: provider, position: 4)
        let edit = RoomTabLayout.Edit.moveGroup(members, before: toEnd ? nil : fixture.source, groupID: fixture.drop.layout.groups[members[0]])
        guard case let .success(.moveGroup(actual, localOrder)) = result else {
            Issue.record("Expected a group move")
            return
        }
        #expect(actual == edit)
        let applied = layout.apply(edit, catalog: fixture.drop.layout.order)
        #expect(applied)
        #expect(layout.groups == fixture.drop.layout.groups)
        let entries = fixture.drop.tabs.sharedEntries(layout, topLevelOrder: localOrder)
        #expect(entries.map(\.tabs) == (toEnd ? [[fixture.source], members] : [members, [fixture.source]]))
    }

    @Test("Dropping a terminal onto an automatic Browser header merges ONLY the displayed member, leaving others in Browser")
    func singleMemberMergeOntoAutomaticBrowserGroup() async throws {
        let fixture = Fixture()
        let doc = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "Doc", url: "https://doc.example", isLoading: false, isAgentOwned: false)
        let admin = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "Admin", url: "https://admin.example", isLoading: false, isAgentOwned: false)
        let preview = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "Preview", url: "https://preview.example", isLoading: false, isAgentOwned: false)
        let tabs = IOSPaneLinkedTabs(files: [], browsers: [doc, admin, preview], simulators: [], windows: fixture.drop.tabs.windows, storedOrder: [])
        let catalog = fixture.drop.layout.order + [.browser(doc.id), .browser(admin.id), .browser(preview.id)]
        var layout = RoomTabLayout(order: catalog, revision: 1)
        let browserEntry = try #require(tabs.sharedEntries(layout).first(where: { $0.resourceKind == .browser }))
        let mergeTargets = RoomTabEntry.mergeTargets(for: browserEntry, selected: fixture.source, lastSelected: .browser(preview.id))
        #expect(mergeTargets == [.browser(preview.id)])

        let drop = IOSRoomTabDrop(
            hostID: "host", sessionID: fixture.sessionID, tabs: tabs, layout: layout, topLevelOrder: [],
            isConnected: true, destination: .group(browserEntry.tabs, mergeTargets: mergeTargets)
        )
        let drag = IOSRoomTabDrag.begin(hostID: "host", sessionID: fixture.sessionID, tab: fixture.source)
        defer { IOSRoomTabDrag.active = nil }
        let provider = NSItemProvider()
        provider.register(drag)

        let result = try await perform(drop, provider: provider, position: 22)
        guard case let .success(.shared(edit)) = result else {
            Issue.record("Expected single-member merge edit, got \(result)")
            return
        }
        #expect(edit == .group(fixture.source, with: [.browser(preview.id)]))
        let applied = layout.apply(edit, catalog: catalog, sourcePanes: tabs.sharedSourcePanes)
        #expect(applied)
        let after = tabs.sharedEntries(layout)
        #expect(after.first(where: { $0.resourceKind == .browser })?.tabs == [.browser(doc.id), .browser(admin.id)])
        let manual = try #require(after.first(where: { !$0.isAutomaticGroup && $0.tabs.count == 2 }))
        #expect(manual.tabs == [.browser(preview.id), fixture.source])
    }

    @Test("Moving an automatic resource group requires supportsResourceKindGroups on the Host")
    func resourceKindGroupMoveGatesOnHostCapability() throws {
        let fixture = Fixture()
        let web = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "Preview", url: "https://preview.example", isLoading: false, isAgentOwned: false)
        let tabs = IOSPaneLinkedTabs(files: [], browsers: [web], simulators: [], windows: fixture.drop.tabs.windows, storedOrder: [])
        let catalog = fixture.drop.layout.order + [.browser(web.id)]
        let drag = IOSRoomTabDrag.begin(hostID: "host", sessionID: fixture.sessionID, tab: .browser(web.id), group: [.browser(web.id)])
        defer { IOSRoomTabDrag.active = nil }

        // Older Host omitting supportsResourceKindGroups rejects cleanly
        let legacyLayout = RoomTabLayout(order: catalog, supportsGroupReordering: true, supportsResourceKindGroups: nil)
        let legacyDrop = IOSRoomTabDrop(
            hostID: "host", sessionID: fixture.sessionID, tabs: tabs, layout: legacyLayout, topLevelOrder: [],
            isConnected: true, destination: .row(fixture.source, members: nil)
        )
        #expect(legacyDrop.plan(drag, position: 4, height: 44) == .failure(.groupUnavailable))

        // Updated Host advertising supportsResourceKindGroups accepts and sends resource:browser
        let updatedLayout = RoomTabLayout(order: catalog, supportsGroupReordering: true, supportsResourceKindGroups: true)
        let updatedDrop = IOSRoomTabDrop(
            hostID: "host", sessionID: fixture.sessionID, tabs: tabs, layout: updatedLayout, topLevelOrder: [],
            isConnected: true, destination: .row(fixture.source, members: nil)
        )
        guard case let .success(.moveGroup(edit?, _)) = updatedDrop.plan(drag, position: 4, height: 44) else {
            Issue.record("Expected resource-kind moveGroup edit")
            return
        }
        #expect(edit == .moveGroup([.browser(web.id)], before: fixture.source, groupID: nil, sourcePaneID: ResourceTabKind.browser.autoGroupKey))
    }

    @Test("A private Files group moves locally without entering the Host catalog")
    func movesPrivateGroup() {
        let fixture = Fixture()
        let file = FileBrowserTab(path: "/private", sourcePaneID: "%0")
        var tabs = IOSPaneLinkedTabs(files: [file], browsers: [], simulators: [], windows: fixture.drop.tabs.windows, storedOrder: [])
        let members = [RoomTabID.file(file.id)]
        let drop = IOSRoomTabDrop(hostID: "host", sessionID: fixture.sessionID, tabs: tabs, layout: fixture.drop.layout, topLevelOrder: [], isConnected: false, destination: .row(fixture.source, members: nil))
        let drag = IOSRoomTabDrag.begin(hostID: "host", sessionID: fixture.sessionID, tab: members[0], group: members)
        defer { IOSRoomTabDrag.active = nil }
        guard case let .success(.moveGroup(nil, order)) = drop.plan(drag, position: 4, height: 44) else {
            Issue.record("Expected private group order")
            return
        }
        tabs.ordersGroups = true
        #expect(tabs.sharedEntries(fixture.drop.layout, topLevelOrder: order).first?.tabs == members)
        #expect(fixture.drop.layout.order.allSatisfy { !members.contains($0) })
    }

    @Test("A tab drop commits the expected edit with missing or replaced hover state", arguments: [false, true], [false, true])
    func commitsActualDrop(group: Bool, replacedHover: Bool) async throws {
        let fixture = Fixture()
        let drag = IOSRoomTabDrag.begin(hostID: "host", sessionID: fixture.sessionID, tab: fixture.source)
        defer { IOSRoomTabDrag.active = nil }
        let provider = NSItemProvider()
        provider.register(drag)
        if replacedHover {
            _ = IOSRoomTabDrag.begin(hostID: "host", sessionID: fixture.sessionID, tab: fixture.target)
        } else {
            IOSRoomTabDrag.active = nil
        }
        let hoverID = IOSRoomTabDrag.active?.id

        let result = try await perform(fixture.drop, provider: provider, position: group ? 22 : 40)
        let expected: RoomTabLayout.Edit = group ? .group(fixture.source, with: [fixture.target]) : .moveToEnd(fixture.source, after: fixture.target)
        guard case let .success(.shared(edit)) = result else {
            Issue.record("Expected a shared layout edit, got \(result)")
            return
        }
        #expect(edit == expected)
        #expect(IOSRoomTabDrag.active?.id == hoverID)

        var layout = fixture.drop.layout
        let applied = layout.apply(edit, catalog: [fixture.source, fixture.target])
        #expect(applied)
        #expect(layout.order == [fixture.target, fixture.source])
        if group {
            #expect(layout.groups[fixture.source] != nil && layout.groups[fixture.source] == layout.groups[fixture.target])
        } else {
            #expect(layout.groups.isEmpty)
        }
    }

    @Test("A drop from a different Host or session reports a rejection", arguments: [false, true])
    func rejectsDifferentSession(differentHost: Bool) async throws {
        let fixture = Fixture()
        let drag = IOSRoomTabDrag.begin(
            hostID: differentHost ? "other" : "host", sessionID: differentHost ? fixture.sessionID : UUID(), tab: fixture.source
        )
        IOSRoomTabDrag.active = nil
        let provider = NSItemProvider()
        provider.register(drag)

        let result = try await perform(fixture.drop, provider: provider, position: 22)
        #expect(result == .failure(.differentSession))
    }

    @Test("An outside tab joins on the header and receives guidance on a member row", arguments: [false, true])
    func dropsOnGroup(header: Bool) async throws {
        let fixture = Fixture(destination: header ? .groupHeader : .groupMember)
        let drag = IOSRoomTabDrag.begin(hostID: "host", sessionID: fixture.sessionID, tab: fixture.source)
        IOSRoomTabDrag.active = nil
        let provider = NSItemProvider()
        provider.register(drag)

        let result = try await perform(fixture.drop, provider: provider, position: 22)
        if header {
            let members = fixture.drop.layout.order.filter { $0 != fixture.source }
            #expect(result == .success(.shared(.group(fixture.source, with: members))))
        } else {
            #expect(result == .failure(.outsideGroup))
            #expect(IOSRoomTabDrop.Rejection.outsideGroup.localizedDescription.contains("group header"))
        }
    }

    @Test("Groups containing private Files explain rejection on both the header and member rows", arguments: [false, true])
    func rejectsMixedGroup(header: Bool) async throws {
        let fixture = Fixture()
        let sharedFile = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/Shared"))
        let privateFile = FileBrowserTab(path: "/Private", sourcePaneID: "%1")
        let tabs = IOSPaneLinkedTabs(
            files: [sharedFile, privateFile], browsers: [], simulators: [], windows: fixture.drop.tabs.windows, storedOrder: []
        )
        let group = try #require(tabs.sharedEntries(fixture.drop.layout).first { $0.resourceKind == .files })
        let sharedID = RoomTabID.file(sharedFile.id)
        #expect(Set(group.tabs) == [sharedID, .file(privateFile.id)])
        let drop = IOSRoomTabDrop(
            hostID: "host", sessionID: fixture.sessionID, tabs: tabs, layout: fixture.drop.layout,
            topLevelOrder: [], isConnected: true,
            destination: header ? .group(group.tabs) : .row(sharedID, members: group.tabs)
        )
        let drag = IOSRoomTabDrag.begin(hostID: "host", sessionID: fixture.sessionID, tab: fixture.source)
        defer { IOSRoomTabDrag.active = nil }
        let provider = NSItemProvider()
        provider.register(drag)

        let result = try await perform(drop, provider: provider, position: 22)
        #expect(result == .failure(.privateFiles))
        #expect(IOSRoomTabDrop.Rejection.privateFiles.localizedDescription.contains("private Files tab"))
    }

    @Test("Resource-group members report invalid sorting drops and preserve valid drops")
    func resourceGroupDrops() async throws {
        let fixture = Fixture()
        let sharedFile = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/Shared"))
        let privateFile = FileBrowserTab(path: "/Private", sourcePaneID: "%1")
        let tabs = IOSPaneLinkedTabs(
            files: [sharedFile, privateFile], browsers: [], simulators: [], windows: fixture.drop.tabs.windows, storedOrder: []
        )
        let group = try #require(tabs.sharedEntries(fixture.drop.layout).first { $0.resourceKind == .files })
        let sharedID = RoomTabID.file(sharedFile.id)
        let privateID = RoomTabID.file(privateFile.id)
        #expect(group.tabs == [sharedID, privateID])

        func drop(on destination: IOSRoomTabDrop.Destination) -> IOSRoomTabDrop {
            IOSRoomTabDrop(
                hostID: "host", sessionID: fixture.sessionID, tabs: tabs, layout: fixture.drop.layout,
                topLevelOrder: [], isConnected: true, destination: destination
            )
        }

        let privateProvider = NSItemProvider()
        let privateDrag = IOSRoomTabDrag.begin(hostID: "host", sessionID: fixture.sessionID, tab: privateID)
        defer { IOSRoomTabDrag.active = nil }
        privateProvider.register(privateDrag)
        let outside = drop(on: .row(fixture.source, members: nil))
        for position in [CGFloat(22), 40] {
            let result = try await perform(outside, provider: privateProvider, position: position)
            #expect(result == .failure(.cannotReorder))
        }
        let end = try await perform(drop(on: .end), provider: privateProvider, position: 40)
        #expect(end == .failure(.cannotReorder))

        let member = drop(on: .row(sharedID, members: group.tabs))
        let inside = try await perform(member, provider: privateProvider, position: 4)
        #expect(inside == .success(.moveLinked([.file(privateFile.id), .file(sharedFile.id)])))
        let sameRow = drop(on: .row(privateID, members: group.tabs))
        #expect(sameRow.plan(privateDrag, position: 4, height: 44) == .success(nil))

        let sharedProvider = NSItemProvider()
        let sharedDrag = IOSRoomTabDrag.begin(hostID: "host", sessionID: fixture.sessionID, tab: sharedID)
        sharedProvider.register(sharedDrag)
        let edge = try await perform(outside, provider: sharedProvider, position: 40)
        #expect(edge == .failure(.cannotReorder))
        let center = try await perform(outside, provider: sharedProvider, position: 22)
        #expect(center == .success(.shared(.group(sharedID, with: [fixture.source]))))
    }

    @Test("A decoded payload with the wrong process token cannot commit a layout edit")
    func rejectsForeignProcess() async throws {
        let fixture = Fixture()
        let drag = IOSRoomTabDrag.begin(hostID: "host", sessionID: fixture.sessionID, tab: fixture.source)
        defer { IOSRoomTabDrag.active = nil }
        var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(drag)) as? [String: Any])
        payload["originToken"] = UUID().uuidString
        let data = try JSONSerialization.data(withJSONObject: payload)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: IOSRoomTabDrag.contentType.identifier, visibility: .all) { complete in
            complete(data, nil)
            return nil
        }

        let result = try await perform(fixture.drop, provider: provider, position: 40)
        #expect(result == .failure(.foreignProcess))
        #expect(IOSRoomTabDrag.active?.id == drag.id)
    }

    private func perform(
        _ drop: IOSRoomTabDrop, provider: NSItemProvider, position: CGFloat
    ) async throws -> Result<IOSRoomTabDrop.Action, IOSRoomTabDrop.Rejection> {
        let (results, completion) = AsyncStream<Result<IOSRoomTabDrop.Action, IOSRoomTabDrop.Rejection>>.makeStream()
        let target = IOSTabDropTarget(drop: drop, onHover: { _ in }) { action in
            completion.yield(.success(action))
            completion.finish()
        } onFailure: { rejection in
            completion.yield(.failure(rejection))
            completion.finish()
        }
        let proposal = target.dropUpdated(position: position, height: 44)
        try #require(proposal.operation == .move)
        let accepted = target.performDrop([provider], position: position, height: 44)
        try #require(accepted)
        var iterator = results.makeAsyncIterator()
        return try #require(await iterator.next())
    }

    @MainActor
    private struct Fixture {
        enum Destination {
            case standalone
            case groupMember
            case groupHeader
        }

        let sessionID: UUID
        let source: RoomTabID
        let target: RoomTabID
        let drop: IOSRoomTabDrop

        init(destination: Destination = .standalone) {
            let sessionID = UUID()
            self.sessionID = sessionID
            let ids = (0..<(destination == .standalone ? 2 : 3)).map { _ in UUID() }
            let order = ids.map(RoomTabID.window)
            let source = order[0]
            let target = order[1]
            self.source = source
            self.target = target
            let windows = TmuxWindow.groupPanes(ids.enumerated().map { index, id in
                PaneState(
                    paneId: "%\(index)", sessionName: "work", windowIndex: index, tmuxWindowId: "@\(index)", paneIndex: 0,
                    workspaceIdentity: .init(serverID: "server", sessionID: sessionID, windowID: id, paneID: UUID())
                )
            })
            let group = UUID()
            let members = Array(order.dropFirst())
            let groups = destination == .standalone ? [:] : Dictionary(uniqueKeysWithValues: members.map { ($0, group) })
            let dropDestination: IOSRoomTabDrop.Destination
            switch destination {
            case .standalone: dropDestination = .row(target, members: nil)
            case .groupMember: dropDestination = .row(target, members: members)
            case .groupHeader: dropDestination = .group(members)
            }
            self.drop = IOSRoomTabDrop(
                hostID: "host", sessionID: sessionID,
                tabs: .init(files: [], browsers: [], simulators: [], windows: windows, storedOrder: []),
                layout: .init(order: order, groups: groups), topLevelOrder: [], isConnected: true, destination: dropDestination
            )
        }
    }
}
