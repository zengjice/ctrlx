import CtrlxCommon
import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxFeature

@MainActor
struct IOSPaneLinkedTabsTests {
    @Test("The same selected resource is tracked in its resource-kind or manual group, including on older Hosts")
    func selectedResourceGroupTitle() {
        let a = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/a"))
        let b = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/b"))
        let outside = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/outside"))
        let model = IOSPaneLinkedTabs(files: [a, b, outside], browsers: [], simulators: [], windows: [], storedOrder: [])
        let first = RoomTabID.file(a.id), second = RoomTabID.file(b.id), independent = RoomTabID.file(outside.id)
        let group = UUID()
        let layout = RoomTabLayout(order: [first, second, independent], groups: [first: group, second: group], revision: 1)
        #expect(model.groupSelection(second, layout: nil, topLevelOrder: []) == .init(group: .resource(.files), tab: second))
        #expect(model.groupSelection(second, layout: layout, topLevelOrder: []) == .init(group: .manual(group), tab: second))
        #expect(model.groupSelection(independent, layout: layout, topLevelOrder: []) == .init(group: .resource(.files), tab: independent))
        #expect(RoomTabEntry.titleMember(in: [first, second], selected: independent, lastSelected: second) == second)
    }

    @Test("Two dissolved members mark their new resource groups relative to the surviving terminal")
    func dissolvedGroupsWithEqualIndex() throws {
        let b = UUID(), group = UUID()
        let x = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/x"))
        let s = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/s"))
        let y = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "Y", url: "https://y.example", isLoading: false, isAgentOwned: false, sourcePaneID: "%2")
        let t = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "T", url: "https://t.example", isLoading: false, isAgentOwned: false, sourcePaneID: "%2")
        let model = IOSPaneLinkedTabs(files: [x, s], browsers: [y, t], simulators: [], windows: windows([b]), storedOrder: [])
        let layout = RoomTabLayout(order: [.file(x.id), .browser(y.id), .window(b), .file(s.id), .browser(t.id)], groups: [.file(x.id): group, .browser(y.id): group], revision: 3, ordersGroups: true)
        let edit = try #require(model.sharedMove(.file(x.id), before: .window(b), layout: layout))
        let projected = try #require(model.projecting(edit, in: layout, topLevelOrder: []))
        let before = model.sharedEntries(layout), after = model.sharedEntries(projected)
        #expect(after.map(\.tabs) == [[.browser(y.id), .browser(t.id)], [.file(x.id), .file(s.id)], [.window(b)]])
        #expect(IOSPaneLinkedTabs.insertionLine(for: .file(x.id), from: before, to: after, expandedGroup: .manual(group), preserveGroupPositions: true) == .before(.tab(.window(b))))
    }

    @Test("A returning member moves its existing resource group's insertion line", arguments: [false, true])
    func returningMemberMovesExistingSourceGroup(expanded: Bool) throws {
        let a = UUID(), b = UUID(), c = UUID(), group = UUID()
        let s = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/s"))
        let x = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/x"))
        let y = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/y"))
        let z = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/z"))
        let model = IOSPaneLinkedTabs(files: [s, x, y, z], browsers: [], simulators: [], windows: windows([a, b, c]), storedOrder: [])
        let layout = RoomTabLayout(order: [.window(a), .window(b), .window(c), .file(s.id), .file(x.id), .file(y.id), .file(z.id)], groups: [.file(x.id): group, .file(y.id): group, .file(z.id): group], revision: 2, ordersGroups: true)
        let edit = try #require(model.sharedMove(.file(x.id), before: .window(b), layout: layout))
        let projected = try #require(model.projecting(edit, in: layout, topLevelOrder: []))
        let before = model.sharedEntries(layout), after = model.sharedEntries(projected)
        #expect(after.map(\.id) == [.tab(.window(a)), .group(.resource(.files)), .tab(.window(b)), .tab(.window(c)), .group(.manual(group))])
        #expect(IOSPaneLinkedTabs.insertionLine(for: .file(x.id), from: before, to: after, expandedGroup: expanded ? .resource(.files) : .manual(group), preserveGroupPositions: true) == .after(.tab(.window(a))))
    }

    @Test("The first group preview uses current windows instead of saved private-tab window order")
    func firstGroupProjectionUsesCurrentWindows() throws {
        let a = UUID(), b = UUID(), group = UUID()
        let x = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/x")), y = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/y"))
        let model = IOSPaneLinkedTabs(files: [x, y], browsers: [], simulators: [], windows: windows([a, b]), storedOrder: [])
        let layout = RoomTabLayout(order: [.file(x.id), .file(y.id), .window(a), .window(b)], groups: [.file(x.id): group, .file(y.id): group], revision: 2)
        let saved: [IOSTopLevelTabID] = [.window(b), .window(a)]
        let before = model.sharedEntries(layout, topLevelOrder: saved)
        #expect(before.map(\.tabs) == [[.file(x.id), .file(y.id)], [.window(a)], [.window(b)]])
        let projected = try #require(model.projecting(.moveGroup([.file(x.id), .file(y.id)], before: nil, groupID: group), in: layout, topLevelOrder: saved))
        let after = model.sharedEntries(projected, topLevelOrder: saved)
        #expect(after.map(\.tabs) == [[.window(a)], [.window(b)], [.file(x.id), .file(y.id)]])
    }

    @Test("A restored automatic group uses retained terminal rows as its neighbors")
    func restoredAutomaticGroupBetweenTerminals() throws {
        let a = UUID(), b = UUID(), c = UUID(), group = UUID()
        let s = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/s"))
        let x = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "X", url: "https://x.example", isLoading: false, isAgentOwned: false)
        let y = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "Y", url: "https://y.example", isLoading: false, isAgentOwned: false)
        let z = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "Z", url: "https://z.example", isLoading: false, isAgentOwned: false)
        let model = IOSPaneLinkedTabs(files: [s], browsers: [x, y, z], simulators: [], windows: windows([a, b, c]), storedOrder: [])
        let layout = RoomTabLayout(order: [.window(a), .file(s.id), .window(b), .window(c), .browser(x.id), .browser(y.id), .browser(z.id)], groups: [.browser(x.id): group, .browser(y.id): group, .browser(z.id): group], revision: 2, ordersGroups: true)
        let edit = try #require(model.sharedMove(.browser(x.id), before: .window(c), layout: layout))
        let projected = try #require(model.projecting(edit, in: layout, topLevelOrder: []))
        let before = model.sharedEntries(layout), after = model.sharedEntries(projected)
        #expect(after.map(\.id) == [.tab(.window(a)), .group(.resource(.files)), .tab(.window(b)), .group(.resource(.browser)), .tab(.window(c)), .group(.manual(group))])
        #expect(IOSPaneLinkedTabs.insertionLine(for: .browser(x.id), from: before, to: after, expandedGroup: .manual(group), preserveGroupPositions: true) == .after(.tab(.window(b))))
    }

    @Test("The first terminal-group move preserves the relative order of untouched terminals and automatic resource groups")
    func firstTerminalGroupPreservesUntouchedRows() throws {
        let a = UUID(), b = UUID(), c = UUID(), group = UUID(), session = UUID()
        let file = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/file"))
        var model = IOSPaneLinkedTabs(files: [file], browsers: [], simulators: [], windows: windows([a, b, c]), storedOrder: [])
        let layout = RoomTabLayout(order: [.window(a), .file(file.id), .window(b), .window(c)], groups: [.window(a): group, .window(c): group], revision: 2)
        #expect(model.sharedEntries(layout).map(\.tabs) == [[.window(a), .window(c)], [.window(b)], [.file(file.id)]])
        let drop = IOSRoomTabDrop(hostID: "host", sessionID: session, tabs: model, layout: layout, topLevelOrder: [], isConnected: true, destination: .end)
        let drag = IOSRoomTabDrag.begin(hostID: "host", sessionID: session, tab: .window(a), group: [.window(a), .window(c)])
        defer { IOSRoomTabDrag.active = nil }
        guard case let .success(.moveGroup(change?, local)) = drop.plan(drag, position: 4, height: 44) else {
            Issue.record("Expected a terminal group move")
            return
        }
        let projected = try #require(model.projecting(change, in: layout, topLevelOrder: []))
        model.ordersGroups = true
        #expect(model.sharedEntries(projected, topLevelOrder: local).map(\.tabs) == [[.window(b)], [.file(file.id)], [.window(a), .window(c)]])
    }

    @Test("Leaving an expanded manual group uses automatic rows when locating the insertion line", arguments: [false, true])
    func leavingGroupIncludesAutomaticRows(expandedAutomatic: Bool) {
        let a = RoomTabID.window(UUID()), b = RoomTabID.window(UUID()), x = RoomTabID.window(UUID()), y = RoomTabID.window(UUID()), z = RoomTabID.window(UUID())
        let group = UUID(), auto = RoomTabID.file(UUID())
        let current: [RoomTabEntry<RoomTabID>] = [.tab(a), .group(.resource(.files), [auto]), .tab(b), .group(.manual(group), [x, y, z])]
        let after: [RoomTabEntry<RoomTabID>] = [.tab(a), .group(.resource(.files), [auto]), .tab(x), .tab(b), .group(.manual(group), [y, z])]
        let line = IOSPaneLinkedTabs.insertionLine(for: x, from: current, to: after, expandedGroup: expandedAutomatic ? .resource(.files) : .manual(group))
        #expect(line == .after(expandedAutomatic ? .tab(auto) : .group(.resource(.files))))
    }

    @Test("A standalone reorder uses the complete visible rows for its insertion line", arguments: [false, true], [false, true])
    func insertionIncludesInterleavedAutomaticGroup(automaticPresent: Bool, expanded: Bool) throws {
        let a = UUID(), b = UUID(), c = UUID()
        let file = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/auto"))
        let source = RoomTabID.window(c), target = RoomTabID.window(b)
        let model = IOSPaneLinkedTabs(files: automaticPresent ? [file] : [], browsers: [], simulators: [], windows: windows([a, b, c]), storedOrder: [])
        let catalog: [RoomTabID] = [.window(a)] + (automaticPresent ? [.file(file.id)] : []) + [target, source]
        var layout = RoomTabLayout(order: catalog, revision: 2, ordersGroups: true)
        let before = model.sharedEntries(layout)
        let edit = try #require(model.sharedMove(source, before: target, layout: layout))
        let moved = layout.apply(edit, catalog: catalog)
        #expect(moved)
        let after = model.sharedEntries(layout)
        let line = IOSPaneLinkedTabs.insertionLine(for: source, from: before, to: after, expandedGroup: expanded ? .resource(.files) : nil)
        let expected: IOSPaneLinkedTabs.RowID = automaticPresent ? (expanded ? .tab(.file(file.id)) : .group(.resource(.files))) : .tab(.window(a))
        #expect(line == .after(expected))
        let sourceSlot = try #require(after.map(\.id).firstIndex(of: .tab(source)))
        let targetSlot = try #require(after.map(\.id).firstIndex(of: .tab(target)))
        #expect(sourceSlot < targetSlot)
    }

    @Test("Return navigation follows the latest terminal origin without making the resource pane-bound")
    func independentResourceReturnTarget() throws {
        let current = windows([UUID(), UUID()])
        let a = try #require(current[0].panes.first?.workspaceIdentity)
        let b = try #require(current[1].panes.first?.workspaceIdentity)
        let independent = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/Shared", resourceSessionID: a.sessionID))
        let linked = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%0", initialDirectory: "/Agent"))
        let tabs = IOSPaneLinkedTabs(files: [independent, linked], browsers: [], simulators: [], windows: current, storedOrder: [])
        let file = PaneLinkedTabID.file(independent.id)
        #expect(tabs.returnTarget(for: file, openedFrom: nil) == nil)
        #expect(tabs.returnTarget(for: file, openedFrom: a)?.paneID == "%0")
        #expect(tabs.returnTarget(for: file, openedFrom: b)?.paneID == "%1")
        #expect(tabs.sourcePaneID(file) == nil)
        #expect(tabs.resourceGroups.map(\.kind) == [.files])
        #expect(tabs.returnTarget(for: .file(linked.id), openedFrom: b)?.paneID == "%0")

        let replacement = IOSPaneLinkedTabs(files: [independent], browsers: [], simulators: [], windows: windows([UUID(), UUID()]), storedOrder: [])
        #expect(replacement.returnTarget(for: file, openedFrom: a) == nil)
    }

    @Test("Automatic resource groups fold single items in canonical Files -> Browser -> Simulator order and swipe falls back when sourcePaneID is nil or closed")
    func canonicalResourceGroupsAndSwipeBoundary() {
        let file = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%99", initialDirectory: "/Project"))
        let webA = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "Docs", url: "https://docs.example", isLoading: false, isAgentOwned: false, sourcePaneID: "%0")
        let webB = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "Preview", url: "https://preview.example", isLoading: false, isAgentOwned: false)
        let sim = RemoteSimulatorTab(id: UUID(), sessionName: "work", sourcePaneID: "%2", title: "iPhone", runtime: "iOS", isPrimary: true)
        let winID = UUID()
        let model = IOSPaneLinkedTabs(files: [file], browsers: [webA, webB], simulators: [sim], windows: windows([winID]), storedOrder: [])
        let layout = RoomTabLayout(order: [.browser(sim.id), .window(winID), .browser(webA.id), .file(file.id), .browser(webB.id)], revision: 1)

        let entries = model.sharedEntries(layout)
        #expect(entries.map(\.id) == [.tab(.window(winID)), .group(.resource(.files)), .group(.resource(.browser)), .group(.resource(.simulator))])
        #expect(entries[1].tabs == [.file(file.id)])
        #expect(entries[2].tabs == [.browser(webA.id), .browser(webB.id)])
        #expect(entries[3].tabs == [.browser(sim.id)])

        // Swipe inside Browser group cycles webA <-> webB
        #expect(model.adjacentLinkedTab(.browser(webA.id), direction: 1, layout: layout) == .tab(.browser(webB.id)))
        // Live sourcePaneID (%0 belongs to winID) still returns .sourcePane("%0")
        #expect(model.adjacentLinkedTab(.browser(webA.id), direction: -1, layout: layout) == .sourcePane("%0"))
        // Manual resource (sourcePaneID == nil) falls back to adjacent displayed entry (sim) instead of dead-ending
        #expect(model.adjacentLinkedTab(.browser(webB.id), direction: 1, layout: layout) == .tab(.simulator(sim.id)))
        // Closed sourcePaneID (%99 not in live windows) falls back to adjacent window / next resource instead of dead .sourcePane
        #expect(model.adjacentLinkedTab(.file(file.id), direction: -1, layout: layout) == .sourcePane("%0"))
        #expect(model.adjacentLinkedTab(.file(file.id), direction: 1, layout: layout) == .tab(.browser(webA.id)))
        // End of strip (sim has closed %2 and nothing after it) returns nil
        #expect(model.adjacentLinkedTab(.simulator(sim.id), direction: 1, layout: layout) == nil)
    }

    @Test("Resource-only Folder picks the first displayed resource tab in Files -> Browser -> Simulator or shared layout order")
    func firstResourceSelectionForResourceOnlyFolder() {
        let file = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/Project"))
        let web = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "Preview", url: "https://preview.example", isLoading: false, isAgentOwned: false)
        let sim = RemoteSimulatorTab(id: UUID(), sessionName: "work", title: "iPhone", runtime: "iOS", isPrimary: true)
        let model = IOSPaneLinkedTabs(files: [file], browsers: [web], simulators: [sim], windows: [], storedOrder: [])

        // Default canonical order without shared layout -> Files first
        #expect(model.firstResourceSelection(layout: nil, topLevelOrder: []) == .file(file.id))

        // Shared layout with group ordering moving Simulator before Files -> Simulator first
        let simFirstLayout = RoomTabLayout(
            order: [.browser(sim.id), .file(file.id), .browser(web.id)],
            revision: 2,
            ordersGroups: true
        )
        #expect(model.firstResourceSelection(layout: simFirstLayout, topLevelOrder: []) == .simulator(sim.id))

        // Browser-only Folder -> Browser selected
        let browserOnly = IOSPaneLinkedTabs(files: [], browsers: [web], simulators: [], windows: [], storedOrder: [])
        #expect(browserOnly.firstResourceSelection(layout: nil, topLevelOrder: []) == .browser(web.id))

        // Empty Folder -> nil
        let empty = IOSPaneLinkedTabs(files: [], browsers: [], simulators: [], windows: [], storedOrder: [])
        #expect(empty.firstResourceSelection(layout: nil, topLevelOrder: []) == nil)
    }

    @Test("Resource-only Folder reselects the next visible resource when the active resource is closed, while terminal Folders return nil")
    func reconciledResourceOnlySelectionAfterClose() {
        let file = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/Project"))
        let webA = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "Docs", url: "https://docs.example", isLoading: false, isAgentOwned: false)
        let webB = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "Preview", url: "https://preview.example", isLoading: false, isAgentOwned: false)

        // Two Browsers, webA was active and then closed remotely -> only [webB] remains -> selects webB
        let afterBrowserClose = IOSPaneLinkedTabs(files: [], browsers: [webB], simulators: [], windows: [], storedOrder: [])
        #expect(afterBrowserClose.reconciledResourceOnlySelection(current: nil, layout: nil, topLevelOrder: []) == .browser(webB.id))
        #expect(afterBrowserClose.reconciledResourceOnlySelection(current: .browser(webA.id), layout: nil, topLevelOrder: []) == .browser(webB.id))

        // If webB was already selected when webA closed, keep webB
        #expect(afterBrowserClose.reconciledResourceOnlySelection(current: .browser(webB.id), layout: nil, topLevelOrder: []) == .browser(webB.id))

        // Files + Browser where Files was active and closed -> falls through to Browser
        let afterFileClose = IOSPaneLinkedTabs(files: [], browsers: [webB], simulators: [], windows: [], storedOrder: [])
        #expect(afterFileClose.reconciledResourceOnlySelection(current: .file(file.id), layout: nil, topLevelOrder: []) == .browser(webB.id))

        // Failed vs successful NewRoomCreation.finishAttempt lifecycle in a 0-terminal resource-only Folder:
        // Directly exercises the production helper invoked by WindowLayoutView.createWindow's defer block.
        let filesOnly = IOSPaneLinkedTabs(files: [file], browsers: [], simulators: [], windows: [], storedOrder: [])
        var creation = NewRoomCreation()
        var isCreatingWindow = false
        var restoredSelection: PaneLinkedTabID?

        // 1. Creation starts -> selection cleared, creation in flight -> reselection paused (nil).
        isCreatingWindow = true
        let failedRevision = creation.begin(hostID: "host-a", automaticFit: false)
        #expect(filesOnly.reconciledResourceOnlySelection(
            current: nil, layout: nil, topLevelOrder: [],
            isCreatingTerminal: isCreatingWindow || creation.paneID != nil
        ) == nil)

        // 2. Host command fails (no paneID received) -> finishAttempt clears isCreatingWindow, cancels creation,
        // and signals abandoned so the caller restores Files.
        let failedAbandoned = creation.finishAttempt(revision: failedRevision, isCreatingWindow: &isCreatingWindow)
        if failedAbandoned {
            restoredSelection = filesOnly.reconciledResourceOnlySelection(
                current: nil, layout: nil, topLevelOrder: [],
                isCreatingTerminal: isCreatingWindow || creation.paneID != nil
            )
        }
        #expect(failedAbandoned)
        #expect(!isCreatingWindow)
        #expect(creation.paneID == nil)
        #expect(restoredSelection == .file(file.id))

        // 3. Successful creation receives paneID before finishAttempt -> returns false and reselection stays nil.
        restoredSelection = nil
        isCreatingWindow = true
        let okRevision = creation.begin(hostID: "host-a", automaticFit: false)
        let received = creation.receivePaneID("%9", revision: okRevision)
        #expect(received)
        let okAbandoned = creation.finishAttempt(revision: okRevision, isCreatingWindow: &isCreatingWindow)
        #expect(!isCreatingWindow)
        #expect(!okAbandoned)
        #expect(creation.paneID == "%9")
        #expect(filesOnly.reconciledResourceOnlySelection(
            current: nil, layout: nil, topLevelOrder: [],
            isCreatingTerminal: isCreatingWindow || creation.paneID != nil
        ) == nil)

        // Preserved path: Folder with terminal windows returns nil so closing a resource returns to the terminal
        let withTerminal = IOSPaneLinkedTabs(files: [], browsers: [webB], simulators: [], windows: windows([UUID()]), storedOrder: [])
        #expect(withTerminal.reconciledResourceOnlySelection(current: nil, layout: nil, topLevelOrder: []) == nil)
    }

    @Test("Private files mix inside the Files automatic group and can be reordered locally")
    func privateFilesInsideResourceGroup() throws {
        let privateFile = FileBrowserTab(path: "/Private", sourcePaneID: "%1")
        let a = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/A"))
        let b = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/B"))
        let files = [privateFile, a, b]
        let p = PaneLinkedTabID.file(privateFile.id)
        let first = PaneLinkedTabID.file(a.id), second = PaneLinkedTabID.file(b.id)
        let model = IOSPaneLinkedTabs(files: files, browsers: [], simulators: [], windows: [], storedOrder: [p, first, second])
        let host = RoomTabLayout(order: [first.roomTabID, second.roomTabID], revision: 1)

        #expect(model.sharedEntries(host).map(\.id) == [.group(.resource(.files))])
        #expect(model.sharedEntries(host).flatMap(\.tabs) == [p, first, second].map(\.roomTabID))
        #expect(model.adjacentLinkedTab(p, direction: 1, layout: host) == .tab(first))
        let moved = try #require(model.movingPrivateMember(p.roomTabID, before: second.roomTabID, layout: host))
        #expect(moved == [first, p, second])
        let restored = IOSPaneLinkedTabs(files: files, browsers: [], simulators: [], windows: [], storedOrder: moved)
        let movedEntries = restored.sharedEntries(host)
        #expect(IOSPaneLinkedTabs.insertionLine(for: p.roomTabID, from: model.sharedEntries(host), to: movedEntries, expandedGroup: .resource(.files)) == .after(.tab(first.roomTabID)))
        let swapped = RoomTabLayout(order: [second.roomTabID, first.roomTabID], revision: 2)
        let swappedEntries = restored.sharedEntries(swapped)
        #expect(swappedEntries.flatMap(\.tabs) == [second, p, first].map(\.roomTabID))
        #expect(IOSPaneLinkedTabs.insertionLine(for: first.roomTabID, from: movedEntries, to: swappedEntries, expandedGroup: .resource(.files)) == .after(.tab(second.roomTabID)))
        #expect(restored.adjacentLinkedTab(p, direction: 1, layout: swapped) == .tab(first))
    }

    @Test("Swipe skips manually regrouped child and returns live sourcePaneID at boundary, falling back when source pane is closed")
    func swipeSkipsManuallyRegroupedChild() {
        let a = FileBrowserTab(path: "/A", sourcePaneID: "%1")
        let b = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/B"))
        let c = FileBrowserTab(path: "/C", sourcePaneID: "%1")
        let other = FileBrowserTab(hostTab: .init(sessionName: "work", initialDirectory: "/Other"))
        let group = UUID()
        let shared = RoomTabLayout(
            order: [.file(a.id), .file(b.id), .file(c.id), .file(other.id)],
            groups: [.file(b.id): group, .file(other.id): group],
            revision: 1
        )

        // When source pane %1 is live in windows, boundary swipes return .sourcePane("%1").
        let liveModel = IOSPaneLinkedTabs(files: [a, b, c, other], browsers: [], simulators: [], windows: windows([UUID(), UUID()]), storedOrder: [])
        #expect(liveModel.adjacentLinkedTab(.file(a.id), direction: 1, layout: shared) == .tab(.file(c.id)))
        #expect(liveModel.adjacentLinkedTab(.file(c.id), direction: 1, layout: shared) == .sourcePane("%1"))
        #expect(liveModel.adjacentLinkedTab(.file(a.id), direction: -1, layout: shared) == .sourcePane("%1"))

        // When source pane %1 is closed (not in windows), boundary swipe falls back to adjacent manual group member instead of dead-ending.
        let closedModel = IOSPaneLinkedTabs(files: [a, b, c, other], browsers: [], simulators: [], windows: [], storedOrder: [])
        #expect(closedModel.adjacentLinkedTab(.file(a.id), direction: 1, layout: shared) == .tab(.file(c.id)))
        #expect(closedModel.adjacentLinkedTab(.file(a.id), direction: -1, layout: shared) == .tab(.file(other.id)))
    }

    @Test("Source labels still distinguish split panes while resources group by kind")
    func sourceLabelsDistinguishSplitPanes() {
        let file = FileBrowserTab(path: "/project", sourcePaneID: "%1")
        let web = RemoteBrowserTab(id: UUID(), sessionName: "work", title: "Web", url: "about:blank", isLoading: false, isAgentOwned: false, sourcePaneID: "%1")
        let sim = RemoteSimulatorTab(id: UUID(), sessionName: "work", windowID: "@1", sourcePaneID: "%2", title: "Phone", runtime: "iOS", isPrimary: true)
        let windows = TmuxWindow.groupPanes([
            PaneState(paneId: "%1", sessionName: "work", tmuxWindowId: "@1", paneIndex: 0, windowName: "dev"),
            PaneState(paneId: "%2", sessionName: "work", tmuxWindowId: "@1", paneIndex: 1, windowName: "dev"),
        ])
        let layout = IOSPaneLinkedTabs(files: [file], browsers: [web], simulators: [sim], windows: windows, storedOrder: [])
        #expect(layout.resourceGroups.map(\.kind) == [.files, .browser, .simulator])
        #expect(layout.title(for: "%1") == "dev · 1")
        #expect(layout.title(for: "%2") == "dev · 2")
        #expect(layout.sourcePaneID(.simulator(sim.id)) == "%2")
        #expect(layout.sourceWindow(for: .simulator(sim.id))?.id == windows.first?.id)
        #expect(layout.sourceWindow(for: .file(UUID())) == nil)
    }

    private func windows(_ ids: [UUID]) -> [TmuxWindow] {
        let session = UUID()
        return TmuxWindow.groupPanes(ids.enumerated().map { index, id in
            PaneState(
                paneId: "%\(index)", sessionName: "work", windowIndex: index, tmuxWindowId: "@\(index)", paneIndex: 0,
                workspaceIdentity: .init(serverID: "server", sessionID: session, windowID: id, paneID: UUID())
            )
        })
    }
}
