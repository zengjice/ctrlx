import Foundation
import Testing
@testable import CtrlxNetworking

struct RoomTabLayoutTests {
    @Test("A source group rejects changed membership and accepts a refreshed whole group", arguments: [false, true])
    func sourceGroupMembership(explicitPane: Bool) {
        let a = RoomTabID.window(UUID()), x = RoomTabID.file(UUID()), y = RoomTabID.file(UUID()), z = RoomTabID.browser(UUID())
        let catalog = [a, x, y, z], sources = [x: "%1", y: "%1", z: "%1"]
        var layout = RoomTabLayout(order: catalog, revision: 2, ordersGroups: true)
        let original = layout
        let stale = layout.apply(.moveGroup([x, y], before: nil, sourcePaneID: explicitPane ? "%1" : nil), catalog: catalog, sourcePanes: sources)
        #expect(!stale && layout == original)
        let fresh = layout.apply(.moveGroup([x, y, z], before: a, sourcePaneID: "%1"), catalog: catalog, sourcePanes: sources)
        #expect(fresh && layout.order == [x, y, z, a])
        #expect(layout.groups.isEmpty)
        let encoded = try? JSONEncoder().encode(RoomTabLayout.Edit.moveGroup([x, y, z], before: a, sourcePaneID: "%1"))
        #expect(encoded.flatMap { try? JSONDecoder().decode(RoomTabLayout.Edit.self, from: $0) } == .moveGroup([x, y, z], before: a, sourcePaneID: "%1"))
    }

    @Test("A stale group move cannot move departed members or a dissolved group", arguments: [2, 3], [false, true])
    func rejectsChangedGroup(size: Int, dissolve: Bool) {
        let a = RoomTabID.file(UUID()), end = RoomTabID.file(UUID()), group = UUID()
        let members = (0..<size).map { _ in RoomTabID.file(UUID()) }
        let catalog = [a] + members + [end]
        var layout = RoomTabLayout(order: catalog, groups: Dictionary(uniqueKeysWithValues: members.map { ($0, group) }))
        let changed = layout.apply(dissolve ? .ungroup(members[0]) : .moveToEnd(members[size - 1], after: end), catalog: catalog)
        #expect(changed)
        let before = layout
        let accepted = layout.apply(.moveGroup(members, before: a, groupID: group), catalog: catalog)
        #expect(!accepted && layout == before)
    }

    @Test("Moving a group preserves current membership and member order")
    func movingWholeGroup() throws {
        let a = RoomTabID.window(UUID()), b = RoomTabID.file(UUID()), c = RoomTabID.browser(UUID())
        let d = RoomTabID.window(UUID()), group = UUID()
        let catalog = [a, b, c, d]
        var layout = RoomTabLayout(order: catalog, groups: [b: group, c: group], revision: 4)
        let moved = layout.apply(.moveGroup([c, b], before: a), catalog: catalog)
        #expect(moved)
        #expect(layout.order == [b, c, a, d])
        #expect(layout.groups == [b: group, c: group])
        #expect(layout.ordersGroups == true)
        #expect(layout.revision == 5)
        let appended = layout.apply(.moveGroup([b, c], before: nil), catalog: catalog)
        #expect(appended)
        #expect(layout.order == [a, d, b, c])
        #expect(try JSONDecoder().decode(RoomTabLayout.self, from: JSONEncoder().encode(layout)) == layout)
    }

    @Test("Group moves reject incomplete membership and stale targets")
    func rejectsStaleGroupMove() {
        let a = RoomTabID.window(UUID()), b = RoomTabID.file(UUID()), c = RoomTabID.browser(UUID())
        let group = UUID(), catalog = [a, b, c]
        let original = RoomTabLayout(order: catalog, groups: [b: group, c: group])
        for edit: RoomTabLayout.Edit in [.moveGroup([b], before: a), .moveGroup([b, c], before: b), .moveGroup([b, c], before: .file(UUID())), .moveGroup([], before: a)] {
            var layout = original
            let applied = layout.apply(edit, catalog: catalog)
            #expect(!applied)
            #expect(layout == original)
        }
    }

    @Test("Older Host layouts do not advertise group ordering or resource-kind groups")
    func oldGroupOrderingCompatibility() throws {
        let data = try JSONSerialization.data(withJSONObject: ["order": [], "groups": [], "revision": 0])
        let old = try JSONDecoder().decode(RoomTabLayout.self, from: data)
        #expect(old.supportsGroupReordering == nil && old.ordersGroups == nil && old.supportsResourceKindGroups == nil)
        #expect(old.reconciled(with: []).supportsResourceKindGroups == nil)
        let current = RoomTabLayout()
        #expect(current.supportsGroupReordering == true && current.supportsResourceKindGroups == true)
    }

    @Test("ResourceTabKind canonical order and autoGroupKey round-trip cleanly")
    func resourceKindAutoGroupKeys() {
        #expect(ResourceTabKind.canonicalGroupOrder == [.files, .browser, .simulator])
        #expect(ResourceTabKind.canonicalGroupKeys == ["resource:files", "resource:browser", "resource:simulator"])
        for kind in ResourceTabKind.canonicalGroupOrder {
            #expect(ResourceTabKind(autoGroupKey: kind.autoGroupKey) == kind)
        }
        #expect(ResourceTabKind(autoGroupKey: "%1") == nil)
    }

    @Test("Resource descriptors and requests support optional sourceRoomID with legacy JSON compatibility")
    func resourceSourceRoomIDWireCompatibility() throws {
        let roomID = UUID()
        let sessionID = UUID()
        let tabID = UUID()
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let request = ResourceTabRequest(sessionID: sessionID, operation: .open(kind: .browser, location: "https://example.com"), sourceRoomID: roomID)
        #expect(try decoder.decode(ResourceTabRequest.self, from: encoder.encode(request)).sourceRoomID == roomID)
        let legacyRequest = ResourceTabRequest(sessionID: sessionID, operation: .open(kind: .files, location: nil))
        #expect(try decoder.decode(ResourceTabRequest.self, from: encoder.encode(legacyRequest)).sourceRoomID == nil)

        let file = HostFileTab(id: tabID, sessionName: "main", initialDirectory: "/repo", resourceSessionID: sessionID, sourceRoomID: roomID)
        #expect(try decoder.decode(HostFileTab.self, from: encoder.encode(file)).sourceRoomID == roomID)

        let browser = RemoteBrowserTab(id: tabID, sessionName: "main", title: "Preview", url: "https://example.com", isLoading: false, isAgentOwned: false, resourceSessionID: sessionID, sourceRoomID: roomID)
        #expect(try decoder.decode(RemoteBrowserTab.self, from: encoder.encode(browser)).sourceRoomID == roomID)

        let sim = RemoteSimulatorTab(id: tabID, sessionName: "main", title: "iPhone", runtime: "iOS 18", isPrimary: true, resourceSessionID: sessionID, sourceRoomID: roomID)
        #expect(try decoder.decode(RemoteSimulatorTab.self, from: encoder.encode(sim)).sourceRoomID == roomID)
    }

    @Test("WorkspaceRoomTabLayout supports single-member merge, whole-group move, ungroup, offline member preservation, and legacy decoding")
    func workspaceRoomTabLayoutLifecycle() throws {
        let hostA = UUID(), hostB = UUID(), sessionA = UUID(), sessionB = UUID()
        let dev = WorkspaceRoomTabID.agent(AgentID(hostID: hostA, paneID: UUID()))
        let offlineAgent = WorkspaceRoomTabID.agent(AgentID(hostID: hostB, paneID: UUID()))
        let doc = WorkspaceRoomTabID.resource(.init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()))
        let admin = WorkspaceRoomTabID.resource(.init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()))
        let preview = WorkspaceRoomTabID.resource(.init(hostID: hostB, sessionID: sessionB, kind: .browser, tabID: UUID()))
        let sim = WorkspaceRoomTabID.resource(.init(hostID: hostB, sessionID: sessionB, kind: .simulator, tabID: UUID()))
        let onlineCatalog = [dev, doc, admin, preview, sim]

        var layout = WorkspaceRoomTabLayout()
        // Merge dev with ONLY displayed member `preview` (leaving doc & admin in automatic Browser group)
        let grouped = layout.apply(.group(dev, with: [preview]), catalog: onlineCatalog)
        #expect(grouped)
        let groupID = try #require(layout.groups[preview])
        #expect(layout.groups == [preview: groupID, dev: groupID])

        // Move automatic Browser group ([doc, admin]) before the manual group
        let movedBrowser = layout.apply(.moveGroup([doc, admin], before: preview, resourceKind: .browser), catalog: onlineCatalog)
        #expect(movedBrowser)
        #expect(layout.ordersGroups == true)
        #expect(layout.order.prefix(2) == [doc, admin])

        // Preserve offline-Host manual group peer when editing an unrelated online tab
        let offlineGroup = UUID()
        var crossHost = WorkspaceRoomTabLayout(
            order: [dev, offlineAgent, sim],
            groups: [dev: offlineGroup, offlineAgent: offlineGroup],
            ordersGroups: true
        )
        let movedSim = crossHost.apply(.moveGroup([sim], before: dev, resourceKind: .simulator), catalog: [dev, sim])
        #expect(movedSim)
        #expect(crossHost.groups[dev] == offlineGroup && crossHost.groups[offlineAgent] == offlineGroup)
        #expect(crossHost.order == [sim, offlineAgent, dev])

        // Ungroup returns `preview` to automatic Browser group
        let ungrouped = layout.apply(.ungroup(preview), catalog: onlineCatalog)
        #expect(ungrouped)
        #expect(layout.groups.isEmpty)

        // Codable round-trip & validation
        let validated = try layout.validated()
        #expect(try JSONDecoder().decode(WorkspaceRoomTabLayout.self, from: JSONEncoder().encode(validated)) == validated)

        // Legacy snapshot JSON without supportsTabLayout / tabLayout decodes cleanly
        let legacySnapshotJSON = Data(#"{"revision":2,"rooms":[]}"#.utf8)
        let decodedSnapshot = try JSONDecoder().decode(WorkspaceRoomsSnapshot.self, from: legacySnapshotJSON)
        #expect(decodedSnapshot.supportsTabLayout == nil)
        #expect(decodedSnapshot.revision == 2)
    }

    @Test("Half-offline manual group still allows moving its online member's automatic resource group while preserving the offline manual pairing")
    func halfOfflineManualGroupAllowsAutomaticResourceMove() {
        let hostA = UUID(), hostB = UUID(), sessionA = UUID(), sessionB = UUID()
        let dev = WorkspaceRoomTabID.agent(AgentID(hostID: hostA, paneID: UUID()))
        let offlineFile = WorkspaceRoomTabID.resource(.init(hostID: hostB, sessionID: sessionB, kind: .files, tabID: UUID()))
        let onlineBrowser = WorkspaceRoomTabID.resource(.init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()))
        let secondBrowser = WorkspaceRoomTabID.resource(.init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()))
        let manualGroup = UUID()

        var layout = WorkspaceRoomTabLayout(
            order: [dev, offlineFile, onlineBrowser, secondBrowser],
            groups: [offlineFile: manualGroup, onlineBrowser: manualGroup],
            ordersGroups: true
        )
        // Host B is offline -> only [dev, onlineBrowser, secondBrowser] are online.
        // Visually, onlineBrowser is a lone online member of manualGroup, so it displays in automatic Browser with secondBrowser.
        let onlineCatalog = [dev, onlineBrowser, secondBrowser]
        let moved = layout.apply(
            .moveGroup([onlineBrowser, secondBrowser], before: dev, resourceKind: .browser),
            catalog: onlineCatalog
        )
        #expect(moved)
        // Both browsers moved before dev while the offline manual group pairing remains intact for when Host B returns.
        #expect(layout.groups[offlineFile] == manualGroup && layout.groups[onlineBrowser] == manualGroup)
        let onlineOrder = layout.ordered(onlineCatalog)
        #expect(onlineOrder == [onlineBrowser, secondBrowser, dev])
    }

    @Test("Offline tabs preserve their original relative slots when online tabs reorder around them")
    func offlineTabPreservesOriginalSlotAcrossReorders() {
        let hostA = UUID(), hostB = UUID()
        let a = WorkspaceRoomTabID.agent(AgentID(hostID: hostA, paneID: UUID()))
        let b = WorkspaceRoomTabID.agent(AgentID(hostID: hostB, paneID: UUID()))
        let c = WorkspaceRoomTabID.agent(AgentID(hostID: hostA, paneID: UUID()))
        var layout = WorkspaceRoomTabLayout(order: [a, b, c], ordersGroups: true)

        // With B offline, move C before A -> B must stay at slot 1 rather than being pushed to the tail.
        let moved = layout.apply(.move(c, before: a), catalog: [a, c])
        #expect(moved)
        #expect(layout.order == [c, b, a])
        #expect(layout.ordered([a, b, c]) == [c, b, a])
    }

    @Test("Moving a single tab past an automatic resource group sets ordersGroups while Agent-only reorders keep ordersGroups unset")
    func singleTabMoveAcrossAutomaticResourceGroupSetsOrdersGroups() {
        let hostA = UUID(), sessionA = UUID()
        let devA = WorkspaceRoomTabID.agent(AgentID(hostID: hostA, paneID: UUID()))
        let devB = WorkspaceRoomTabID.agent(AgentID(hostID: hostA, paneID: UUID()))
        let browser1 = WorkspaceRoomTabID.resource(.init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()))
        let browser2 = WorkspaceRoomTabID.resource(.init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()))
        let catalog = [devA, devB, browser1, browser2]

        // Preserved path: reordering two Agents among themselves does not force ordersGroups.
        var agentOnly = WorkspaceRoomTabLayout(order: catalog)
        let movedAgent = agentOnly.apply(.move(devB, before: devA), catalog: catalog)
        #expect(movedAgent)
        #expect(agentOnly.ordersGroups == nil)
        #expect(agentOnly.order == [devB, devA, browser1, browser2])

        // Moving devA before the FIRST automatic resource group (no earlier auto group crossed) also keeps ordersGroups nil.
        var beforeFirstAuto = WorkspaceRoomTabLayout(order: catalog)
        let movedBeforeFirstAuto = beforeFirstAuto.apply(.move(devA, before: browser1, groupMembership: .leave), catalog: catalog)
        #expect(movedBeforeFirstAuto)
        #expect(beforeFirstAuto.ordersGroups == nil)
        #expect(beforeFirstAuto.order == [devB, devA, browser1, browser2])

        // Mixed manual group + automatic group with ordersGroups == nil:
        // Grouping devB with browser1 leaves underlying order [devA, files, browser1, devB] while visually Manual precedes Files.
        // Moving devA before Files must initialize visual order first -> [browser1, devB, devA, files] and keep ordersGroups == nil.
        let files = WorkspaceRoomTabID.resource(.init(hostID: hostA, sessionID: sessionA, kind: .files, tabID: UUID()))
        let mixedCatalog = [devA, devB, files, browser1]
        var mixed = WorkspaceRoomTabLayout()
        let grouped = mixed.apply(.group(devB, with: [browser1]), catalog: mixedCatalog)
        #expect(grouped && mixed.ordersGroups == nil)
        let movedPastManual = mixed.apply(.move(devA, before: files, groupMembership: .leave), catalog: mixedCatalog)
        #expect(movedPastManual)
        #expect(mixed.ordersGroups == nil)
        #expect(mixed.order == [browser1, devB, devA, files])

        // Dragging devA below Browser header (.moveToEnd after last Browser member) enables ordersGroups.
        var afterBrowser = WorkspaceRoomTabLayout(order: [devA, browser1, browser2])
        let movedAfter = afterBrowser.apply(.moveToEnd(devA, after: browser2, groupMembership: .leave), catalog: [devA, browser1, browser2])
        #expect(movedAfter)
        #expect(afterBrowser.ordersGroups == true)
        #expect(afterBrowser.order == [browser1, browser2, devA])

        // Dragging devA to trailing .end (.moveToEnd after nil) past Browser enables ordersGroups.
        var atEnd = WorkspaceRoomTabLayout(order: [devA, browser1, browser2])
        let movedEnd = atEnd.apply(.moveToEnd(devA, after: nil, groupMembership: .leave), catalog: [devA, browser1, browser2])
        #expect(movedEnd)
        #expect(atEnd.ordersGroups == true)
        #expect(atEnd.order == [browser1, browser2, devA])
    }

    @Test("First cross-Host single-tab drag seeds canonical Files -> Browser order before moving, and intra-group member reorder leaves ordersGroups unset")
    func firstCrossHostDragSeedsCanonicalOrderAndIntraGroupKeepsDefault() {
        let hostA = UUID(), hostB = UUID(), sessionA = UUID(), sessionB = UUID()
        let dev = WorkspaceRoomTabID.agent(AgentID(hostID: hostA, paneID: UUID()))
        let browser1 = WorkspaceRoomTabID.resource(.init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()))
        let browser2 = WorkspaceRoomTabID.resource(.init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()))
        let filesHostB = WorkspaceRoomTabID.resource(.init(hostID: hostB, sessionID: sessionB, kind: .files, tabID: UUID()))
        // Raw catalog has Host A Browser BEFORE Host B Files; visual order before drag is Dev -> Files -> Browser.
        let nonCanonicalCatalog = [dev, browser1, filesHostB]

        // Moving Dev after Browser must seed [dev, filesHostB, browser1] first -> [filesHostB, browser1, dev].
        var afterBrowser = WorkspaceRoomTabLayout()
        let movedAfter = afterBrowser.apply(.moveToEnd(dev, after: browser1, groupMembership: .leave), catalog: nonCanonicalCatalog)
        #expect(movedAfter)
        #expect(afterBrowser.ordersGroups == true)
        #expect(afterBrowser.order == [filesHostB, browser1, dev])

        // Moving Dev before Browser must seed [dev, filesHostB, browser1] first -> [filesHostB, dev, browser1].
        var beforeBrowser = WorkspaceRoomTabLayout()
        let movedBefore = beforeBrowser.apply(.move(dev, before: browser1, groupMembership: .leave), catalog: nonCanonicalCatalog)
        #expect(movedBefore)
        #expect(beforeBrowser.ordersGroups == true)
        #expect(beforeBrowser.order == [filesHostB, dev, browser1])

        // Intra-group reorder inside automatic Browser must NOT enable ordersGroups or scramble Files vs Browser.
        var intraGroup = WorkspaceRoomTabLayout()
        let reordered = intraGroup.apply(.move(browser2, before: browser1, groupMembership: .leave), catalog: [dev, browser1, browser2, filesHostB])
        #expect(reordered)
        #expect(intraGroup.ordersGroups == nil)
    }

    @Test("Intra-group reorder after custom group ordering replaces only that group's slots and preserves capsule position")
    func intraGroupReorderPreservesCustomCapsulePosition() {
        let hostA = UUID(), hostB = UUID(), sessionA = UUID(), sessionB = UUID()
        let dev = WorkspaceRoomTabID.agent(AgentID(hostID: hostA, paneID: UUID()))
        let browserA = WorkspaceRoomTabID.resource(.init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()))
        let browserB = WorkspaceRoomTabID.resource(.init(hostID: hostB, sessionID: sessionB, kind: .browser, tabID: UUID()))
        let files = WorkspaceRoomTabID.resource(.init(hostID: hostA, sessionID: sessionA, kind: .files, tabID: UUID()))

        // Saved custom order has Browser(A) at slot 0 before Dev and Files; newly opened Browser(B) arrives at end of catalog.
        var layout = WorkspaceRoomTabLayout(order: [browserA, dev, files], ordersGroups: true)
        let catalog = [browserA, dev, files, browserB]

        // Dragging Browser(A) after Browser(B) must keep Browser's anchor at slot 0: [browserB, dev, files, browserA].
        let movedAfter = layout.apply(.moveToEnd(browserA, after: browserB, groupMembership: .leave), catalog: catalog)
        #expect(movedAfter)
        #expect(layout.order == [browserB, dev, files, browserA])

        // Dragging Browser(A) back before Browser(B) restores [browserA, dev, files, browserB].
        let movedBefore = layout.apply(.move(browserA, before: browserB, groupMembership: .leave), catalog: catalog)
        #expect(movedBefore)
        #expect(layout.order == [browserA, dev, files, browserB])

        // Manual group intra-group reorder with interleaved slot also keeps group anchor before Files.
        let groupID = UUID()
        var manual = WorkspaceRoomTabLayout(
            order: [dev, files, browserA],
            groups: [dev: groupID, browserA: groupID],
            ordersGroups: true
        )
        let manualReordered = manual.apply(.moveToEnd(dev, after: browserA, groupMembership: .keep), catalog: [dev, files, browserA])
        #expect(manualReordered)
        #expect(manual.order == [browserA, files, dev])
        #expect(manual.groups == [dev: groupID, browserA: groupID])

        // Preserved path: leaving the manual group moves dev after files and dissolves the group.
        let leftManual = manual.apply(.moveToEnd(dev, after: files, groupMembership: .leave), catalog: [dev, files, browserA])
        #expect(leftManual)
        #expect(manual.groups.isEmpty)
        #expect(manual.order == [browserA, files, dev])
    }

    @Test
    func closingGroupMemberRestoresAutomaticGrouping() {
        let a = RoomTabID.file(UUID()), b = RoomTabID.window(UUID()), c = RoomTabID.file(UUID())
        let group = UUID()
        let layout = RoomTabLayout(order: [b, a, c], groups: [a: group, b: group], revision: 3)
        let visible = layout.reconciled(with: [a, c])
        #expect(visible.order == [a, c])
        #expect(visible.groups.isEmpty)
        #expect(visible.revision == 3)
    }

    @Test
    func movingToSectionEndUsesAnchorAndExtractsSingleMember() {
        let a = RoomTabID.file(UUID()), b = RoomTabID.window(UUID()), c = RoomTabID.file(UUID())
        let d = RoomTabID.browser(UUID())
        let group = UUID()
        let catalog = [a, b, c, d]
        var layout = RoomTabLayout(order: catalog, groups: [a: group, b: group, c: group])
        let moved = layout.apply(.moveToEnd(a, after: b), catalog: catalog)
        #expect(moved)
        #expect(layout.order == [b, a, c, d])
        #expect(layout.groups == [b: group, c: group])
    }

    @Test
    func mixedTabGroupsSurviveRoundTripAndMoveAsExpected() throws {
        let terminal = RoomTabID.window(UUID())
        let shell = RoomTabID.window(UUID())
        let file = RoomTabID.file(UUID())
        let browser = RoomTabID.browser(UUID())
        let catalog = [terminal, shell, file, browser]
        var layout = RoomTabLayout()

        let grouped = layout.apply(.group(terminal, with: [file, browser]), catalog: catalog)
        #expect(grouped)
        #expect(layout.order == [shell, file, browser, terminal])
        let group = try #require(layout.groups[terminal])
        #expect(layout.groups == [terminal: group, file: group, browser: group])

        let reordered = layout.apply(.move(terminal, before: browser), catalog: catalog)
        #expect(reordered)
        #expect(layout.groups[terminal] == group)
        #expect(layout.order == [shell, file, terminal, browser])
        let extracted = layout.apply(.move(terminal, before: shell), catalog: catalog)
        #expect(extracted)
        #expect(layout.groups[terminal] == nil)
        let dissolved = layout.apply(.ungroup(browser), catalog: catalog)
        #expect(dissolved)
        #expect(layout.groups.isEmpty)
        #expect(layout.revision == 4)
        #expect(try JSONDecoder().decode(RoomTabLayout.self, from: JSONEncoder().encode(layout)) == layout)
    }

    @Test
    func staleOrForeignIDsCannotChangeLayout() {
        let window = RoomTabID.window(UUID())
        let file = RoomTabID.file(UUID())
        let foreign = RoomTabID.window(UUID())
        let catalog = [window, file]
        var layout = RoomTabLayout(order: [file, window, foreign])
        let original = layout
        let grouped = layout.apply(.group(window, with: [file, foreign]), catalog: catalog)
        #expect(!grouped)
        let movedForeign = layout.apply(.move(foreign, before: file), catalog: catalog)
        #expect(!movedForeign)
        let movedBeforeForeign = layout.apply(.move(file, before: foreign), catalog: catalog)
        #expect(!movedBeforeForeign)
        #expect(layout == original)
        #expect(layout.ordered(catalog) == [file, window])
    }

    @Test
    func tabLayoutEditScopeIsOptionalOnTheWire() throws {
        let sessionID = UUID()
        let a = RoomTabID.window(UUID()), b = RoomTabID.window(UUID())
        let edit = RoomTabLayout.Edit.move(b, before: a)
        let request = EditRoomTabLayout(sessionID: sessionID, edit: edit, visibleWindows: [a, b])
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        #expect(try decoder.decode(EditRoomTabLayout.self, from: encoder.encode(request)) == request)
        let unscoped = EditRoomTabLayout(sessionID: sessionID, edit: edit)
        #expect(try decoder.decode(EditRoomTabLayout.self, from: encoder.encode(unscoped)).visibleWindows == nil)
    }

    @Test
    func moveGroupMembershipIsOptionalOnTheWire() throws {
        enum LegacyEdit: Codable, Equatable {
            case moveToEnd(RoomTabID, after: RoomTabID?)
        }

        let a = RoomTabID.file(UUID()), b = RoomTabID.file(UUID())
        let legacy = LegacyEdit.moveToEnd(a, after: b)
        let edit = RoomTabLayout.Edit.moveToEnd(a, after: b, groupMembership: .keep)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        #expect(try decoder.decode(RoomTabLayout.Edit.self, from: encoder.encode(legacy)) == .moveToEnd(a, after: b))
        let encoded = try encoder.encode(edit)
        #expect(try decoder.decode(RoomTabLayout.Edit.self, from: encoded) == edit)
        #expect(try decoder.decode(LegacyEdit.self, from: encoded) == legacy)
    }

    @Test
    func pairedSnapshotCarriesTheHostLayoutAndOlderSnapshotsDecode() throws {
        let id = UUID()
        let layout = RoomTabLayout(order: [.window(UUID())], revision: 3)
        let state = SessionStateMessage(
            pairId: "",
            paneStates: [:],
            supportsResourceRoomAttribution: true,
            sessionTabLayouts: [id: layout]
        )
        let paired = try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(state.withPairId("viewer")))
        #expect(paired.pairId == "viewer")
        #expect(paired.supportsResourceRoomAttribution == true)
        #expect(paired.sessionTabLayouts == [id: layout])
        let older = SessionStateMessage(pairId: "older", paneStates: [:])
        let decodedOlder = try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(older))
        #expect(decodedOlder.sessionTabLayouts == nil)
        #expect(decodedOlder.supportsResourceRoomAttribution == nil)
    }
}
