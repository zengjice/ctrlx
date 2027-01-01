@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

/// Reconciles saved IDs against live tabs, including legacy interleaved layouts.
/// The presentation layer subsequently groups pane-linked children; raw stored
/// order still determines the order of children within each group.
@Suite("TabDragPayload.reconciledOrder")
struct TabStripOrderTests {
    @Test("Dropping on a target always inserts before its leading indicator")
    func dropInsertionIsSymmetric() {
        let a = TabDragPayload.window("@1")
        let b = TabDragPayload.window("@2")
        let c = TabDragPayload.window("@3")

        #expect(TabDragPayload.moving(a, before: c, in: [a, b, c]) == [b, a, c])
        #expect(TabDragPayload.moving(c, before: a, in: [a, b, c]) == [c, a, b])
        #expect(TabDragPayload.moving(a, before: b, in: [a, b, c]) == nil)
    }

    @Test("Window rollback preserves a later file-tab move")
    func rollbackPreservesNonWindowChanges() {
        let file = UUID()
        let before: [TabDragPayload] = [.window("@1"), .file(file), .window("@2"), .window("@3")]
        let pending: [TabDragPayload] = [.file(file), .window("@3"), .window("@1"), .window("@2")]

        #expect(TabDragPayload.restoringWindowOrder(from: before, in: pending) == [
            .file(file), .window("@1"), .window("@2"), .window("@3"),
        ])
    }

    @Test("New sessions omit Git until explicitly opened")
    func defaultOrder() {
        let w1 = "win-1"
        let w2 = "win-2"
        let file = UUID()
        let browser = UUID()

        let order = TabDragPayload.reconciledOrder(
            windowIds: [w1, w2],
            fileTabIds: [file],
            browserTabIds: [browser],
            storedOrder: []
        )

        #expect(order == [
            .window(w1),
            .window(w2),
            .fileExplorer,
            .file(file),
            .browser(browser),
        ])
    }

    @Test("A browser dragged between two windows keeps its interleaved position")
    func interleavedOrderIsPreserved() {
        // Reproduces issue #566: starting layout T1-T2-FileExplorer-Browser,
        // the user drags Browser to sit between T1 and T2.
        let t1 = "win-1"
        let t2 = "win-2"
        let browser = UUID()

        let reordered: [TabDragPayload] = [
            .window(t1),
            .browser(browser),
            .window(t2),
            .fileExplorer,
        ]

        let order = TabDragPayload.reconciledOrder(
            windowIds: [t1, t2],
            fileTabIds: [],
            browserTabIds: [browser],
            storedOrder: reordered
        )

        #expect(order == reordered)
    }

    @Test("New windows slot in just before the file explorer")
    func newWindowSlotsInBeforeFileExplorer() {
        let t1 = "win-1"
        let t2 = "win-2"
        let browser = UUID()

        // Stored order only knows about T1 + Browser (reordered); a new
        // window T2 has just appeared and is not yet in the stored order.
        let stored: [TabDragPayload] = [
            .window(t1),
            .browser(browser),
            .fileExplorer,
        ]

        let order = TabDragPayload.reconciledOrder(
            windowIds: [t1, t2],
            fileTabIds: [],
            browserTabIds: [browser],
            storedOrder: stored
        )

        #expect(order == [
            .window(t1),
            .browser(browser),
            .window(t2),
            .fileExplorer,
        ])
    }

    @Test("Entries whose underlying data is gone drop out of the order")
    func staleEntriesArePruned() {
        let t1 = "win-1"
        let goneWindow = "win-gone"
        let goneBrowser = UUID()

        let stored: [TabDragPayload] = [
            .window(t1),
            .window(goneWindow),
            .browser(goneBrowser),
            .fileExplorer,
        ]

        let order = TabDragPayload.reconciledOrder(
            windowIds: [t1],
            fileTabIds: [],
            browserTabIds: [],
            storedOrder: stored
        )

        #expect(order == [.window(t1), .fileExplorer])
    }

    @Test("Reconciliation is idempotent")
    func idempotent() {
        let t1 = "win-1"
        let t2 = "win-2"
        let browser = UUID()
        let stored: [TabDragPayload] = [
            .window(t1),
            .browser(browser),
            .window(t2),
            .fileExplorer,
        ]

        let once = TabDragPayload.reconciledOrder(
            windowIds: [t1, t2],
            fileTabIds: [],
            browserTabIds: [browser],
            storedOrder: stored
        )
        let twice = TabDragPayload.reconciledOrder(
            windowIds: [t1, t2],
            fileTabIds: [],
            browserTabIds: [browser],
            storedOrder: once
        )

        #expect(once == twice)
    }

    @Test("Duplicate refs in the stored order collapse to a single entry")
    func duplicateRefsAreDeduped() {
        let t1 = "win-1"
        let browser = UUID()

        // A corrupt/legacy stored order containing the same refs twice.
        let stored: [TabDragPayload] = [
            .window(t1),
            .window(t1),
            .fileExplorer,
            .browser(browser),
            .browser(browser),
        ]

        let order = TabDragPayload.reconciledOrder(
            windowIds: [t1],
            fileTabIds: [],
            browserTabIds: [browser],
            storedOrder: stored
        )

        #expect(order == [.window(t1), .fileExplorer, .browser(browser)])
    }

    @Test("New windows append before an absent file explorer falls back to the end")
    func newWindowsFallBackToEndWhenNoFileExplorerStored() {
        let t1 = "win-1"
        let t2 = "win-2"

        // Stored order omits the file explorer entirely; both windows are
        // live, so the `insertAt ?? order.count` fallback drives placement.
        let stored: [TabDragPayload] = [.window(t1)]

        let order = TabDragPayload.reconciledOrder(
            windowIds: [t1, t2],
            fileTabIds: [],
            browserTabIds: [],
            storedOrder: stored
        )

        #expect(order == [.window(t1), .window(t2), .fileExplorer])
    }

    @Test("Remote sessions omit the file explorer and git tab entirely")
    func remoteDefaultOrderHasNoFileExplorer() {
        let t1 = "win-1"
        let t2 = "win-2"
        let browser = UUID()

        let order = TabDragPayload.reconciledOrder(
            windowIds: [t1, t2],
            fileTabIds: [],
            browserTabIds: [browser],
            storedOrder: [],
            includeFileExplorer: false,
            includeGit: false
        )

        #expect(order == [.window(t1), .window(t2), .browser(browser)])
    }

    @Test("A new remote window slots in before the first browser tab")
    func remoteNewWindowSlotsInBeforeBrowser() {
        let t1 = "win-1"
        let t2 = "win-2"
        let browser = UUID()

        // Stored order knows T1 + Browser; a new window T2 has just appeared.
        // The old inline remote cycler dropped it from Cmd-Shift-[/] cycling
        // (issue #566); the shared helper must slot it in.
        let stored: [TabDragPayload] = [
            .window(t1),
            .browser(browser),
        ]

        let order = TabDragPayload.reconciledOrder(
            windowIds: [t1, t2],
            fileTabIds: [],
            browserTabIds: [browser],
            storedOrder: stored,
            includeFileExplorer: false,
            includeGit: false
        )

        #expect(order == [.window(t1), .window(t2), .browser(browser)])
    }

    @Test("A dragged Git tab keeps its interleaved position")
    func gitTabInterleaveIsPreserved() {
        let t1 = "win-1"
        let t2 = "win-2"

        // The user dragged the Git tab to sit between the two terminals.
        let reordered: [TabDragPayload] = [
            .window(t1),
            .git,
            .window(t2),
            .fileExplorer,
        ]

        let order = TabDragPayload.reconciledOrder(
            windowIds: [t1, t2],
            fileTabIds: [],
            browserTabIds: [],
            storedOrder: reordered
        )

        #expect(order == reordered)
    }

    @Test("Reconciliation does not recreate a closed Git tab")
    func closedGitStaysClosed() {
        let t1 = "win-1"

        let stored: [TabDragPayload] = [
            .window(t1),
            .fileExplorer,
        ]

        let order = TabDragPayload.reconciledOrder(
            windowIds: [t1],
            fileTabIds: [],
            browserTabIds: [],
            storedOrder: stored
        )

        #expect(order == [.window(t1), .fileExplorer])
    }

    @Test("Opening Git is explicit and idempotent; closing keeps other tabs")
    @MainActor
    func gitLifecycle() {
        let tabs = RoomFileTabsState()
        tabs.tabOrder = [.window("@1")]
        #expect(!tabs.isGitOpen)
        tabs.selectLeftGit()
        tabs.selectLeftGit()
        #expect(tabs.tabOrder == [.git, .window("@1")])
        #expect(tabs.isGitSelected)
        #expect(!tabs.isPrivateWorkbenchEmpty)
        _ = tabs.selectLeftTerminalWindow("@1")
        #expect(!tabs.isGitSelected && tabs.isGitOpen)
        #expect(!tabs.isPrivateWorkbenchEmpty)
        tabs.closeGit()
        #expect(!tabs.isGitOpen && !tabs.isGitSelected)
        #expect(TabDragPayload.reconciledOrder(
            windowIds: ["@1"], fileTabIds: [], browserTabIds: [],
            storedOrder: tabs.tabOrder, includeFileExplorer: false
        ) == [.window("@1")])
        tabs.selectLeftGit()
        #expect(tabs.isGitOpen && tabs.isGitSelected)
    }

    @Test("Human Files join existing Files in order without jumping ahead of terminals, keeping split positions")
    @MainActor
    func humanFilesDefaultPosition() {
        let tabs = RoomFileTabsState()
        let first = UUID(), second = UUID(), agentFile = UUID(), browser = UUID()
        tabs.directoryTabs[first] = .init(id: first, path: "/repo")
        tabs.directoryTabs[second] = .init(id: second, path: "/other")
        tabs.directoryTabs[agentFile] = .init(id: agentFile, path: "/agent", sourcePaneID: "%1")
        tabs.tabOrder = [.window("@1"), .file(agentFile), .browser(browser), .file(first)]
        tabs.rightSide = [.file(first)]
        tabs.placeNewHumanFilesTab(first)
        #expect(tabs.tabOrder == [.window("@1"), .file(agentFile), .file(first), .browser(browser)])
        tabs.selectLeftGit()
        tabs.placeNewHumanFilesTab(second)
        #expect(tabs.tabOrder == [.git, .window("@1"), .file(agentFile), .file(first), .file(second), .browser(browser)])
        #expect(tabs.rightSide == [.file(first)])
        // Selecting an already open Git tab must not undo a later user reorder.
        tabs.tabOrder = [.file(first), .window("@1"), .git, .file(second), .file(agentFile), .browser(browser)]
        tabs.selectLeftGit()
        #expect(tabs.tabOrder.first == .file(first))
        tabs.selectLeftGit(placeAtFront: true)
        #expect(tabs.tabOrder.first == .git)
        #expect(tabs.tabOrder.filter { $0 == .git }.count == 1)
        tabs.tabOrder = [.window("@1"), .file(first), .git]
        tabs.rightSide = [.git]
        tabs.isGitSelected = false
        tabs.selectLeftGit(placeAtFront: true)
        #expect(tabs.tabOrder.first == .git)
        #expect(tabs.rightSide == [.git] && !tabs.isGitSelected)
        tabs.tabOrder = [.git, .window("@1"), .file(first), .browser(browser), .file(agentFile)]
        tabs.placeNewHumanFilesTab(second)
        #expect(tabs.tabOrder == [.git, .window("@1"), .file(first), .browser(browser), .file(agentFile), .file(second)])
    }

    @Test("New human Files publish their position inside the Files group after existing Files", arguments: [UInt64(0), UInt64(5)])
    @MainActor
    func humanFilesSharedPosition(revision: UInt64) {
        let tabs = RoomFileTabsState(), first = UUID(), new = UUID(), terminal = UUID(), browser = UUID()
        for id in [first, new] {
            tabs.directoryTabs[id] = .init(id: id, path: "/repo")
            tabs.openFileTabs.append(.init(id: id, path: "/repo", directoryPath: "/repo", isDirectory: true))
        }
        let ids: [TabDragPayload: RoomTabID] = [.window("@1"): .window(terminal), .file(first): .file(first), .file(new): .file(new), .browser(browser): .browser(browser)]
        var layout = RoomTabLayout(order: [.window(terminal), .file(first), .file(new)], revision: revision)
        tabs.tabOrder = [.git, .window("@1"), .file(first), .file(new)]
        var sent = false
        let shared = SharedWorkbenchTabLayout(snapshot: .init(ids: ids, layout: layout)) { edit, _, _, _, done in
            sent = true
            let changed = layout.apply(edit, catalog: [.window(terminal), .file(first), .file(new)])
            #expect(changed)
            done()
        }
        tabs.placeNewHumanFilesTab(new, windows: ["@1"], panes: [], shared: shared, includeGit: true)
        #expect(sent)
        #expect(tabs.tabOrder == [.git, .window("@1"), .file(first), .file(new)])
        #expect(layout.order == [.window(terminal), .file(first), .file(new)])
    }

    @Test("Closing right Git chooses the remaining terminal or collapses the split")
    @MainActor
    func closeRightGit() {
        let tabs = RoomFileTabsState()
        tabs.tabOrder = [.window("@1"), .git, .window("@2")]
        tabs.rightSide = [.git, .window("@2")]
        tabs.selectedRight = .git
        tabs.closeGit()
        tabs.reconcileRightPaneSelection(sessionWindowIDs: ["@1", "@2"], includeLocalTabs: true)
        #expect(tabs.selectedRight == .window("@2"))
        #expect(tabs.rightSide == [.window("@2")])

        tabs.tabOrder.append(.git)
        tabs.rightSide = [.git]
        tabs.selectedRight = .git
        tabs.closeGit()
        tabs.reconcileRightPaneSelection(sessionWindowIDs: ["@1", "@2"], includeLocalTabs: true)
        #expect(!tabs.isSplit && tabs.selectedRight == nil)
    }

    @Test("Closing background Git leaves the selected file untouched")
    @MainActor
    func closeBackgroundGit() {
        let tabs = RoomFileTabsState()
        let file = OpenFileTab(path: "/tmp/note.md", directoryPath: "/tmp")
        tabs.openFileTabs = [file]
        tabs.selectLeftGit()
        tabs.selectedFileTabId = file.id
        tabs.closeGit()
        #expect(tabs.selectedFileTabId == file.id)
        #expect(tabs.openFileTabs == [file])
    }

    @Test("Git alone can occupy the left split until closed")
    @MainActor
    func gitKeepsLeftSplitAlive() {
        let tabs = RoomFileTabsState()
        tabs.selectLeftGit()
        _ = tabs.selectLeftTerminalWindow("@1")
        tabs.rightSide = [.window("@1")]
        tabs.selectedRight = .window("@1")
        #expect(!tabs.reconcileRightPaneSelection(sessionWindowIDs: ["@1"], includeLocalTabs: true))
        tabs.repairLeftContent(hasTerminal: false)
        #expect(tabs.isSplit && tabs.isGitSelected)
        tabs.closeGit()
        #expect(tabs.reconcileRightPaneSelection(sessionWindowIDs: ["@1"], includeLocalTabs: true))
        #expect(!tabs.isSplit)
    }
}
