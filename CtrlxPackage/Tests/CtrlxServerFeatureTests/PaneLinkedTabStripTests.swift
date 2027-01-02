@testable import CtrlxCore
import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
struct PaneLinkedTabStripTests {
    @Test("Group title follows a member and keeps that member when selection moves outside the group")
    func groupTitleFollowsSelection() throws {
        let tabs = RoomFileTabsState()
        let group = UUID()
        let first = TabDragPayload.window("@1")
        let second = TabDragPayload.window("@2")
        let outside = TabDragPayload.window("@3")
        tabs.manualTabGroups = [first: group, second: group]
        let members = [first, second]
        let entries = tabs.tabStripEntries(members + [outside])
        let selection = try #require(RoomTabEntry.groupSelection(second, in: entries))
        #expect(selection.group == .manual(group))
        #expect(RoomTabEntry.groupSelection(outside, in: entries) == nil)
        #expect(RoomTabEntry.titleMember(in: members, selected: second, lastSelected: first) == second)
        #expect(RoomTabEntry.titleMember(in: members, selected: outside, lastSelected: selection.tab) == second)
        #expect(RoomTabEntry.titleMember(in: [first], selected: outside, lastSelected: selection.tab) == nil)
    }

    @Test("Dissolving two members does not confuse equal retained slots with an unchanged resource group")
    func dissolvedGroupsWithEqualIndex() {
        let tabs = RoomFileTabsState(), b = TabDragPayload.window("@1"), group = UUID()
        let x = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/x"))
        let s = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/s"))
        let yID = UUID(), tID = UUID()
        let xp = TabDragPayload.file(x.id), yp = TabDragPayload.browser(yID), sp = TabDragPayload.file(s.id), tp = TabDragPayload.browser(tID)
        let ids: [TabDragPayload: RoomTabID] = [b: .window(UUID()), xp: .file(x.id), yp: .browser(yID), sp: .file(s.id), tp: .browser(tID)]
        tabs.tabOrder = [xp, yp, b, sp, tp]
        tabs.directoryTabs = [x.id: x, s.id: s]
        tabs.sharedOrdersTabGroups = true
        tabs.sharedManualTabGroups = [xp: group, yp: group]
        var layout = RoomTabLayout(order: tabs.tabOrder.compactMap { ids[$0] }, groups: [.file(x.id): group, .browser(yID): group], revision: 3, ordersGroups: true)
        let shared = SharedWorkbenchTabLayout(snapshot: .init(ids: ids, layout: layout)) { edit, _, _, _, done in
            let applied = layout.apply(edit, catalog: layout.order)
            #expect(applied)
            tabs.recordTabDrop(xp, at: .before(b))
            done()
        }
        let hover = WorkbenchTabHover(tab: xp, placement: .before(b), sourcePaneID: ResourceTabKind.files.autoGroupKey, sharedTabID: .file(x.id))
        let line = TabStripInsertion.resolve(hover, order: tabs.tabOrder, tabs: tabs, paneOrder: ResourceTabKind.canonicalGroupKeys, shared: shared, sessionOrder: tabs.tabOrder)
        let accepted = shared.drop(xp, at: .before(b), order: tabs.tabOrder)
        #expect(accepted)
        let updated = SharedWorkbenchTabLayout.Snapshot(ids: ids, layout: layout)
        tabs.sharedManualTabGroups = updated.groups
        let rows = tabs.tabStripEntries(tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: updated))
        #expect(rows.map(\.tabs) == [[yp, tp], [xp, sp], [b]])
        #expect(line == .init(row: .tab(b), side: .before))
    }

    @Test("A returning member marks the new position of an existing resource group")
    func returningMemberMovesExistingSourceGroup() throws {
        let tabs = RoomFileTabsState(), a = TabDragPayload.window("@1"), b = TabDragPayload.window("@2"), c = TabDragPayload.window("@3")
        let s = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/s")), x = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/x"))
        let sp = TabDragPayload.file(s.id), xp = TabDragPayload.file(x.id), y = TabDragPayload.file(UUID()), z = TabDragPayload.file(UUID()), group = UUID()
        let ids: [TabDragPayload: RoomTabID] = [a: .window(UUID()), b: .window(UUID()), c: .window(UUID()), sp: .file(s.id), xp: .file(x.id), y: .file(UUID()), z: .file(UUID())]
        tabs.tabOrder = [a, b, c, sp, xp, y, z]
        tabs.directoryTabs = [s.id: s, x.id: x]
        var layout = try RoomTabLayout(order: tabs.tabOrder.compactMap { ids[$0] }, groups: [#require(ids[xp]): group, #require(ids[y]): group, #require(ids[z]): group], revision: 2, ordersGroups: true)
        tabs.sharedManualTabGroups = [xp: group, y: group, z: group]
        tabs.sharedOrdersTabGroups = true
        let shared = SharedWorkbenchTabLayout(snapshot: .init(ids: ids, layout: layout)) { edit, _, _, _, done in
            let applied = layout.apply(edit, catalog: layout.order)
            #expect(applied)
            tabs.recordTabDrop(xp, at: .before(b))
            done()
        }
        let hover = WorkbenchTabHover(tab: xp, placement: .before(b), sourcePaneID: ResourceTabKind.files.autoGroupKey, sharedTabID: .file(x.id))
        let line = TabStripInsertion.resolve(hover, order: tabs.tabOrder, tabs: tabs, paneOrder: ResourceTabKind.canonicalGroupKeys, shared: shared, sessionOrder: tabs.tabOrder)
        let accepted = shared.drop(xp, at: .before(b), order: tabs.tabOrder)
        #expect(accepted)
        let updated = SharedWorkbenchTabLayout.Snapshot(ids: ids, layout: layout)
        tabs.sharedManualTabGroups = updated.groups
        let rows = tabs.tabStripEntries(tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: updated))
        #expect(rows.map(\.id) == [.tab(a), .group(.resource(.files)), .tab(b), .tab(c), .group(.manual(group))])
        #expect(line == .init(row: .tab(a), side: .after))
    }

    @Test("A restored resource group uses the complete interleaved strip for its insertion line")
    func restoredSourceGroupBetweenTerminals() throws {
        let tabs = RoomFileTabsState(), a = TabDragPayload.window("@1"), b = TabDragPayload.window("@2"), c = TabDragPayload.window("@3")
        let s = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/s"))
        let xID = UUID(), yID = UUID(), zID = UUID()
        let sp = TabDragPayload.file(s.id), xp = TabDragPayload.browser(xID), y = TabDragPayload.browser(yID), z = TabDragPayload.browser(zID), group = UUID()
        let ids: [TabDragPayload: RoomTabID] = [a: .window(UUID()), b: .window(UUID()), c: .window(UUID()), sp: .file(s.id), xp: .browser(xID), y: .browser(yID), z: .browser(zID)]
        tabs.tabOrder = [a, sp, b, c, xp, y, z]
        tabs.directoryTabs = [s.id: s]
        var layout = try RoomTabLayout(order: tabs.tabOrder.compactMap { ids[$0] }, groups: [#require(ids[xp]): group, #require(ids[y]): group, #require(ids[z]): group], revision: 2, ordersGroups: true)
        tabs.sharedManualTabGroups = [xp: group, y: group, z: group]
        tabs.sharedOrdersTabGroups = true
        let shared = SharedWorkbenchTabLayout(snapshot: .init(ids: ids, layout: layout)) { edit, _, _, _, done in
            let applied = layout.apply(edit, catalog: layout.order)
            #expect(applied)
            tabs.recordTabDrop(xp, at: .before(c))
            done()
        }
        let hover = WorkbenchTabHover(tab: xp, placement: .before(c), sourcePaneID: ResourceTabKind.browser.autoGroupKey, sharedTabID: .browser(xID))
        let line = TabStripInsertion.resolve(hover, order: tabs.tabOrder, tabs: tabs, paneOrder: ResourceTabKind.canonicalGroupKeys, shared: shared, sessionOrder: tabs.tabOrder)
        let accepted = shared.drop(xp, at: .before(c), order: tabs.tabOrder)
        #expect(accepted)
        let updated = SharedWorkbenchTabLayout.Snapshot(ids: ids, layout: layout)
        tabs.sharedManualTabGroups = updated.groups
        let rows = tabs.tabStripEntries(tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: updated))
        #expect(rows.map(\.id) == [.tab(a), .group(.resource(.files)), .tab(b), .group(.resource(.browser)), .tab(c), .group(.manual(group))])
        #expect(line == .init(row: .tab(b), side: .after))
    }

    @Test("Group ordering moves automatic groups before standalone tabs and previews the same slot")
    func movesAutomaticGroup() throws {
        let tabs = RoomFileTabsState()
        let a = TabDragPayload.window("@1"), b = TabDragPayload.window("@2")
        let file = FileBrowserTab(path: "/file", sourcePaneID: "%1")
        let x = TabDragPayload.file(file.id)
        tabs.directoryTabs[file.id] = file
        let order = [a, b, x]
        let hover = WorkbenchTabHover(tab: x, placement: .before(a), sourcePaneID: ResourceTabKind.files.autoGroupKey, group: [x])
        #expect(TabStripInsertion.resolve(hover, order: order, tabs: tabs, paneOrder: ResourceTabKind.canonicalGroupKeys) == .init(row: .tab(a), side: .before))
        let entries = try #require(RoomTabEntry.movingGroup([x], before: a, in: tabs.tabStripEntries(order)))
        tabs.ordersTabGroups = true
        #expect(tabs.tabStripEntries(entries.flatMap(\.tabs)).map(\.id) == [.group(.resource(.files)), .tab(a), .tab(b)])
        let saved = LayoutSnapshotMapper.snapshot(from: tabs, fileBrowser: nil, tabOrder: entries.flatMap(\.tabs)) { id in id == "@1" ? 1 : 2 }
        #expect(saved.ordersTabGroups == true)
    }

    @Test("Group drags preserve membership and cannot move between native workspaces")
    func groupDragScope() {
        let a = TabDragPayload.window("@1"), b = TabDragPayload.window("@2")
        let context = WorkbenchTabContext(workspaceID: nil, hostID: "host", sessionName: "work", onRejected: { }, receive: { _, _, _ in false })
        var drag = context.drag(a)
        drag.group = [a, b]
        #expect(context.hover(drag, at: .end([a, b, .git]))?.group == [a, b])
        #expect(context.hover(drag, at: .group([.git])) == nil)
        #expect(context.hover(drag, at: .before(.git, within: [.git])) == nil)
        let other = WorkbenchTabContext(workspaceID: UUID(), hostID: "host", sessionName: "work", onRejected: { }, receive: { _, _, _ in false })
        #expect(other.hover(drag, at: .end([.git])) == nil)
    }

    @Test("Ungrouping or adding a terminal keeps automatic groups behind numbered terminal slots in Files -> Browser -> Simulator order")
    func sharedOrderKeepsAutomaticGroupsBehindTerminals() {
        let tabs = RoomFileTabsState()
        let panes = (1...3).map { index in
            PaneState(paneId: "%\(index)", sessionName: "work", windowIndex: index, tmuxWindowId: "@\(index)", paneIndex: 0)
        }
        let a = TabDragPayload.window("@1"), b = TabDragPayload.window("@2"), c = TabDragPayload.window("@3")
        let aID = RoomTabID.window(UUID()), bID = RoomTabID.window(UUID()), cID = RoomTabID.window(UUID())
        let left = FileBrowserTab(path: "/left", sourcePaneID: "%1")
        let webID = UUID()
        tabs.directoryTabs[left.id] = left
        let x = TabDragPayload.file(left.id), y = TabDragPayload.browser(webID)
        let xID = RoomTabID.file(left.id), yID = RoomTabID.browser(webID)
        let ids = [a: aID, b: bID, c: cID, x: xID, y: yID]
        let catalog = [aID, bID, xID, yID]
        func displayed(_ layout: RoomTabLayout, _ order: [TabDragPayload]) -> [TabDragPayload] {
            let snapshot = SharedWorkbenchTabLayout.Snapshot(ids: ids, layout: layout)
            let displayedOrder = tabs.presentedTabOrder(order, panes: panes, layout: snapshot)
            tabs.sharedManualTabGroups = snapshot.groups
            return tabs.tabStripEntries(displayedOrder).flatMap(\.tabs)
        }

        var layout = RoomTabLayout(order: catalog)
        let grouped = layout.apply(.group(xID, with: [aID]), catalog: catalog)
        #expect(grouped && displayed(layout, [a, b, x, y]) == [a, x, b, y])
        let ungrouped = layout.apply(.ungroup(aID), catalog: catalog)
        #expect(ungrouped && displayed(layout, [a, x, b, y]) == [a, b, x, y])

        layout = .init(order: catalog)
        let moved = layout.apply(.move(bID, before: aID), catalog: catalog)
        #expect(moved && displayed(layout, [a, b, x, y, c]) == [b, a, c, x, y])
        let local = TabDragPayload.browser(UUID())
        #expect(displayed(layout, [a, b, c, local, x, y]) == [b, a, c, x, local, y])
    }

    @Test("Leaving a manual group previews the file's restored automatic Files position")
    func restoredPaneDropPreview() {
        let tabs = RoomFileTabsState()
        let a = TabDragPayload.window("@1"), b = TabDragPayload.window("@2"), c = TabDragPayload.window("@3")
        let file = FileBrowserTab(path: "/project", sourcePaneID: "%1")
        let source = TabDragPayload.file(file.id)
        tabs.directoryTabs[file.id] = file
        let group = UUID()
        tabs.manualTabGroups = [source: group, c: group]
        tabs.tabOrder = [a, b, source, c]
        let hover = WorkbenchTabHover(tab: source, placement: .before(b), sourcePaneID: ResourceTabKind.files.autoGroupKey)
        let marker = TabStripInsertion.resolve(hover, order: tabs.tabOrder, tabs: tabs, paneOrder: ResourceTabKind.canonicalGroupKeys)
        #expect(marker == TabStripInsertion(row: .group(.manual(group)), side: .after))
        #expect(tabs.manualTabGroups == [source: group, c: group])

        tabs.recordTabDrop(source, at: hover.placement)
        #expect(tabs.tabStripEntries(tabs.tabOrder).map(\.id) == [.tab(a), .tab(b), .tab(c), .group(.resource(.files))])
    }

    @Test("A cross-split drop next to a group member previews the group's new position")
    func retainedManualGroupDropPreview() {
        let tabs = RoomFileTabsState()
        let file = FileBrowserTab(path: "/project", sourcePaneID: "%1")
        let source = TabDragPayload.file(file.id), terminal = TabDragPayload.window("@2")
        let right: [TabDragPayload] = [.git, terminal]
        let group = UUID()
        tabs.directoryTabs[file.id] = file
        tabs.tabOrder = [source] + right
        tabs.manualTabGroups = [source: group, .git: group]

        let hover = WorkbenchTabHover(tab: source, placement: .before(.git), sourcePaneID: ResourceTabKind.files.autoGroupKey)
        #expect(TabStripInsertion.resolve(hover, order: right, tabs: tabs, paneOrder: ResourceTabKind.canonicalGroupKeys) == .init(row: .tab(.git), side: .before))

        tabs.recordTabDrop(source, at: hover.placement)
        let entries = tabs.tabStripEntries(tabs.tabOrder)
        #expect(entries.map(\.id) == [.group(.manual(group)), .tab(terminal)])
        #expect(entries.first?.tabs == [source, .git])
    }

    @Test("A trailing drop skips the last group member when it returns to its automatic Files group", arguments: [false, true], [false, true])
    func trailingDropPreviewsDissolvingGroup(isShared: Bool, hasLeadingTab: Bool) {
        let tabs = RoomFileTabsState()
        let a = TabDragPayload.window("@1"), b = TabDragPayload.window("@2")
        let file = FileBrowserTab(path: "/project", sourcePaneID: "%1")
        let x = TabDragPayload.file(file.id)
        let group = UUID()
        let aID = RoomTabID.window(UUID()), xID = RoomTabID.file(file.id)
        let ids = [a: aID, x: xID]
        let catalog = [xID, aID]
        var layout = RoomTabLayout(order: catalog, groups: [xID: group, aID: group], revision: 1)
        let shared = SharedWorkbenchTabLayout(snapshot: .init(ids: ids, layout: layout)) { edit, _, _, _, confirm in
            let applied = layout.apply(edit, catalog: catalog)
            #expect(applied)
            tabs.sharedManualTabGroups = SharedWorkbenchTabLayout.Snapshot(ids: ids, layout: layout).groups
            confirm()
        }
        if isShared {
            tabs.sharedManualTabGroups = shared.snapshot.groups
        } else {
            tabs.manualTabGroups = [a: group, x: group]
        }
        tabs.directoryTabs[file.id] = file
        let leading: [TabDragPayload] = hasLeadingTab ? [b] : []
        tabs.tabOrder = leading + [x, a]

        let placement = WorkbenchTabDropPlacement.end(tabs.tabStripEntries(tabs.tabOrder).flatMap(\.tabs))
        let hover = WorkbenchTabHover(tab: a, placement: placement, sourcePaneID: nil)
        let marker = TabStripInsertion.resolve(hover, order: tabs.tabOrder, tabs: tabs, paneOrder: ResourceTabKind.canonicalGroupKeys, shared: isShared ? shared : nil)
        #expect(marker == (hasLeadingTab ? .init(row: .tab(b), side: .after) : .init(row: .group(.manual(group)), side: .before)))

        if isShared {
            #expect(shared.drop(a, at: placement, order: tabs.tabOrder) { tabs.recordTabDrop(a, at: placement) })
        } else {
            tabs.recordTabDrop(a, at: placement)
        }
        let displayed = tabs.tabStripEntries(tabs.tabOrder)
        #expect(displayed.map(\.id) == leading.map { .tab($0) } + [.tab(a), .group(.resource(.files))])
    }

    @Test("Restored resource groups preview their position after the surviving top-level tabs", arguments: [false, true], [false, true])
    func restoredPaneInsertionStaysAfterTerminals(isShared: Bool, groupBeforeTerminal: Bool) {
        let tabs = RoomFileTabsState()
        let first = FileBrowserTab(path: "/first", sourcePaneID: "%1")
        let webID = UUID()
        let x = TabDragPayload.file(first.id), y = TabDragPayload.browser(webID), b = TabDragPayload.window("@2")
        tabs.directoryTabs = [first.id: first]
        tabs.tabOrder = groupBeforeTerminal ? [x, y, b] : [b, x, y]

        let group = UUID()
        let xID = RoomTabID.file(first.id), yID = RoomTabID.browser(webID), bID = RoomTabID.window(UUID())
        let ids = [x: xID, y: yID, b: bID]
        let catalog = tabs.tabOrder.compactMap { ids[$0] }
        var layout = RoomTabLayout(order: catalog, groups: [xID: group, yID: group], revision: 1)
        let shared = SharedWorkbenchTabLayout(snapshot: .init(ids: ids, layout: layout)) { edit, _, _, _, confirm in
            let applied = layout.apply(edit, catalog: catalog)
            #expect(applied)
            tabs.sharedManualTabGroups = SharedWorkbenchTabLayout.Snapshot(ids: ids, layout: layout).groups
            confirm()
        }
        if isShared {
            tabs.sharedManualTabGroups = shared.snapshot.groups
        } else {
            tabs.manualTabGroups = [x: group, y: group]
        }

        let placement = WorkbenchTabDropPlacement.end(tabs.tabStripEntries(tabs.tabOrder).flatMap(\.tabs))
        let hover = WorkbenchTabHover(tab: x, placement: placement, sourcePaneID: ResourceTabKind.files.autoGroupKey)
        let marker = TabStripInsertion.resolve(hover, order: tabs.tabOrder, tabs: tabs, paneOrder: ResourceTabKind.canonicalGroupKeys, shared: isShared ? shared : nil)
        let expected = groupBeforeTerminal ? TabStripInsertion(row: .tab(b), side: .after) : .init(row: .group(.manual(group)), side: .before)
        #expect(marker == expected)

        if isShared {
            #expect(shared.drop(x, at: placement, order: tabs.tabOrder) { tabs.recordTabDrop(x, at: placement) })
        } else {
            tabs.recordTabDrop(x, at: placement)
        }
        let displayed = tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: isShared ? .init(ids: ids, layout: layout) : nil)
        #expect(tabs.tabStripEntries(displayed).map(\.id) == [.tab(b), .group(.resource(.files)), .group(.resource(.browser))])
    }

    @Test("A dissolving manual group uses a surviving resource group as its preview anchor", arguments: [false, true], [false, true])
    func paneInsertionPrefersSurvivingGroup(isShared: Bool, anchorPrecedesSource: Bool) {
        let tabs = RoomFileTabsState()
        let file = FileBrowserTab(path: "/anchor", sourcePaneID: "%1")
        let webID = UUID(), simID = UUID()
        tabs.directoryTabs = [file.id: file]
        tabs.remoteSimulatorTabs[simID] = .init(id: simID, sessionName: "work", title: "iPhone", runtime: "iOS", isPrimary: true)
        let a = anchorPrecedesSource ? TabDragPayload.file(file.id) : TabDragPayload.browser(simID)
        let b = TabDragPayload.browser(webID)
        let c = anchorPrecedesSource ? TabDragPayload.browser(simID) : TabDragPayload.file(file.id)
        let anchorKind: ResourceTabKind = anchorPrecedesSource ? .files : .simulator
        let sourceKind: ResourceTabKind = anchorPrecedesSource ? .simulator : .files
        tabs.tabOrder = [b, c, a]

        let group = UUID()
        let aID: RoomTabID = anchorPrecedesSource ? .file(file.id) : .browser(simID)
        let bID = RoomTabID.browser(webID)
        let cID: RoomTabID = anchorPrecedesSource ? .browser(simID) : .file(file.id)
        let ids = [a: aID, b: bID, c: cID]
        let catalog = [bID, cID, aID]
        var layout = RoomTabLayout(order: catalog, groups: [bID: group, cID: group], revision: 1)
        let shared = SharedWorkbenchTabLayout(snapshot: .init(ids: ids, layout: layout)) { edit, _, _, _, confirm in
            let applied = layout.apply(edit, catalog: catalog)
            #expect(applied)
            tabs.sharedManualTabGroups = SharedWorkbenchTabLayout.Snapshot(ids: ids, layout: layout).groups
            confirm()
        }
        if isShared {
            tabs.sharedManualTabGroups = shared.snapshot.groups
        } else {
            tabs.manualTabGroups = [b: group, c: group]
        }

        let placement = WorkbenchTabDropPlacement.end([b, c])
        let hover = WorkbenchTabHover(tab: c, placement: placement, sourcePaneID: sourceKind.autoGroupKey)
        let marker = TabStripInsertion.resolve(hover, order: tabs.tabOrder, tabs: tabs, paneOrder: ResourceTabKind.canonicalGroupKeys, shared: isShared ? shared : nil)
        #expect(marker == .init(row: .group(.resource(anchorKind)), side: anchorPrecedesSource ? .after : .before))

        if isShared {
            #expect(shared.drop(c, at: placement, order: tabs.tabOrder) { tabs.recordTabDrop(c, at: placement) })
        } else {
            tabs.recordTabDrop(c, at: placement)
        }
        let displayed = tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: isShared ? .init(ids: ids, layout: layout) : nil)
        #expect(tabs.tabStripEntries(displayed).map(\.id) == ResourceTabKind.canonicalGroupOrder.map { .group(.resource($0)) })
    }

    @Test("Transient tab order restores without recreating content, including delayed catalogs")
    func restoredOrder() throws {
        let tabs = RoomFileTabsState()
        let file = FileBrowserTab(path: "/project", sourcePaneID: "%1")
        var web = BrowserTab(url: URL(fileURLWithPath: "/unused"), sourcePaneID: "%1")
        web.isAgentBrowser = true
        tabs.directoryTabs[file.id] = file
        tabs.openFileTabs = [.init(id: file.id, path: "/project", directoryPath: "/project", isDirectory: true)]
        tabs.openBrowserTabs = [web]
        tabs.tabOrder = [.browser(web.id), .file(file.id)]
        let snapshot = LayoutSnapshotMapper.snapshot(from: tabs, fileBrowser: nil, windowIndexForId: { _ in nil })
        let decoded = try JSONDecoder().decode(SavedFolderLayout.self, from: JSONEncoder().encode(snapshot))
        #expect(decoded.browserTabs.isEmpty)
        #expect(decoded.linkedTabOrder == [.browser(web.id), .file(file.id)])
        #expect(!SavedFolderLayout(linkedTabOrder: [.browser(web.id)]).isEmpty)
        #expect(SavedFolderLayout().isEmpty)
        let restored = RoomFileTabsState()
        LayoutSnapshotMapper.apply(decoded, to: restored, fileBrowser: nil, windowIdForIndex: { _ in nil }, makeBrowserState: { BrowserTabState(initialURL: $0.url) })
        #expect(restored.openBrowserTabs.isEmpty)
        restored.recordVisibleTabOrder([.file(file.id)])
        #expect(restored.tabOrder == [.browser(web.id), .file(file.id)])
        restored.openBrowserTabs = [web]
        restored.directoryTabs[file.id]?.restoreSourcePane("%1")
        let order = TabDragPayload.reconciledOrder(windowIds: [], fileTabIds: [file.id], browserTabIds: [web.id], storedOrder: restored.tabOrder, includeFileExplorer: false, includeGit: false)
        // Canonical Files -> Browser order
        #expect(restored.groupedTabOrder(order) == [.file(file.id), .browser(web.id)])
    }

    @Test("Mac grouping separates Files, Browser, and Simulator in canonical order while preserving sourcePaneID")
    func groupingAndDrop() {
        let tabs = RoomFileTabsState()
        let file = FileBrowserTab(path: "/project", sourcePaneID: "%1")
        let web = UUID(), sim = UUID(), other = UUID()
        tabs.directoryTabs[file.id] = file
        tabs.remoteBrowserTabs[web] = .init(id: web, sessionName: "work", windowID: "@1", title: "Web", url: "about:blank", isLoading: false, isAgentOwned: false, sourcePaneID: "%1")
        tabs.remoteSimulatorTabs[sim] = .init(id: sim, sessionName: "work", windowID: "@1", sourcePaneID: "%1", title: "Phone", runtime: "iOS", isPrimary: true)
        tabs.remoteBrowserTabs[other] = .init(id: other, sessionName: "work", windowID: "@1", title: "Other pane", url: "about:blank", isLoading: false, isAgentOwned: false, sourcePaneID: "%2")
        let order: [TabDragPayload] = [.browser(sim), .window("@1"), .browser(other), .file(file.id), .browser(web)]
        #expect(tabs.groupedTabOrder(order) == [.window("@1"), .file(file.id), .browser(other), .browser(web), .browser(sim)])
        #expect(tabs.tabStripEntries(tabs.groupedTabOrder(order)).map(\.id) == [
            .tab(.window("@1")),
            .group(.resource(.files)),
            .group(.resource(.browser)),
            .group(.resource(.simulator)),
        ])
        #expect(!tabs.canReorder(.browser(sim), before: .file(file.id)))
        #expect(tabs.canReorder(.browser(web), before: .browser(other)))
        #expect(!tabs.canReorder(.file(file.id), before: .window("@1")))
        #expect(!tabs.canReorder(.window("@1"), before: .file(file.id)))
        #expect(tabs.canReorder(.window("@1"), before: .window("@2")))
        #expect(tabs.sourcePaneID(for: .browser(sim)) == "%1")
        #expect(tabs.sourcePaneID(for: .browser(other)) == "%2")
    }

    @Test("Keyboard navigation uses displayed resource and manual groups and returns to sourcePaneID at resource boundary", arguments: [false, true])
    func navigationUsesDisplayedGroups(shared: Bool) {
        let tabs = RoomFileTabsState()
        let first = FileBrowserTab(path: "/first", sourcePaneID: "%1")
        let second = FileBrowserTab(path: "/second", sourcePaneID: "%2")
        let automatic = FileBrowserTab(path: "/automatic", sourcePaneID: "%1")
        for file in [first, second, automatic] {
            tabs.directoryTabs[file.id] = file
        }
        let x = TabDragPayload.file(first.id)
        let y = TabDragPayload.file(second.id)
        let sourceChild = TabDragPayload.file(automatic.id)
        let terminal = TabDragPayload.window("@1")
        let group = UUID()
        if shared {
            tabs.sharedManualTabGroups = [x: group, y: group]
        } else {
            tabs.manualTabGroups = [x: group, y: group]
        }
        let entries = tabs.tabStripEntries([terminal, x, sourceChild, y])
        #expect(RoomTabEntry.navigationDestination(from: x, in: entries, direction: 1, sourcePane: tabs.sourcePaneID(for:)) == .tab(y))
        #expect(RoomTabEntry.navigationDestination(from: y, in: entries, direction: -1, sourcePane: tabs.sourcePaneID(for:)) == .tab(x))
        #expect(RoomTabEntry.navigationDestination(from: y, in: entries, direction: 1, sourcePane: tabs.sourcePaneID(for:)) == .tab(terminal))
        #expect(RoomTabEntry.navigationDestination(from: terminal, in: entries, direction: -1, sourcePane: tabs.sourcePaneID(for:)) == .tab(y))
        #expect(RoomTabEntry.navigationDestination(from: sourceChild, in: entries, direction: 1, sourcePane: tabs.sourcePaneID(for:)) == .sourcePane("%1"))
        #expect(RoomTabEntry.navigationDestination(from: sourceChild, in: entries, direction: -1, sourcePane: tabs.sourcePaneID(for:)) == .sourcePane("%1"))

        // Manual resource or resource whose source pane is closed (sourcePane returns nil) falls back to adjacent displayed tab instead of dead-ending.
        let manual = FileBrowserTab(path: "/manual")
        tabs.directoryTabs[manual.id] = manual
        let manualPayload = TabDragPayload.file(manual.id)
        let mixedEntries = tabs.tabStripEntries([terminal, manualPayload, x, y])
        // Default tabStripEntries order puts automatic Files after top-level tabs/manual groups: [terminal, manual([x, y]), files([manualPayload])].
        #expect(RoomTabEntry.navigationDestination(from: manualPayload, in: mixedEntries, direction: 1, sourcePane: { _ in nil }) == .tab(terminal))
        #expect(RoomTabEntry.navigationDestination(from: manualPayload, in: mixedEntries, direction: -1, sourcePane: { _ in nil }) == .tab(y))
        #expect(RoomTabEntry.navigationDestination(from: sourceChild, in: entries, direction: 1, sourcePane: { _ in nil }) == .tab(terminal))
    }

    @Test("OpenFileTab and PendingBrowserURLPrompt freeze Room and pane attribution across later context switches")
    func frozenRoomAttributionOnPrivateFilesAndURLPrompts() throws {
        let roomID = UUID(), hostID = UUID(), sessionID = UUID(), paneUUID = UUID()
        let fileTab = OpenFileTab(
            path: "/repo/README.md",
            directoryPath: "/repo",
            isDirectory: false,
            sourcePaneID: "%4",
            sourcePaneUUID: paneUUID,
            sourceRoomID: roomID
        )
        #expect(fileTab.sourcePaneID == "%4")
        #expect(fileTab.sourcePaneUUID == paneUUID)
        #expect(fileTab.sourceRoomID == roomID)

        let prompt = PendingBrowserURLPrompt(
            url: try #require(URL(string: "https://example.com/docs")),
            sessionName: "main",
            windowId: "@1",
            hostId: "pair-b",
            paneID: "%4",
            sourceRoomID: roomID,
            sourceHostID: hostID,
            sourceSessionID: sessionID
        )
        #expect(prompt.sourceRoomID == roomID)
        #expect(prompt.sourceHostID == hostID)
        #expect(prompt.sourceSessionID == sessionID)
    }

    @Test("Unified WorkspaceRoom keyboard navigation advances across Agents and cross-Host resources and returns to live source Agents")
    func unifiedRoomNavigationOrderAndDeadSourceFallback() {
        let hostA = UUID(), hostB = UUID(), sessionA = UUID(), sessionB = UUID()
        let devA = WorkspaceRoomTabID.agent(AgentID(hostID: hostA, paneID: UUID()))
        let reviewB = WorkspaceRoomTabID.agent(AgentID(hostID: hostB, paneID: UUID()))
        let manualBrowser = WorkspaceRoomTabID.resource(.init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()))
        let agentSim = WorkspaceRoomTabID.resource(.init(hostID: hostB, sessionID: sessionB, kind: .simulator, tabID: UUID()))

        let entries: [RoomTabEntry<WorkspaceRoomTabID>] = [
            .tab(devA),
            .tab(reviewB),
            .group(.resource(.browser), [manualBrowser]),
            .group(.resource(.simulator), [agentSim]),
        ]

        // Manual resource (sourcePane == nil) advances cleanly to Simulator and back to reviewB
        #expect(RoomTabEntry.navigationDestination(from: manualBrowser, in: entries, direction: 1, sourcePane: { _ in nil }) == .tab(agentSim))
        #expect(RoomTabEntry.navigationDestination(from: manualBrowser, in: entries, direction: -1, sourcePane: { _ in nil }) == .tab(reviewB))
        // Live Agent-owned resource returns to its source Agent at boundary
        #expect(RoomTabEntry.navigationDestination(from: agentSim, in: entries, direction: -1, sourcePane: { $0 == agentSim ? "agent-b" : nil }) == .sourcePane("agent-b"))
        // Offline/closed source Agent falls back to adjacent displayed entry
        #expect(RoomTabEntry.navigationDestination(from: agentSim, in: entries, direction: -1, sourcePane: { _ in nil }) == .tab(manualBrowser))
    }

    @Test("LayoutSnapshotMapper persists private OpenFileTab attribution and keeps same-path files separated across Rooms")
    func layoutPersistencePreservesPrivateFileAttribution() throws {
        let roomA = UUID(), roomB = UUID(), paneUUID = UUID()
        let folderFile = OpenFileTab(path: "/repo/README.md", directoryPath: "/repo")
        let roomAFile = OpenFileTab(
            path: "/repo/README.md",
            directoryPath: "/repo",
            sourcePaneID: "%3",
            sourcePaneUUID: paneUUID,
            sourceRoomID: roomA
        )
        let roomBFile = OpenFileTab(
            path: "/repo/README.md",
            directoryPath: "/repo",
            sourceRoomID: roomB
        )

        let tabs = RoomFileTabsState()
        tabs.openFileTabs = [folderFile, roomAFile, roomBFile]
        tabs.tabOrder = [.file(folderFile.id), .file(roomAFile.id), .file(roomBFile.id)]

        let snapshot = LayoutSnapshotMapper.snapshot(from: tabs, fileBrowser: nil, windowIndexForId: { _ in nil })
        let decoded = try JSONDecoder().decode(SavedFolderLayout.self, from: JSONEncoder().encode(snapshot))
        #expect(decoded.fileTabs.count == 3)

        let restored = RoomFileTabsState()
        LayoutSnapshotMapper.apply(
            decoded,
            to: restored,
            fileBrowser: nil,
            windowIdForIndex: { _ in nil },
            makeBrowserState: { BrowserTabState(initialURL: $0.url) }
        )
        #expect(restored.openFileTabs.count == 3)
        let restoredRoomA = try #require(restored.openFileTabs.first(where: { $0.id == roomAFile.id }))
        #expect(restoredRoomA.sourceRoomID == roomA)
        #expect(restoredRoomA.sourcePaneID == "%3")
        #expect(restoredRoomA.sourcePaneUUID == paneUUID)
        let restoredRoomB = try #require(restored.openFileTabs.first(where: { $0.id == roomBFile.id }))
        #expect(restoredRoomB.sourceRoomID == roomB)
        let restoredFolder = try #require(restored.openFileTabs.first(where: { $0.id == folderFile.id }))
        #expect(restoredFolder.sourceRoomID == nil && restoredFolder.sourcePaneID == nil)

        // Preserved path: legacy SavedFileTab JSON without attribution fields decodes cleanly and still deduplicates Folder-only duplicates.
        let legacyJSON = Data(#"{"id":"\#(UUID().uuidString)","path":"/repo/LEGACY.md","directoryPath":"/repo"}"#.utf8)
        let legacyDecoded = try JSONDecoder().decode(SavedFileTab.self, from: legacyJSON)
        #expect(legacyDecoded.sourceRoomID == nil && legacyDecoded.sourcePaneID == nil && legacyDecoded.sourcePaneUUID == nil)
    }

    @Test("LayoutSnapshotMapper merge, reorder, and editor exclusion keep same-path Room files distinct while deduplicating Folder files")
    func layoutMergePreservesCrossRoomSamePathPrivateFiles() {
        let roomA = UUID(), roomB = UUID()
        let folderFile = SavedFileTab(id: UUID(), path: "/repo/README.md", directoryPath: "/repo")
        let roomAFile = SavedFileTab(id: UUID(), path: "/repo/README.md", directoryPath: "/repo", sourceRoomID: roomA)
        let roomBFile = SavedFileTab(id: UUID(), path: "/repo/README.md", directoryPath: "/repo", sourceRoomID: roomB)
        let duplicateFolderFile = SavedFileTab(id: UUID(), path: "/repo/README.md", directoryPath: "/repo")

        let saved = SavedFolderLayout(
            fileTabs: [folderFile, roomAFile],
            tabOrder: [.file(id: folderFile.id), .file(id: roomAFile.id)],
            selectedLeft: .file(id: roomAFile.id)
        )
        let draftRoomB = SavedFolderLayout(
            fileTabs: [roomBFile, duplicateFolderFile],
            tabOrder: [.file(id: roomBFile.id), .file(id: duplicateFolderFile.id)],
            selectedLeft: .file(id: roomBFile.id)
        )

        // addingEarlyTabs keeps Room B distinct from Room A and Folder, preserves Room B's selection,
        // and still deduplicates the unattributed Folder duplicate onto folderFile.id.
        let merged = LayoutSnapshotMapper.addingEarlyTabs(from: draftRoomB, to: saved)
        #expect(Set(merged.fileTabs.map(\.id)) == [folderFile.id, roomAFile.id, roomBFile.id])
        #expect(merged.selectedLeft == .file(id: roomBFile.id))

        // applyingPrivateTabOrder preserves distinct Room A vs Room B entries instead of remapping Room B onto Room A.
        let reorderDraft = SavedFolderLayout(
            fileTabs: [roomBFile, roomAFile],
            tabOrder: [.file(id: roomBFile.id), .file(id: roomAFile.id)]
        )
        let reordered = LayoutSnapshotMapper.applyingPrivateTabOrder(from: reorderDraft, to: merged)
        #expect(reordered.tabOrder == [.file(id: folderFile.id), .file(id: roomBFile.id), .file(id: roomAFile.id)])

        // excludingEditors for Folder-closed path removes only the unattributed Folder file and preserves Room A & Room B files.
        let afterFolderClose = LayoutSnapshotMapper.excludingEditors(at: ["/repo/README.md"], from: merged)
        #expect(Set(afterFolderClose.fileTabs.map(\.id)) == [roomAFile.id, roomBFile.id])

        // Closing Room A's private file excludes ONLY Room A on saved-layout merge (never resurrects),
        // while keeping same-path Room B and Folder files intact.
        let roomAKey = LayoutSnapshotMapper.FileAttributionKey(roomAFile)
        let mergedBeforeExclude = LayoutSnapshotMapper.addingEarlyTabs(from: SavedFolderLayout(), to: merged)
        let afterRoomAClose = LayoutSnapshotMapper.excludingEditors(matching: [roomAKey], from: mergedBeforeExclude)
        #expect(Set(afterRoomAClose.fileTabs.map(\.id)) == [folderFile.id, roomBFile.id])

        // Reopening Room A's file removes its closed key so it is preserved again.
        var closedKeys: Set<LayoutSnapshotMapper.FileAttributionKey> = [roomAKey]
        closedKeys.remove(roomAKey)
        let afterReopen = LayoutSnapshotMapper.excludingEditors(matching: closedKeys, from: mergedBeforeExclude)
        #expect(Set(afterReopen.fileTabs.map(\.id)) == [folderFile.id, roomAFile.id, roomBFile.id])
    }
}
