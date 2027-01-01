@testable import CtrlxCore
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@Suite("Tmux window reorder")
@MainActor
struct WindowReorderTests {
    @Test("Moving between rooms serializes both layouts and appends after resources, even on a return visit")
    func agentTabMoveOrder() throws {
        try withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let from = UUID(), to = UUID(), window = UUID(), group = UUID()
            let moved = RoomTabID.window(window), other = RoomTabID.window(UUID()), sourceFile = RoomTabID.file(UUID())
            let first = RoomTabID.file(UUID()), second = RoomTabID.file(UUID())
            let old = [
                from: RoomTabLayout(order: [moved, sourceFile], revision: 4),
                to: RoomTabLayout(order: [moved, second, first, other], groups: [second: group, first: group], revision: 9),
            ]
            @Dependency(PreferencesService.self) var preferences
            try preferences.setData(JSONEncoder().encode(old), "sessionTabLayouts")
            let layouts = HostRoomTabLayouts()
            try layouts.beginMove(between: [from, to])
            #expect(throws: (any Error).self) { try layouts.beginMove(between: [from, UUID()]) }
            #expect(throws: (any Error).self) { try layouts.beginMove(between: [to, UUID()]) }
            let catalog = [other, moved, first, second]
            try layouts.recordMove(from: from, to: to, window: window, catalogs: [from: [sourceFile], to: catalog])
            layouts.endMove(between: [from, to])
            let saved = HostRoomTabLayouts()
            let source = saved.snapshot(sessionID: from, catalog: [sourceFile])
            let target = saved.snapshot(sessionID: to, catalog: catalog)
            #expect(source.order == [sourceFile])
            #expect(source.revision == 5)
            #expect(target.order == [second, first, other, moved])
            #expect(target.revision == 10)
            #expect(target.groups == [first: group, second: group])
        }
    }

    @Test("Detaching an earlier terminal cannot swap untouched resource groups during the first group move", arguments: [false, true], [1, 2])
    func detachedTerminalKeepsDisplayedSourceOrder(detached: Bool, membersPerKind: Int) async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), group = UUID(), tabs = RoomFileTabsState()
            let early = TabDragPayload.window("@1"), current = TabDragPayload.window("@2")
            let earlyID = RoomTabID.window(UUID()), currentID = RoomTabID.window(UUID())
            let fileItems = (0..<membersPerKind).map { FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/first-\($0)")) }
            let browserIDs = (0..<membersPerKind).map { _ in UUID() }
            let m = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/m")), n = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/n"))
            let mp = TabDragPayload.file(m.id), np = TabDragPayload.file(n.id), mID = RoomTabID.file(m.id), nID = RoomTabID.file(n.id)
            let catalog = [earlyID, currentID] + fileItems.map { RoomTabID.file($0.id) } + browserIDs.map(RoomTabID.browser) + [mID, nID]
            let panes = Dictionary(uniqueKeysWithValues:
                fileItems.map { (RoomTabID.file($0.id), ResourceTabKind.files.autoGroupKey) }
                    + browserIDs.map { (RoomTabID.browser($0), ResourceTabKind.browser.autoGroupKey) }
            )
            let layout = RoomTabLayout(order: catalog, groups: [mID: group, nID: group], revision: 3)
            var ids: [TabDragPayload: RoomTabID] = [early: earlyID, current: currentID, mp: mID, np: nID]
            for file in fileItems { ids[.file(file.id)] = .file(file.id) }
            for bid in browserIDs { ids[.browser(bid)] = .browser(bid) }
            let snapshot = SharedWorkbenchTabLayout.Snapshot(ids: ids, layout: layout, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys)
            tabs.directoryTabs = Dictionary(uniqueKeysWithValues: (fileItems + [m, n]).map { ($0.id, $0) })
            tabs.sharedManualTabGroups = snapshot.groups
            tabs.tabOrder = (detached ? [current] : [early, current]) + [mp, np] + fileItems.map { .file($0.id) } + browserIDs.map(TabDragPayload.browser)
            let before = tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: snapshot)
            let originalKinds = tabs.tabStripEntries(before).compactMap(\.resourceKind)
            #expect(originalKinds == [.files, .browser])
            var request: EditRoomTabLayout?, confirmation: (@MainActor () -> Void)?
            let shared = SharedWorkbenchTabLayout(snapshot: snapshot) { edit, initial, windows, _, done in
                request = .init(sessionID: session, edit: edit, initialOrder: initial, visibleWindows: windows, initialOrderRevision: layout.revision)
                confirmation = done
            }
            #expect(tabs.moveGroup([mp, np], at: .before(current), visible: before, sessionOrder: before, shared: shared))
            @Dependency(PreferencesService.self) var preferences
            try preferences.setData(JSONEncoder().encode([session: layout]), "sessionTabLayouts")
            let store = HostRoomTabLayouts()
            try await store.apply(#require(request), catalog: catalog, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys) { _ in nil }
            let saved = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            let rows = RoomTabEntry.grouped(saved.order, preserveGroupPositions: true) { tab in
                saved.groups[tab].map(RoomTabGroup.manual)
                    ?? panes[tab].flatMap(ResourceTabKind.init(autoGroupKey:)).map(RoomTabGroup.resource)
            }
            #expect(rows.compactMap(\.resourceKind) == originalKinds)
            #expect(Array(rows.prefix(3).map(\.tabs)) == [[earlyID], [mID, nID], [currentID]])
            tabs.sharedOrdersTabGroups = true
            confirmation?()
            let after = tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: .init(ids: ids, layout: saved, sourcePanes: panes))
            #expect(tabs.tabStripEntries(after).compactMap(\.resourceKind) == originalKinds)
        }
    }

    @Test("A first resource-group move preserves a detached window before untouched resource groups", arguments: [false, true], [false, true])
    func unseededSourceMoveKeepsHiddenRows(savedLayout: Bool, windowVisible: Bool) async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), tabs = RoomFileTabsState()
            let w = TabDragPayload.window("@1"), wID = RoomTabID.window(UUID())
            let r = TabDragPayload.window("@2"), rID = RoomTabID.window(UUID())
            let d = TabDragPayload.window("@3"), dID = RoomTabID.window(UUID())
            let s = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/source"))
            let xID = UUID(), yID = UUID()
            let sp = TabDragPayload.file(s.id), xp = TabDragPayload.browser(xID), yp = TabDragPayload.browser(yID)
            let sID = RoomTabID.file(s.id), bxID = RoomTabID.browser(xID), byID = RoomTabID.browser(yID)
            let catalog = [wID, rID, sID, dID, bxID, byID]
            let panes = [sID: ResourceTabKind.files.autoGroupKey, bxID: ResourceTabKind.browser.autoGroupKey, byID: ResourceTabKind.browser.autoGroupKey]
            @Dependency(PreferencesService.self) var preferences
            if savedLayout {
                try preferences.setData(JSONEncoder().encode([session: RoomTabLayout(order: catalog, revision: 3)]), "sessionTabLayouts")
            }
            let store = HostRoomTabLayouts(), layout = store.snapshot(sessionID: session, catalog: catalog)
            let allIDs: [TabDragPayload: RoomTabID] = [w: wID, r: rID, d: dID, sp: sID, xp: bxID, yp: byID]
            let snapshot = SharedWorkbenchTabLayout.Snapshot(ids: allIDs.filter { windowVisible || $0.key != d }, layout: layout, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys)
            tabs.directoryTabs = [s.id: s]
            tabs.tabOrder = [w, r, sp, xp, yp] + (windowVisible ? [d] : [])
            let allBefore = tabs.presentedTabOrder([w, r, sp, d, xp, yp], panes: [], layout: .init(ids: allIDs, layout: layout, sourcePanes: panes))
            #expect(tabs.tabStripEntries(allBefore).map(\.tabs) == [[w], [r], [d], [sp], [xp, yp]])
            let before = tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: snapshot)
            var request: EditRoomTabLayout?
            let shared = SharedWorkbenchTabLayout(snapshot: snapshot) { edit, initial, windows, _, _ in
                request = .init(sessionID: session, edit: edit, initialOrder: initial, visibleWindows: windows, initialOrderRevision: layout.revision)
            }
            #expect(tabs.moveGroup([xp, yp], at: .before(r), visible: before, sessionOrder: before, shared: shared))
            try await store.apply(#require(request), catalog: catalog, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys) { _ in nil }
            let saved = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            let rows = RoomTabEntry.grouped(saved.order, preserveGroupPositions: true) {
                panes[$0].flatMap(ResourceTabKind.init(autoGroupKey:)).map(RoomTabGroup.resource)
            }
            #expect(rows.map(\.tabs) == [[wID], [bxID, byID], [rID], [dID], [sID]])
        }
    }

    @Test("A Mac local group cannot rewrite an untouched shared row or its member order", arguments: [
        (false, false, false), (false, false, true), (false, true, false), (false, true, true),
        (true, false, false), (true, false, true), (true, true, false), (true, true, true),
    ])
    func localGroupingPreservesSharedMemberOrder(automatic: Bool, locallyGrouped: Bool, privateBeforeTerminal: Bool) async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), group = UUID(), tabs = RoomFileTabsState(), w = TabDragPayload.window("@1"), wID = RoomTabID.window(UUID())
            let aIDVal = UUID(), bIDVal = UUID(), xSimID = UUID(), ySimID = UUID()
            let s = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%0", initialDirectory: "/unmoved"))
            let p = FileBrowserTab(path: "/private")
            let sp = TabDragPayload.file(s.id), sID = RoomTabID.file(s.id), pp = TabDragPayload.file(p.id)
            let ap = TabDragPayload.browser(aIDVal), bp = TabDragPayload.browser(bIDVal)
            let xp = TabDragPayload.browser(xSimID), yp = TabDragPayload.browser(ySimID)
            let aID = RoomTabID.browser(aIDVal), bID = RoomTabID.browser(bIDVal)
            let xID = RoomTabID.browser(xSimID), yID = RoomTabID.browser(ySimID)
            let catalog = [wID, sID, bID, aID, xID, yID]
            let groups = automatic ? [:] : [aID: group, bID: group]
            let panes = automatic
                ? [sID: ResourceTabKind.files.autoGroupKey, aID: ResourceTabKind.browser.autoGroupKey, bID: ResourceTabKind.browser.autoGroupKey, xID: ResourceTabKind.simulator.autoGroupKey, yID: ResourceTabKind.simulator.autoGroupKey]
                : [sID: ResourceTabKind.files.autoGroupKey, xID: ResourceTabKind.simulator.autoGroupKey, yID: ResourceTabKind.simulator.autoGroupKey]
            let layout = RoomTabLayout(order: catalog, groups: groups, revision: 3)
            let snapshot = SharedWorkbenchTabLayout.Snapshot(ids: [w: wID, ap: aID, bp: bID, xp: xID, yp: yID, sp: sID], layout: layout, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys)
            tabs.directoryTabs = [s.id: s, p.id: p]
            tabs.remoteSimulatorTabs[xSimID] = .init(id: xSimID, sessionName: "work", title: "Sim X", runtime: "iOS", isPrimary: false)
            tabs.remoteSimulatorTabs[ySimID] = .init(id: ySimID, sessionName: "work", title: "Sim Y", runtime: "iOS", isPrimary: false)
            tabs.tabOrder = privateBeforeTerminal ? [pp, w, ap, sp, bp, xp, yp] : [w, ap, pp, sp, bp, xp, yp]
            tabs.sharedManualTabGroups = snapshot.groups
            if locallyGrouped {
                #expect(tabs.mergeTab(ap, into: [pp], visible: tabs.tabOrder))
            }
            let before = tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: snapshot)
            let aIndex = try #require(before.firstIndex(of: ap)), bIndex = try #require(before.firstIndex(of: bp))
            let terminalIndex = try #require(before.firstIndex(of: w))
            #expect((aIndex < bIndex) == locallyGrouped)
            #expect((aIndex < terminalIndex) == (locallyGrouped && privateBeforeTerminal))
            var request: EditRoomTabLayout?
            let shared = SharedWorkbenchTabLayout(snapshot: snapshot) { edit, initial, windows, _, _ in
                request = .init(sessionID: session, edit: edit, initialOrder: initial, visibleWindows: windows, initialOrderRevision: layout.revision)
            }
            #expect(tabs.moveGroup([xp, yp], at: .before(w), visible: before, sessionOrder: before, shared: shared))
            @Dependency(PreferencesService.self) var preferences
            try preferences.setData(JSONEncoder().encode([session: layout]), "sessionTabLayouts")
            let store = HostRoomTabLayouts()
            try await store.apply(#require(request), catalog: catalog, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys) { _ in nil }
            let saved = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            #expect(saved.order.filter { $0 == aID || $0 == bID } == [bID, aID])
            #expect(saved.groups == groups)
            let rows = RoomTabEntry.grouped(saved.order, preserveGroupPositions: true) { tab in
                saved.groups[tab].map(RoomTabGroup.manual)
                    ?? panes[tab].flatMap(ResourceTabKind.init(autoGroupKey:)).map(RoomTabGroup.resource)
            }
            #expect(rows.map(\.tabs) == (automatic ? [[xID, yID], [wID], [sID], [bID, aID]] : [[xID, yID], [wID], [bID, aID], [sID]]))
        }
    }

    @Test("A detached top-level row stays before an untouched resource group", arguments: [false, true], [false, true])
    func hiddenFileRemainsBeforeSourceGroup(rowVisible: Bool, windowGrouped: Bool) async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), group = UUID(), detachedGroup = UUID(), tabs = RoomFileTabsState()
            let w = TabDragPayload.window("@1"), wID = RoomTabID.window(UUID())
            let d1 = TabDragPayload.file(UUID()), d2 = TabDragPayload.file(UUID())
            let d1ID = RoomTabID.file(UUID()), d2ID = RoomTabID.file(UUID())
            let m = TabDragPayload.file(UUID()), n = TabDragPayload.file(UUID())
            let mID = RoomTabID.file(UUID()), nID = RoomTabID.file(UUID())
            let source = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/source")), sourceTab = TabDragPayload.file(source.id), sourceID = RoomTabID.file(source.id), peer = RoomTabID.file(UUID())
            let targetBrowserID = UUID()
            let r = windowGrouped ? TabDragPayload.browser(targetBrowserID) : TabDragPayload.window("@2")
            let rID = windowGrouped ? RoomTabID.browser(targetBrowserID) : RoomTabID.window(UUID())
            let catalog = windowGrouped ? [wID, mID, nID, sourceID, d1ID, d2ID, rID, peer] : [wID, rID, sourceID, d1ID, d2ID, mID, nID, peer]
            var groups = [mID: group, nID: group, d1ID: detachedGroup, d2ID: detachedGroup]
            var panes = [sourceID: ResourceTabKind.files.autoGroupKey, peer: ResourceTabKind.files.autoGroupKey]
            if windowGrouped {
                groups[wID] = group
                panes[rID] = ResourceTabKind.browser.autoGroupKey
            }
            let layout = RoomTabLayout(order: catalog, groups: groups, revision: 3)
            var ids = [w: wID, r: rID, m: mID, n: nID, sourceTab: sourceID]
            if rowVisible {
                ids[d1] = d1ID
                ids[d2] = d2ID
            }
            tabs.tabOrder = [w, r, m, n, sourceTab] + (rowVisible ? [d1, d2] : [])
            tabs.directoryTabs = [source.id: source]
            let snapshot = SharedWorkbenchTabLayout.Snapshot(ids: ids, layout: layout, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys)
            tabs.sharedManualTabGroups = snapshot.groups
            let before = tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: snapshot)
            var request: EditRoomTabLayout?
            let shared = SharedWorkbenchTabLayout(snapshot: snapshot) { edit, initial, windows, _, _ in
                request = .init(sessionID: session, edit: edit, initialOrder: initial, visibleWindows: windows, initialOrderRevision: layout.revision)
            }
            let accepted = tabs.moveGroup(windowGrouped ? [w, m, n] : [m, n], at: .before(r), visible: before, sessionOrder: before, shared: shared)
            #expect(accepted)
            @Dependency(PreferencesService.self) var preferences
            try preferences.setData(JSONEncoder().encode([session: layout]), "sessionTabLayouts")
            let store = HostRoomTabLayouts()
            try await store.apply(#require(request), catalog: catalog, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys) { _ in nil }
            let saved = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            let rows = RoomTabEntry.grouped(saved.order, preserveGroupPositions: true) { tab in
                saved.groups[tab].map(RoomTabGroup.manual)
                    ?? panes[tab].flatMap(ResourceTabKind.init(autoGroupKey:)).map(RoomTabGroup.resource)
            }
            let expected: [[RoomTabID]] = windowGrouped ? [[d1ID, d2ID], [sourceID, peer], [wID, mID, nID], [rID]] : [[wID], [mID, nID], [rID], [d1ID, d2ID], [sourceID, peer]]
            #expect(rows.map(\.tabs) == expected)
        }
    }

    @Test("First resource-group ordering preserves the displayed Browser member order", arguments: [false, true], [false, true])
    func initialGroupRetainsDisplayedMemberOrder(savedOrder: Bool, secondFirst: Bool) async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), tabs = RoomFileTabsState(), w = TabDragPayload.window("@1"), wID = RoomTabID.window(UUID())
            let firstBrowser = UUID(), secondBrowser = UUID()
            let f = TabDragPayload.browser(firstBrowser), fID = RoomTabID.browser(firstBrowser)
            let b = TabDragPayload.browser(secondBrowser), bID = RoomTabID.browser(secondBrowser)
            let catalog = [wID, fID, bID], panes = [fID: ResourceTabKind.browser.autoGroupKey, bID: ResourceTabKind.browser.autoGroupKey], store = HostRoomTabLayouts()
            @Dependency(PreferencesService.self) var preferences
            if savedOrder {
                try preferences.setData(JSONEncoder().encode([session: RoomTabLayout(order: catalog, revision: 3, ordersGroups: true)]), "sessionTabLayouts")
            }
            let activeStore = savedOrder ? HostRoomTabLayouts() : store
            let layout = activeStore.snapshot(sessionID: session, catalog: catalog)
            tabs.tabOrder = [w] + (secondFirst ? [b, f] : [f, b])
            tabs.sharedOrdersTabGroups = savedOrder
            let snapshot = SharedWorkbenchTabLayout.Snapshot(ids: [w: wID, f: fID, b: bID], layout: layout, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys)
            let before = tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: snapshot)
            let members = try #require(tabs.tabStripEntries(before).first { $0.resourceKind == .browser }?.tabs)
            let expectedMembers: [TabDragPayload] = !savedOrder && secondFirst ? [b, f] : [f, b]
            #expect(members == expectedMembers)
            var request: EditRoomTabLayout?, confirmation: (@MainActor () -> Void)?
            let shared = SharedWorkbenchTabLayout(snapshot: snapshot) { edit, initial, windows, _, done in
                request = .init(sessionID: session, edit: edit, initialOrder: initial, visibleWindows: windows, initialOrderRevision: layout.revision)
                confirmation = done
            }
            let accepted = tabs.moveGroup(members, at: .before(w), visible: before, sessionOrder: before, shared: shared)
            #expect(accepted)
            try await activeStore.apply(#require(request), catalog: catalog, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys) { _ in nil }
            let saved = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            confirmation?()
            #expect(saved.order == expectedMembers.compactMap { snapshot.ids[$0] } + [wID])
            #expect(tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: .init(ids: snapshot.ids, layout: saved, sourcePanes: panes)) == expectedMembers + [w])
        }
    }

    @Test("An unseeded source-group move preserves a hidden shared window row")
    func unseededGroupPreservesHiddenOrdinaryFile() async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), w = RoomTabID.window(UUID()), d = RoomTabID.window(UUID()), r = RoomTabID.window(UUID()), x = RoomTabID.file(UUID()), y = RoomTabID.file(UUID())
            let catalog = [w, x, d, r, y], panes = [x: ResourceTabKind.files.autoGroupKey, y: ResourceTabKind.files.autoGroupKey], store = HostRoomTabLayouts()
            try await store.apply(.init(sessionID: session, edit: .moveGroup([x, y], before: r, sourcePaneID: ResourceTabKind.files.autoGroupKey), initialOrder: [w, r, x, y], initialOrderRevision: 0), catalog: catalog, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys) { _ in nil }
            let saved = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            #expect(saved.order == [w, d, x, y, r])
        }
    }

    @Test("A first partial-group move preserves two untouched shared terminals", arguments: [false, true], [false, true])
    func firstGroupPreservesHiddenOrdinaryFile(fileVisible: Bool, sourceFirst: Bool) async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), group = UUID(), tabs = RoomFileTabsState()
            let d = TabDragPayload.window("@1"), r = TabDragPayload.window("@2"), m = TabDragPayload.file(UUID()), n = TabDragPayload.file(UUID())
            let leader = RoomTabID.file(UUID()), dID = RoomTabID.window(UUID()), rID = RoomTabID.window(UUID()), mID = RoomTabID.file(UUID()), nID = RoomTabID.file(UUID())
            let source = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/source")), sourceID = RoomTabID.file(source.id), sourceTab = TabDragPayload.file(source.id)
            let top = [leader, dID, rID, mID, nID], catalog = sourceFirst ? [sourceID] + top : top + [sourceID]
            let layout = RoomTabLayout(order: catalog, groups: [leader: group, mID: group, nID: group], revision: 3)
            var ids: [TabDragPayload: RoomTabID] = [r: rID, m: mID, n: nID, sourceTab: sourceID]
            if fileVisible {
                ids[d] = dID
            }
            tabs.tabOrder = (fileVisible ? [d] : []) + [r, m, n, sourceTab]
            tabs.directoryTabs[source.id] = source
            let snapshot = SharedWorkbenchTabLayout.Snapshot(ids: ids, layout: layout, sourcePanes: [sourceID: ResourceTabKind.files.autoGroupKey], paneOrder: ResourceTabKind.canonicalGroupKeys)
            tabs.sharedManualTabGroups = snapshot.groups
            let before = tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: snapshot)
            var request: EditRoomTabLayout?
            let shared = SharedWorkbenchTabLayout(snapshot: snapshot) { edit, initial, windows, _, _ in
                request = .init(sessionID: session, edit: edit, initialOrder: initial, visibleWindows: windows, initialOrderRevision: layout.revision)
            }
            let accepted = tabs.moveGroup([m, n], at: .before(r), visible: before, sessionOrder: before, shared: shared)
            #expect(accepted)
            @Dependency(PreferencesService.self) var preferences
            try preferences.setData(JSONEncoder().encode([session: layout]), "sessionTabLayouts")
            let store = HostRoomTabLayouts()
            try await store.apply(#require(request), catalog: catalog, sourcePanes: [sourceID: ResourceTabKind.files.autoGroupKey], paneOrder: ResourceTabKind.canonicalGroupKeys) { _ in nil }
            let saved = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            let rows = RoomTabEntry.grouped(saved.order, preserveGroupPositions: true) { tab in
                saved.groups[tab].map(RoomTabGroup.manual) ?? (tab == sourceID ? .resource(.files) : nil)
            }
            #expect(rows.map(\.tabs) == [[dID], [leader, mID, nID], [rID], [sourceID]])
        }
    }

    @Test("First ordering keeps hidden resource rows in canonical order", arguments: [0, 1, 2])
    func hiddenSourceRowsKeepPaneOrder(visibleSources: Int) async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), group = UUID(), window = RoomTabID.window(UUID())
            let m = RoomTabID.file(UUID()), n = RoomTabID.file(UUID())
            let a = RoomTabID.file(UUID()), aa = RoomTabID.file(UUID()), b = RoomTabID.browser(UUID()), bb = RoomTabID.browser(UUID())
            let panes = [a: ResourceTabKind.files.autoGroupKey, aa: ResourceTabKind.files.autoGroupKey, b: ResourceTabKind.browser.autoGroupKey, bb: ResourceTabKind.browser.autoGroupKey]
            let catalog = [b, bb, a, aa, window, m, n]
            let layout = RoomTabLayout(order: catalog, groups: [m: group, n: group], revision: 3)
            let visible = [window, m, n] + (visibleSources == 2 ? [a, b] : visibleSources == 1 ? [b] : [])
            @Dependency(PreferencesService.self) var preferences
            try preferences.setData(JSONEncoder().encode([session: layout]), "sessionTabLayouts")
            let store = HostRoomTabLayouts()
            try await store.apply(.init(sessionID: session, edit: .moveGroup([m, n], before: window, groupID: group), initialOrder: visible, initialOrderRevision: layout.revision), catalog: catalog, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys) { _ in nil }
            let saved = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            let rows = RoomTabEntry.grouped(saved.order, preserveGroupPositions: true) { tab in
                saved.groups[tab].map(RoomTabGroup.manual)
                    ?? panes[tab].flatMap(ResourceTabKind.init(autoGroupKey:)).map(RoomTabGroup.resource)
            }
            #expect(rows.map(\.tabs) == [[m, n], [window], [a, aa], [b, bb]])
        }
    }

    @Test("First group ordering keeps hidden resource members with their displayed row", arguments: [false, true])
    func firstGroupKeepsHiddenSourceMembers(fullyHidden: Bool) async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), group = UUID()
            let m = RoomTabID.file(UUID()), n = RoomTabID.file(UUID()), window = RoomTabID.window(UUID())
            let visible = RoomTabID.file(UUID()), hidden = RoomTabID.file(UUID())
            let panes = [visible: ResourceTabKind.files.autoGroupKey, hidden: ResourceTabKind.files.autoGroupKey]
            let catalog = [hidden, m, n, window, visible]
            let layout = RoomTabLayout(order: catalog, groups: [m: group, n: group], revision: 3)
            @Dependency(PreferencesService.self) var preferences
            try preferences.setData(JSONEncoder().encode([session: layout]), "sessionTabLayouts")
            let store = HostRoomTabLayouts()
            try await store.apply(.init(sessionID: session, edit: .moveGroup([m, n], before: nil, groupID: group), initialOrder: fullyHidden ? [m, n, window] : [m, n, window, visible], initialOrderRevision: layout.revision), catalog: catalog, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys) { _ in nil }
            let saved = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            let rows = RoomTabEntry.grouped(saved.order, preserveGroupPositions: true) { tab in
                saved.groups[tab].map(RoomTabGroup.manual)
                    ?? panes[tab].flatMap(ResourceTabKind.init(autoGroupKey:)).map(RoomTabGroup.resource)
            }
            #expect(rows.map(\.tabs) == [[window], [hidden, visible], [m, n]])
        }
    }

    @Test("A first group move keeps a completely detached resource group after untouched terminals")
    func fullyHiddenSourceGroupKeepsDisplayedPosition() async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), group = UUID(), window = RoomTabID.window(UUID())
            let other = RoomTabID.window(UUID()), m = RoomTabID.file(UUID()), n = RoomTabID.file(UUID())
            let x = RoomTabID.file(UUID()), y = RoomTabID.file(UUID()), panes = [x: ResourceTabKind.files.autoGroupKey, y: ResourceTabKind.files.autoGroupKey]
            let catalog = [window, x, y, other, m, n]
            let layout = RoomTabLayout(order: catalog, groups: [m: group, n: group], revision: 3)
            @Dependency(PreferencesService.self) var preferences
            try preferences.setData(JSONEncoder().encode([session: layout]), "sessionTabLayouts")
            let store = HostRoomTabLayouts()
            try await store.apply(.init(sessionID: session, edit: .moveGroup([m, n], before: other, groupID: group), initialOrder: [window, other, m, n], initialOrderRevision: layout.revision), catalog: catalog, sourcePanes: panes, paneOrder: ResourceTabKind.canonicalGroupKeys) { _ in nil }
            let saved = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            let rows = RoomTabEntry.grouped(saved.order, preserveGroupPositions: true) { tab in
                saved.groups[tab].map(RoomTabGroup.manual)
                    ?? panes[tab].flatMap(ResourceTabKind.init(autoGroupKey:)).map(RoomTabGroup.resource)
            }
            #expect(rows.map(\.tabs) == [[window], [m, n], [other], [x, y]])
        }
    }

    @Test("The first resource-group move keeps an untouched terminal group and its neighboring rows")
    func firstResourceGroupPreservesTerminalGroup() async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), group = UUID()
            let a = RoomTabID.window(UUID()), b = RoomTabID.window(UUID()), c = RoomTabID.window(UUID())
            let d = RoomTabID.window(UUID()), source = RoomTabID.file(UUID())
            let catalog = [a, d, b, c, source]
            let layout = RoomTabLayout(order: [a, d, b, c, source], groups: [a: group, c: group], revision: 2)
            @Dependency(PreferencesService.self) var preferences
            try preferences.setData(JSONEncoder().encode([session: layout]), "sessionTabLayouts")
            let store = HostRoomTabLayouts()
            try await store.apply(.init(sessionID: session, edit: .moveGroup([source], before: a, sourcePaneID: ResourceTabKind.files.autoGroupKey), initialOrder: [a, c, d, b, source], initialOrderRevision: layout.revision), catalog: catalog, sourcePanes: [source: ResourceTabKind.files.autoGroupKey], paneOrder: ResourceTabKind.canonicalGroupKeys) { projected in
                #expect(projected.order.filter {
                    if case .window = $0 {
                        true
                    } else {
                        false
                    }
                } == [a, d, b, c])
                return nil
            }
            let saved = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            let rows = RoomTabEntry.grouped(saved.order, preserveGroupPositions: true) { saved.groups[$0].map(RoomTabGroup.manual) }
            #expect(rows.map(\.tabs) == [[source], [a, c], [d], [b]])
        }
    }

    @Test("First group initialization keeps untouched resources and windows in their displayed order")
    func firstWindowGroupPreservesUntouchedRows() async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), group = UUID(), a = RoomTabID.window(UUID()), b = RoomTabID.window(UUID()), c = RoomTabID.window(UUID()), file = RoomTabID.file(UUID())
            let layout = RoomTabLayout(order: [a, file, b, c], groups: [a: group, c: group], revision: 2)
            @Dependency(PreferencesService.self) var preferences
            try preferences.setData(JSONEncoder().encode([session: layout]), "sessionTabLayouts")
            let store = HostRoomTabLayouts()
            try await store.apply(.init(sessionID: session, edit: .moveGroup([a, c], before: nil, groupID: group), initialOrder: [a, c, file, b], initialOrderRevision: layout.revision), catalog: [a, b, c, file]) { projected in
                #expect(projected.order == [file, b, a, c])
                return nil
            }
            #expect(HostRoomTabLayouts().snapshot(sessionID: session, catalog: [b, a, c, file]).order == [file, b, a, c])
        }
    }

    @Test("The first group move preserves current tmux window order despite an unchanged layout revision")
    func initialGroupOrderPreservesLiveWindows() async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), group = UUID()
            let ids = (0..<4).map { _ in RoomTabID.window(UUID()) }
            let file = RoomTabID.file(UUID())
            let initial = RoomTabLayout(order: ids + [file], groups: [ids[3]: group, file: group], revision: 3)
            @Dependency(PreferencesService.self) var preferences
            try preferences.setData(JSONEncoder().encode([session: initial]), "sessionTabLayouts")
            let store = HostRoomTabLayouts()
            let catalog = [ids[0], ids[2], ids[1], ids[3], file]
            #expect(store.snapshot(sessionID: session, catalog: catalog).revision == initial.revision)
            try await store.apply(.init(sessionID: session, edit: .moveGroup([ids[3], file], before: ids[0], groupID: group), initialOrder: initial.order, initialOrderRevision: initial.revision), catalog: catalog) { projected in
                #expect(projected.order.filter { ids.contains($0) } == [ids[3], ids[0], ids[2], ids[1]])
                return nil
            }
            #expect(HostRoomTabLayouts().snapshot(sessionID: session, catalog: [ids[3], ids[0], ids[2], ids[1], file]).groups == initial.groups)
        }
    }

    @Test("First group ordering cannot overwrite a concurrently confirmed order", arguments: [false, true])
    func initialGroupOrderRequiresMatchingRevision(alreadyOrdered: Bool) async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), group = UUID()
            let a = RoomTabID.file(UUID()), b = RoomTabID.file(UUID()), c = RoomTabID.file(UUID())
            let x = RoomTabID.file(UUID()), y = RoomTabID.file(UUID())
            let catalog = [a, b, c, x, y]
            let initial = RoomTabLayout(order: catalog, groups: [x: group, y: group], revision: 3, ordersGroups: alreadyOrdered ? true : nil)
            @Dependency(PreferencesService.self) var preferences
            try preferences.setData(JSONEncoder().encode([session: initial]), "sessionTabLayouts")
            let store = HostRoomTabLayouts()
            try await store.apply(.init(sessionID: session, edit: .move(c, before: b)), catalog: catalog) { _ in nil }
            let confirmed = store.snapshot(sessionID: session, catalog: catalog)
            let stale = EditRoomTabLayout(sessionID: session, edit: .moveGroup([x, y], before: a, groupID: group), initialOrder: [x, y, a, b, c], initialOrderRevision: initial.revision)
            if alreadyOrdered {
                try await store.apply(stale, catalog: catalog) { _ in nil }
            } else {
                do {
                    try await store.apply(stale, catalog: catalog) { _ in Issue.record("Confirmed a stale initial order")
                        return nil
                    }
                    Issue.record("Accepted a stale initial order")
                } catch { #expect(error is FileBrowserError) }
                #expect(store.snapshot(sessionID: session, catalog: catalog) == confirmed)
                try await store.apply(.init(sessionID: session, edit: stale.edit, initialOrder: [x, y, a, c, b], initialOrderRevision: confirmed.revision), catalog: catalog) { _ in nil }
            }
            let saved = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            #expect(saved.order == [x, y, a, c, b])
            #expect(saved.groups == initial.groups)
        }
    }

    @Test("The first group move seeds displayed group order and survives reopening the Host store")
    func persistsGroupOrder() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let session = UUID(), group = UUID()
            let a = RoomTabID.window(UUID()), x = RoomTabID.file(UUID()), y = RoomTabID.file(UUID()), z = RoomTabID.browser(UUID())
            let catalog = [a, x, y, z]
            let initial = RoomTabLayout(order: [x, a, y, z], groups: [y: group, z: group], revision: 3)
            @Dependency(PreferencesService.self) var preferences
            try preferences.setData(JSONEncoder().encode([session: initial]), "sessionTabLayouts")
            let store = HostRoomTabLayouts()
            try await store.apply(.init(sessionID: session, edit: .moveGroup([x], before: y), initialOrder: [a, y, z, x], initialOrderRevision: initial.revision), catalog: catalog) { _ in nil }
            let saved = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            #expect(saved.order == [a, x, y, z])
            #expect(saved.groups == initial.groups)
            #expect(saved.ordersGroups == true && saved.supportsGroupReordering == true)
        }
    }

    @Test("Only a terminal move changes tmux order, including after another workbench or tmux edits the session")
    func sharedLayoutReordersLiveSession() async throws {
        let path = try #require(TmuxBinaryLocator.liveValue.find())
        let socket = "/tmp/ctrlx-tab-\(UUID().uuidString.prefix(12)).sock"
        let runner = ProcessRunner.liveValue
        let run: ([String]) async throws -> ProcessResult = { arguments in
            try await runner.run(executable: path, arguments: ["-S", socket, "-f", "/dev/null"] + arguments, environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 10)
        }
        try await withDependencies {
            $0[ProcessRunner.self] = runner
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.continuousClock = ContinuousClock()
        } operation: {
            _ = try await run(["new-session", "-d", "-s", "tabs", "/bin/cat"])
            do {
                for name in ["second", "third"] {
                    _ = try await run(["new-window", "-t", "tabs:", "-n", name, "/bin/cat"])
                }
                let settings = AppSettings()
                settings.tmuxPath = path
                settings.tmuxSocket = socket
                let coordinator = AppCoordinator(settings: settings)
                let panes = await coordinator.tmuxService.refreshPanes()
                coordinator.resourceRooms.update(panes)
                let sessionID = try #require(panes.first?.workspaceIdentity?.sessionID)
                let order: [RoomTabID] = panes.sorted { $0.windowIndex < $1.windowIndex }.compactMap { $0.workspaceIdentity.map { .window($0.windowID) } }
                try #require(order.count == 3)
                #expect(coordinator.sharedSessionTabLayouts[sessionID]?.revision == 0)

                let session = try coordinator.resourceRooms.resolve(sessionID)
                let first = try RoomTabID.file(coordinator.hostFileTabs.open(session: session, directory: "/tmp").id)
                let second = try RoomTabID.file(coordinator.hostFileTabs.open(session: session, directory: "/").id)
                try await coordinator.editRoomTabLayout(.init(
                    sessionID: sessionID, edit: .group(first, with: [second]),
                    initialOrder: [order[0], order[2], second, first]
                ))
                #expect(coordinator.sharedSessionTabLayouts[sessionID]?.order == order + [second, first])
                #expect(try await run(["list-windows", "-t", "tabs", "-F", "#{window_id}"]).stdoutString == "@0\n@1\n@2\n")

                let placeFileBeforeDetachedWindow = EditRoomTabLayout(sessionID: sessionID, edit: .move(first, before: order[1]))
                try await coordinator.editRoomTabLayout(placeFileBeforeDetachedWindow)
                #expect(coordinator.sharedSessionTabLayouts[sessionID]?.order == [order[0], first, order[1], order[2], second])

                // Moving C across Files alone still has to reconcile the hidden B.
                try await coordinator.editRoomTabLayout(.init(
                    sessionID: sessionID, edit: .move(order[2], before: first),
                    visibleWindows: [order[0], order[2]]
                ))
                #expect(coordinator.sharedSessionTabLayouts[sessionID]?.order == order + [first, second])
                #expect(try await run(["list-windows", "-t", "tabs", "-F", "#{window_id}"]).stdoutString == "@0\n@1\n@2\n")

                try await coordinator.editRoomTabLayout(placeFileBeforeDetachedWindow)
                try await coordinator.editRoomTabLayout(.init(
                    sessionID: sessionID, edit: .move(order[2], before: order[0]),
                    visibleWindows: [order[0], order[2]]
                ))
                #expect(try await run(["list-windows", "-t", "tabs", "-F", "#{window_id}"]).stdoutString == "@2\n@1\n@0\n")
                #expect(coordinator.sharedSessionTabLayouts[sessionID]?.order == Array(order.reversed()) + [first, second])

                _ = try await run(["swap-window", "-d", "-s", "@0", "-t", "@2"])
                await coordinator.tmuxService.refreshPanes()
                try await coordinator.editRoomTabLayout(.init(sessionID: sessionID, edit: .group(second, with: [first])))
                #expect(coordinator.sharedSessionTabLayouts[sessionID]?.order == order + [first, second])
                #expect(try await run(["list-windows", "-t", "tabs", "-F", "#{window_id}"]).stdoutString == "@0\n@1\n@2\n")

                let request = EditRoomTabLayout(sessionID: sessionID, edit: .moveToEnd(order[0], after: order[2]))
                try await coordinator.editRoomTabLayout(request)
                let saved = try #require(coordinator.sharedSessionTabLayouts[sessionID])
                #expect(saved.order == [order[1], order[2], order[0], first, second])
                #expect(try await run(["list-windows", "-t", "tabs", "-F", "#{window_id}"]).stdoutString == "@1\n@2\n@0\n")

                let next = EditRoomTabLayout(sessionID: sessionID, edit: .moveToEnd(order[1], after: nil))
                try await withDependencies {
                    $0[ProcessRunner.self].run = { executable, arguments, environment, timeout in
                        if arguments.contains(where: { $0.contains("swap-window") }) {
                            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("injected swap failure".utf8))
                        }
                        return try await runner.run(executable: executable, arguments: arguments, environment: environment, timeout: timeout)
                    }
                } operation: {
                    await #expect(throws: (any Error).self) { try await coordinator.editRoomTabLayout(next) }
                }
                #expect(coordinator.sharedSessionTabLayouts[sessionID] == saved)
                #expect(try await run(["list-windows", "-t", "tabs", "-F", "#{window_id}"]).stdoutString == "@1\n@2\n@0\n")
                try await coordinator.editRoomTabLayout(.init(sessionID: sessionID, edit: .group(order[0], with: [first, second])))
                let grouped = try #require(coordinator.sharedSessionTabLayouts[sessionID])
                _ = try await run(["swap-window", "-d", "-s", "@1", "-t", "@2"])
                let identity = try #require(panes.first?.workspaceIdentity)
                await #expect(throws: TmuxError.self) {
                    try await coordinator.tmuxService.moveWindows(in: "tabs", to: ["@1", "@2", "@0"], expectedWorkspacePane: identity, expectedOrder: ["@1", "@2", "@0"])
                }
                #expect(try await run(["list-windows", "-t", "tabs", "-F", "#{window_id}"]).stdoutString == "@2\n@1\n@0\n")
                try await coordinator.editRoomTabLayout(.init(
                    sessionID: sessionID, edit: .moveGroup([first, second, order[0]], before: order[1], groupID: grouped.groups[first]), initialOrder: grouped.order, initialOrderRevision: grouped.revision
                ))
                let movedGroup = try #require(coordinator.sharedSessionTabLayouts[sessionID])
                #expect(movedGroup.order == [order[2], first, second, order[0], order[1]])
                #expect(movedGroup.groups == grouped.groups && movedGroup.ordersGroups == true)
                #expect(try await run(["list-windows", "-t", "tabs", "-F", "#{window_id}"]).stdoutString == "@2\n@0\n@1\n")
            } catch {
                _ = try? await run(["kill-server"])
                throw error
            }
            _ = try await run(["kill-server"])
        }
    }

    @Test("A terminal returned after Git in a new session keeps its position after the next Host edit")
    func firstTerminalReturnSurvivesSubsequentGrouping() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let store = HostRoomTabLayouts()
            let sessionID = UUID()
            let a = TabDragPayload.window("@1"), b = TabDragPayload.window("@2")
            let x = TabDragPayload.file(UUID()), y = TabDragPayload.file(UUID())
            let aID = RoomTabID.window(UUID()), bID = RoomTabID.window(UUID())
            let xID = RoomTabID.file(UUID()), yID = RoomTabID.file(UUID())
            let ids = [a: aID, b: bID, x: xID, y: yID]
            var catalog = [aID, bID, xID, yID]
            let snapshot = store.snapshot(sessionID: sessionID, catalog: catalog)
            var request: EditRoomTabLayout?
            var complete: (@MainActor () -> Void)?
            let shared = SharedWorkbenchTabLayout(snapshot: .init(ids: ids, layout: snapshot)) { edit, baseline, windows, _, confirm in
                request = .init(sessionID: sessionID, edit: edit, initialOrder: baseline, visibleWindows: windows)
                complete = confirm
            }
            let tabs = RoomFileTabsState()
            tabs.tabOrder = [b, .git, x, y]
            tabs.rightSide = [.git]
            let placement = WorkbenchTabDropPlacement.end([.git])
            #expect(shared.drop(a, at: placement, order: tabs.tabOrder) {
                tabs.tabOrder.append(a)
                tabs.recordTabDrop(a, at: placement)
                tabs.rightSide.insert(a)
            })
            let move = try #require(request)
            #expect(snapshot.revision == 0)
            #expect(move.visibleWindows == [bID, aID])
            try await store.apply(move, catalog: catalog) { layout in
                let windows = layout.order.filter { $0 == aID || $0 == bID }
                catalog = windows + [xID, yID]
                return windows
            }
            complete?()
            try await store.apply(.init(sessionID: sessionID, edit: .group(xID, with: [yID])), catalog: catalog) { _ in nil }

            let refreshed = store.snapshot(sessionID: sessionID, catalog: catalog)
            let displayed = tabs.presentedTabOrder(tabs.tabOrder, panes: [], layout: .init(ids: ids, layout: refreshed))
            #expect(refreshed.revision == 2)
            #expect(displayed.filter(tabs.rightSide.contains) == [.git, a])
        }
    }

    @Test
    func permanentSessionRemovalCannotBeUndoneByAnInFlightLayoutEdit() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let store = HostRoomTabLayouts()
            let closed = UUID(), other = UUID()
            let a = RoomTabID.file(UUID()), b = RoomTabID.file(UUID())
            let catalog = [a, b]
            let edit = RoomTabLayout.Edit.group(a, with: [b])
            try await store.apply(.init(sessionID: closed, edit: edit), catalog: catalog) { _ in nil }
            try await store.apply(.init(sessionID: other, edit: edit), catalog: catalog) { _ in nil }
            await #expect(throws: FileBrowserError.self) {
                try await store.apply(.init(sessionID: closed, edit: edit), catalog: catalog) { _ in
                    try store.remove(closed)
                    return nil
                }
            }
            let reopened = HostRoomTabLayouts()
            #expect(reopened.snapshot(sessionID: closed, catalog: catalog).revision == 0)
            #expect(reopened.snapshot(sessionID: other, catalog: catalog).revision == 1)
        }
    }

    private func pane(
        _ paneId: String,
        session: String,
        window: Int,
        stableId: String
    ) -> PaneInfo {
        PaneInfo(
            paneId: paneId,
            target: "\(session):\(window).0",
            sessionName: session,
            windowIndex: window,
            tmuxWindowId: stableId,
            paneIndex: 0,
            command: "zsh",
            currentPath: "/tmp",
            width: 80,
            height: 24,
            isActive: true
        )
    }

    @Test("Plans stable-id swaps without assuming a zero base index")
    func plansBaseIndexOneOrder() throws {
        let current = [
            TmuxService.WindowPosition(stableId: "@1", index: 1),
            TmuxService.WindowPosition(stableId: "@2", index: 2),
            TmuxService.WindowPosition(stableId: "@3", index: 3),
        ]

        let swaps = try TmuxService.windowReorderSwaps(
            current: current,
            desiredIds: ["@3", "@1", "@2"]
        )

        #expect(swaps == [
            TmuxService.WindowSwap(sourceId: "@3", targetIndex: 1),
            TmuxService.WindowSwap(sourceId: "@1", targetIndex: 2),
        ])
    }

    @Test("Preserves sparse tmux index slots")
    func preservesSparseIndices() throws {
        let current = [
            TmuxService.WindowPosition(stableId: "@4", index: 4),
            TmuxService.WindowPosition(stableId: "@8", index: 8),
            TmuxService.WindowPosition(stableId: "@12", index: 12),
        ]

        let swaps = try TmuxService.windowReorderSwaps(
            current: current,
            desiredIds: ["@8", "@12", "@4"]
        )

        #expect(swaps == [
            TmuxService.WindowSwap(sourceId: "@8", targetIndex: 4),
            TmuxService.WindowSwap(sourceId: "@12", targetIndex: 8),
        ])
    }

    @Test("Rejects stale, partial, and duplicate requests")
    func rejectsInvalidOrders() {
        let current = [
            TmuxService.WindowPosition(stableId: "@1", index: 1),
            TmuxService.WindowPosition(stableId: "@2", index: 2),
        ]

        for desired in [["@1"], ["@1", "@1"], ["@1", "@gone"]] {
            #expect(throws: TmuxError.self) {
                try TmuxService.windowReorderSwaps(current: current, desiredIds: desired)
            }
        }
    }

    @Test("Detects target changes without confusing linked sessions")
    func detectsReindexBySessionAndStableId() {
        let old = [
            pane("%1", session: "alpha", window: 1, stableId: "@7"),
            pane("%1", session: "beta", window: 4, stableId: "@7"),
            pane("%2", session: "alpha", window: 2, stableId: "@8"),
        ]
        let new = [
            pane("%1", session: "alpha", window: 2, stableId: "@7"),
            pane("%1", session: "beta", window: 4, stableId: "@7"),
            pane("%2", session: "alpha", window: 1, stableId: "@8"),
        ]

        #expect(WindowReindexMapping.detect(from: old, to: new) == [
            "alpha:1": "alpha:2",
            "alpha:2": "alpha:1",
        ])
    }

    @Test("Reorders a live tmux session without losing window identity")
    func reordersLiveSession() async throws {
        let tmuxPath = "/opt/homebrew/bin/tmux"
        try #require(FileManager.default.isExecutableFile(atPath: tmuxPath))

        try await withDependencies {
            $0[ProcessRunner.self] = .liveValue
        } operation: {
            let suffix = UUID().uuidString.lowercased()
            let sessionName = "ctrlx-reorder-\(suffix)"
            let socketPath = "/tmp/gw-\(suffix.prefix(8)).sock"
            let service = TmuxService(tmuxPath: tmuxPath, socketPath: socketPath)
            defer { try? FileManager.default.removeItem(atPath: socketPath) }

            _ = try await service.createSession(baseName: sessionName, width: 80, height: 24)
            do {
                _ = try await service.newWindow(sessionName: sessionName, windowName: "second")
                _ = try await service.newWindow(sessionName: sessionName, windowName: "third")
                _ = await service.refreshPanes()

                let before = service.windows
                    .filter { $0.sessionName == sessionName }
                    .sorted { $0.windowIndex < $1.windowIndex }
                #expect(before.count == 3)
                #expect(before.allSatisfy { $0.stableId.hasPrefix("@") })

                let desired = [before[2].stableId, before[0].stableId, before[1].stableId]
                let originalPaneIds = Set(before.flatMap(\.panes).map(\.paneId))
                let originalIndices = before.map(\.windowIndex)
                let mapping = try await service.moveWindows(in: sessionName, to: desired)
                _ = await service.refreshPanes()

                let after = service.windows
                    .filter { $0.sessionName == sessionName }
                    .sorted { $0.windowIndex < $1.windowIndex }
                #expect(after.map(\.stableId) == desired)
                #expect(after.map(\.windowIndex) == originalIndices)
                #expect(Set(after.flatMap(\.panes).map(\.paneId)) == originalPaneIds)
                #expect(mapping.count == before.count)

                try await service.killSession(sessionName)
            } catch {
                try? await service.killSession(sessionName)
                throw error
            }
        }
    }
}
