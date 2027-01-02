import AppKit
import Clocks
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Observation
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
final private class SpyWindowDelegate: NSObject, NSWindowDelegate {
    var shouldCloseReturnValue = true
    var shouldCloseCalls = 0
    var willCloseCalls = 0
    var didResizeCalls = 0

    func windowShouldClose(_: NSWindow) -> Bool {
        shouldCloseCalls += 1
        return shouldCloseReturnValue
    }

    func windowWillClose(_: Notification) {
        willCloseCalls += 1
    }

    func windowDidResize(_: Notification) {
        didResizeCalls += 1
    }
}

@MainActor
@Observable
final private class SwitchableWorkflowEndpointsBox {
    var includeRemote = true
}

/// Headless test window supporting deterministic `sheetParent` and `attachedSheet`
/// relationships without relying on WindowServer sheet animations.
final private class StubSheetWindow: NSWindow {
    weak var stubSheetParent: NSWindow?
    weak var stubAttachedSheet: NSWindow?

    override var sheetParent: NSWindow? {
        stubSheetParent ?? super.sheetParent
    }

    override var attachedSheet: NSWindow? {
        stubAttachedSheet ?? super.attachedSheet
    }
}

@MainActor
@Suite(.serialized)
struct MainSidebarWorkflowsTests {
    @Test("AC1 & AC4: Left sidebar Workflows tab decouples from right Room workspace, expands collapsed sidebar, and isolates dual-window navigation")
    func decoupledSidebarAndDualWindowNavigation() {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            // AC1: Right Room workspace always stays enabled regardless of left sidebar tab.
            #expect(MainView.allowsRoomWorkspaceActions(hasDetachedWorkspace: false, mainSidebarTab: .workflows))
            #expect(MainView.allowsRoomWorkspaceActions(hasDetachedWorkspace: false, mainSidebarTab: .rooms))
            #expect(MainView.allowsRoomWorkspaceActions(hasDetachedWorkspace: true, mainSidebarTab: .workflows))

            // Constraint #6: Collapsed sidebar always expands to Workflows rather than toggling to Rooms.
            let collapsedWorkflows = MainView.nextWorkflowsSidebarState(columnVisibility: .detailOnly, currentTab: .workflows)
            #expect(collapsedWorkflows.columnVisibility == .all)
            #expect(collapsedWorkflows.tab == .workflows)

            let collapsedRooms = MainView.nextWorkflowsSidebarState(columnVisibility: .detailOnly, currentTab: .rooms)
            #expect(collapsedRooms.columnVisibility == .all)
            #expect(collapsedRooms.tab == .workflows)

            let visibleRooms = MainView.nextWorkflowsSidebarState(columnVisibility: .all, currentTab: .rooms)
            #expect(visibleRooms.columnVisibility == .all)
            #expect(visibleRooms.tab == .workflows)

            let visibleWorkflows = MainView.nextWorkflowsSidebarState(columnVisibility: .all, currentTab: .workflows)
            #expect(visibleWorkflows.columnVisibility == .all)
            #expect(visibleWorkflows.tab == .rooms)

            // AC4: Dual-window navigation isolation, sidebar reveal request, and shared unconfirmed starts.
            let coordinator = AppCoordinator()
            let hostID = UUID()
            let defA = UUID()
            let runID = UUID()
            var openCalls = 0
            coordinator.openWorkflowsAction = { openCalls += 1 }
            let initialReveal = coordinator.revealMainSidebarRequest

            coordinator.standaloneWorkflowNavigation.applyNavigationImmediately(to: [.host("remote-host")])
            coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
            coordinator.workflowNavigation.activeStartDraft = .init(
                route: "local",
                hostID: hostID,
                definitionID: defA,
                hasUncommittedChanges: true,
                hasUnconfirmedStart: false
            )

            // Incoming workflow notification switches left sidebar to Workflows, requests reveal,
            // and queues on dirty draft without touching standalone window.
            coordinator.openMainWorkflows(
                path: [.host("local"), .run(route: "local", hostID: hostID, id: runID)],
                source: .externalNotification
            )
            #expect(coordinator.mainSidebarTab == .workflows)
            #expect(coordinator.revealMainSidebarRequest == initialReveal + 1)
            #expect(openCalls == 1)
            #expect(coordinator.workflowNavigation.path == [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
            #expect(coordinator.workflowNavigation.queuedExternalNavigation?.path == [.host("local"), .run(route: "local", hostID: hostID, id: runID)])
            #expect(coordinator.standaloneWorkflowNavigation.path == [.host("remote-host")])
            #expect(coordinator.standaloneWorkflowNavigation.queuedExternalNavigation == nil)

            // Shared unconfirmed start store prevents duplicate starts across main panel & standalone window.
            #expect(coordinator.workflowNavigation.unconfirmedStartStore === coordinator.standaloneWorkflowNavigation.unconfirmedStartStore)
            let sharedKey = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: defA)
            let reqID = UUID()
            coordinator.workflowNavigation.storeStartDraft(
                .init(
                    input: .init(text: "Timed out in floating panel"), attachments: [:], importedIDs: [],
                    roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                    selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                    expiresAt: Date().addingTimeInterval(3_600),
                    pendingStart: .start(definitionID: defA, expectedRevision: 1, requestID: reqID, authorizationExpiresAt: Date().addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
                ),
                for: sharedKey
            )
            #expect(coordinator.standaloneWorkflowNavigation.storedStartDraft(for: sharedKey)?.pendingStartRequestID == reqID)
            coordinator.standaloneWorkflowNavigation.markStartRequestResolved(reqID, for: sharedKey)
            #expect(coordinator.workflowNavigation.storedStartDraft(for: sharedKey) == nil)

            // Detached terminal Cmd-Shift-W (route: nil) reveals Workflows sidebar without clobbering active draft.
            coordinator.mainSidebarTab = .rooms
            coordinator.openMainWorkflows(route: nil, source: .userSelection)
            #expect(coordinator.mainSidebarTab == .workflows)
            #expect(coordinator.revealMainSidebarRequest == initialReveal + 2)
            #expect(openCalls == 2)
            #expect(coordinator.workflowNavigation.path == [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
        }
    }

    @Test("AC2 & Constraint #3: Non-modal WorkflowDetailPanel isolates Cmd+W, Cmd+V, keyDown, split clicks, and sub-sheets from main window terminal")
    func floatingPanelKeyboardAndCloseRoutingIsolation() throws {
        _ = NSApplication.shared
        let mainWindow = StubSheetWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_000, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        mainWindow.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 700))
        mainWindow.contentView = container
        defer { mainWindow.close() }

        let terminal = InteractiveTerminalView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 700))
        var rawInputs: [Data] = []
        terminal.onRawInput = { rawInputs.append($0) }
        container.addSubview(terminal)
        #expect(terminal.focusTerminal())
        #expect(mainWindow.firstResponder === terminal.terminalView)

        let panelWindow = StubSheetWindow(
            contentRect: NSRect(x: -9_900, y: -9_900, width: 640, height: 560),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panelWindow.isReleasedWhenClosed = false
        defer { panelWindow.close() }

        let panelSubSheet = StubSheetWindow(
            contentRect: NSRect(x: -9_850, y: -9_850, width: 480, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panelSubSheet.isReleasedWhenClosed = false
        panelSubSheet.stubSheetParent = panelWindow
        defer { panelSubSheet.close() }

        let nestedSheet = StubSheetWindow(
            contentRect: NSRect(x: -9_840, y: -9_840, width: 320, height: 220),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        nestedSheet.isReleasedWhenClosed = false
        nestedSheet.stubSheetParent = panelSubSheet
        defer { nestedSheet.close() }

        let mainSheet = StubSheetWindow(
            contentRect: NSRect(x: -9_880, y: -9_880, width: 480, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        mainSheet.isReleasedWhenClosed = false
        mainSheet.stubSheetParent = mainWindow
        defer { mainSheet.close() }

        let notesPanel = StubSheetWindow(
            contentRect: NSRect(x: -9_800, y: -9_800, width: 520, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        notesPanel.isReleasedWhenClosed = false
        defer { notesPanel.close() }

        let archivedPanel = StubSheetWindow(
            contentRect: NSRect(x: -9_700, y: -9_700, width: 520, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        archivedPanel.isReleasedWhenClosed = false
        defer { archivedPanel.close() }

        // Key events targeting the floating panel must NEVER be intercepted by mainWindow's terminal.
        let panelCmdV = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: panelWindow.windowNumber,
            context: nil,
            characters: "v",
            charactersIgnoringModifiers: "v",
            isARepeat: false,
            keyCode: 9
        ))
        let panelArrow = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: panelWindow.windowNumber,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 123
        ))
        #expect(!terminal.interceptTerminalKeyDown(panelCmdV))
        #expect(!terminal.performKeyEquivalent(with: panelCmdV))
        #expect(!terminal.interceptTerminalKeyDown(panelArrow))
        #expect(rawInputs.isEmpty)

        // Even a Cmd+V event tagged with mainWindow must NOT paste when panelWindow or a sub-sheet
        // holds key focus, or when mainWindow has an attached sheet; while headless mainWindow (no keyWindow)
        // and key mainWindow continue accepting mainWindow events (preserving existing terminal suites).
        let mainCmdV = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: mainWindow.windowNumber,
            context: nil,
            characters: "v",
            charactersIgnoringModifiers: "v",
            isARepeat: false,
            keyCode: 9
        ))
        #expect(!terminal.ownsTerminalKeyEvent(mainCmdV, activeKeyWindow: panelWindow))
        #expect(!terminal.ownsTerminalKeyEvent(mainCmdV, activeKeyWindow: panelSubSheet))
        #expect(!terminal.ownsTerminalKeyEvent(panelCmdV, activeKeyWindow: mainWindow))
        #expect(terminal.ownsTerminalKeyEvent(mainCmdV, activeKeyWindow: mainWindow))
        #expect(terminal.ownsTerminalKeyEvent(mainCmdV, activeKeyWindow: nil))
        mainWindow.stubAttachedSheet = mainSheet
        #expect(!terminal.ownsTerminalKeyEvent(mainCmdV, activeKeyWindow: nil))
        mainWindow.stubAttachedSheet = nil

        // Split focus ignores mouse clicks belonging to the floating panel while remaining enabled for mainWindow.
        let splitFocus = WorkbenchSplitFocusView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 700))
        let tabs = RoomFileTabsState()
        tabs.rightSide = [.window("@2")]
        tabs.splitRatio = 0.5
        splitFocus.tabs = tabs
        splitFocus.isEnabled = true
        var interactions = 0
        splitFocus.onInteraction = { interactions += 1 }
        container.addSubview(splitFocus)
        defer { splitFocus.stop() }

        let panelClick = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 800, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: panelWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        splitFocus.record(panelClick)
        #expect(!tabs.isRightPaneFocused)
        #expect(interactions == 0)

        let mainClick = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 800, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: mainWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        splitFocus.record(mainClick)
        #expect(tabs.isRightPaneFocused)
        #expect(interactions == 1)

        // Cmd+W routing: panel, panel sub-sheet, nested sheet, main-window sheet, notes/archived panels, main window.
        #expect(MainView.resolveCloseTabRoute(
            keyWindow: panelWindow,
            mainWindow: mainWindow,
            workflowPanel: panelWindow,
            notesPanel: notesPanel,
            archivedPanel: archivedPanel,
            isPresentingRoomPicker: false
        ) == .closeWorkflowPanel)

        panelWindow.stubAttachedSheet = panelSubSheet
        #expect(MainView.resolveCloseTabRoute(
            keyWindow: panelWindow,
            mainWindow: mainWindow,
            workflowPanel: panelWindow,
            notesPanel: notesPanel,
            archivedPanel: archivedPanel,
            isPresentingRoomPicker: false
        ) == .ignore)
        #expect(MainView.resolveCloseTabRoute(
            keyWindow: panelSubSheet,
            mainWindow: mainWindow,
            workflowPanel: panelWindow,
            notesPanel: notesPanel,
            archivedPanel: archivedPanel,
            isPresentingRoomPicker: false
        ) == .closeKeyWindowSheet)
        #expect(MainView.resolveCloseTabRoute(
            keyWindow: nestedSheet,
            mainWindow: mainWindow,
            workflowPanel: panelWindow,
            notesPanel: notesPanel,
            archivedPanel: archivedPanel,
            isPresentingRoomPicker: false
        ) == .closeKeyWindowSheet)
        panelWindow.stubAttachedSheet = nil

        #expect(MainView.resolveCloseTabRoute(
            keyWindow: mainSheet,
            mainWindow: mainWindow,
            workflowPanel: panelWindow,
            notesPanel: notesPanel,
            archivedPanel: archivedPanel,
            isPresentingRoomPicker: false
        ) == .closeKeyWindowSheet)
        #expect(MainView.resolveCloseTabRoute(
            keyWindow: mainSheet,
            mainWindow: mainWindow,
            workflowPanel: panelWindow,
            notesPanel: notesPanel,
            archivedPanel: archivedPanel,
            isPresentingRoomPicker: true
        ) == .dismissRoomPicker)
        #expect(MainView.resolveCloseTabRoute(
            keyWindow: notesPanel,
            mainWindow: mainWindow,
            workflowPanel: panelWindow,
            notesPanel: notesPanel,
            archivedPanel: archivedPanel,
            isPresentingRoomPicker: false
        ) == .closeNotesPanel)
        #expect(MainView.resolveCloseTabRoute(
            keyWindow: archivedPanel,
            mainWindow: mainWindow,
            workflowPanel: panelWindow,
            notesPanel: notesPanel,
            archivedPanel: archivedPanel,
            isPresentingRoomPicker: false
        ) == .closeArchivedPanel)
        #expect(MainView.resolveCloseTabRoute(
            keyWindow: mainWindow,
            mainWindow: mainWindow,
            workflowPanel: panelWindow,
            notesPanel: notesPanel,
            archivedPanel: archivedPanel,
            isPresentingRoomPicker: false
        ) == .closeMainWindowTab)
    }

    @Test("AC2, AC3 & Constraints #1, #2, #4, #5: WorkflowDetailPanel lifecycle, frame clamping, parent sheet suspension, and cancellable main-window close")
    func floatingPanelLifecycleAndMainWindowCloseGuard() async throws {
        _ = NSApplication.shared
        let spyDelegate = SpyWindowDelegate()
        let mainWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_100, height: 760),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        mainWindow.isReleasedWhenClosed = false
        mainWindow.delegate = spyDelegate
        mainWindow.orderBack(nil)
        defer { mainWindow.close() }

        var performedMainCloseCount = 0
        let controller = WorkflowDetailPanelController(
            performMainWindowClose: { window in
                performedMainCloseCount += 1
                _ = window.delegate?.windowShouldClose?(window)
            }
        )
        controller.attach(to: mainWindow)

        // Proxy must forward unrelated NSWindowDelegate callbacks to SwiftUI/original delegate.
        mainWindow.delegate?.windowDidResize?(Notification(name: NSWindow.didResizeNotification, object: mainWindow))
        #expect(spyDelegate.didResizeCalls == 1)

        let nav = AgentWorkflowNavigation()
        let hostID = UUID()
        let defA = UUID()
        let defB = UUID()
        let detailA = AgentWorkflowNavigation.Destination.configuration(route: "local", hostID: hostID, id: defA)
        let detailB = AgentWorkflowNavigation.Destination.configuration(route: "local", hostID: hostID, id: defB)

        nav.applyNavigationImmediately(to: [.host("local"), detailA])
        controller.sync(
            detail: detailA,
            hostRoute: "local",
            requestToken: nav.detailPresentationRequestToken,
            navigation: nav
        ) {
            AnyView(Text("Detail A"))
        }

        let panel = try #require(controller.window)
        #expect(panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(!panel.isFloatingPanel)
        #expect(!panel.hidesOnDeactivate)
        #expect(panel.minSize == NSSize(width: 540, height: 460))
        #expect(panel.parent === mainWindow)
        #expect(controller.state.isVisible)

        // Key-window tracking reflects panel & sub-sheet focus and clears when main window regains key focus.
        let subSheet = StubSheetWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        subSheet.isReleasedWhenClosed = false
        subSheet.stubSheetParent = panel
        defer { subSheet.close() }
        controller.updateKeyWindowState(keyWindow: panel)
        #expect(controller.state.isPanelOrSheetKey)
        controller.updateKeyWindowState(keyWindow: subSheet)
        #expect(controller.state.isPanelOrSheetKey)
        controller.updateKeyWindowState(keyWindow: mainWindow)
        #expect(!controller.state.isPanelOrSheetKey)

        // Constraint #2: Transient nil attach (fullscreen/reparenting) must NOT close panel or drop draft.
        let draftKey = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: defA)
        nav.activeStartDraft = .init(
            route: "local",
            hostID: hostID,
            definitionID: defA,
            hasUncommittedChanges: true,
            hasUnconfirmedStart: false
        )
        var cleanupCalls = 0
        nav.pendingStartDraftCleanup = { cleanupCalls += 1 }
        controller.attach(to: nil)
        #expect(controller.window === panel)
        #expect(nav.activeStartDraft?.blocksNavigation == true)
        #expect(cleanupCalls == 0)

        // Constraint #5: Main-window sheet suspends panel visibility (pausing polling/read acks)
        // without destroying the panel or losing drafts, then restores the same panel instance.
        controller.handleParentWillBeginSheet()
        #expect(controller.isSuspendedForParentSheet)
        #expect(!controller.state.isVisible)
        #expect(controller.window === panel)
        #expect(!panel.isVisible)
        #expect(nav.activeStartDraft?.blocksNavigation == true)

        controller.handleParentDidEndSheet()
        #expect(!controller.isSuspendedForParentSheet)
        #expect(controller.state.isVisible)
        #expect(controller.window === panel)
        #expect(nav.activeStartDraft?.blocksNavigation == true)

        // Miniaturize / deminiaturize toggles visibility without dropping drafts.
        controller.handleParentDidMiniaturize()
        #expect(!controller.state.isVisible)
        #expect(controller.window === panel)
        controller.handleParentDidDeminiaturize()
        #expect(controller.state.isVisible)

        // Constraint #1: Active blocking internal sheet blocks panel close, sidebar navigation,
        // protected actions, and main window close while bumping detailPresentationRequestToken.
        let modalSheetID = UUID()
        nav.registerInternalSheet(modalSheetID, blocksAutoDismiss: true)
        let tokenBeforeModal = nav.detailPresentationRequestToken
        nav.requestNavigation(to: [.host("local"), detailB], source: .userSelection)
        #expect(nav.path == [.host("local"), detailA])
        #expect(nav.pendingUserNavigation == nil)
        #expect(nav.detailPresentationRequestToken == tokenBeforeModal + 1)

        var protectedRan = false
        nav.requestProtectedAction { protectedRan = true }
        #expect(!protectedRan)
        #expect(nav.detailPresentationRequestToken == tokenBeforeModal + 2)

        controller.requestClose()
        #expect(controller.window === panel)
        #expect(mainWindow.delegate?.windowShouldClose?(mainWindow) == false)
        #expect(spyDelegate.shouldCloseCalls == 0)

        // External notifications queue while blocking sheet is active.
        let notifRun = AgentWorkflowNavigation.Destination.run(route: "local", hostID: hostID, id: UUID())
        nav.requestNavigation(to: [.host("local"), notifRun], source: .externalNotification)
        #expect(nav.queuedExternalNavigation?.path == [.host("local"), notifRun])
        nav.dismissQueuedExternalNavigation()
        nav.unregisterInternalSheet(modalSheetID)

        // Constraint #2: Main-window close with dirty draft prompts with `isCloseDetail == true`,
        // preserves draft on Cancel, and cleans up + closes once without double-confirmation on Confirm.
        #expect(mainWindow.delegate?.windowShouldClose?(mainWindow) == false)
        #expect(nav.pendingUserNavigation?.isCloseDetail == true)
        #expect(performedMainCloseCount == 0)

        // Clicking another sidebar item while close confirmation is already active must NOT mutate it.
        nav.requestNavigation(to: [.host("local"), detailB], source: .userSelection)
        #expect(nav.pendingUserNavigation?.isCloseDetail == true)

        // User chooses Keep Editing -> main window stays open and attachments are untouched.
        nav.cancelPendingUserNavigation()
        #expect(nav.activeStartDraft?.blocksNavigation == true)
        #expect(cleanupCalls == 0)
        #expect(performedMainCloseCount == 0)

        // User tries closing main window again and confirms Discard & Close.
        #expect(mainWindow.delegate?.windowShouldClose?(mainWindow) == false)
        #expect(nav.pendingUserNavigation?.isCloseDetail == true)
        await nav.confirmPendingUserNavigation()
        #expect(cleanupCalls == 1)
        #expect(nav.activeStartDraft == nil)
        #expect(controller.window == nil)
        #expect(!controller.state.isVisible)
        #expect(performedMainCloseCount == 1)
        #expect(spyDelegate.shouldCloseCalls == 1)

        // Constraint #2 (unconfirmed start): Closing main window preserves requestID & attachments
        // in shared store for idempotent retry and closes cleanly on Leave Anyway.
        let unconfirmedRequestID = UUID()
        let unconfirmedExpiry = Date().addingTimeInterval(3_600)
        nav.applyNavigationImmediately(to: [.host("local"), detailA])
        controller.sync(
            detail: detailA,
            hostRoute: "local",
            requestToken: nav.detailPresentationRequestToken,
            navigation: nav
        ) {
            AnyView(Text("Detail A Unconfirmed"))
        }
        #expect(controller.window != nil)
        nav.storeStartDraft(
            .init(
                input: .init(text: "Pending start"), attachments: [:], importedIDs: [UUID()],
                roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                expiresAt: unconfirmedExpiry,
                pendingStart: .start(definitionID: defA, expectedRevision: 1, requestID: unconfirmedRequestID, authorizationExpiresAt: unconfirmedExpiry, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            ),
            for: draftKey
        )
        nav.activeStartDraft = .init(
            route: "local",
            hostID: hostID,
            definitionID: defA,
            hasUncommittedChanges: false,
            hasUnconfirmedStart: true
        )
        var unconfirmedCleanupCalls = 0
        nav.pendingStartDraftCleanup = { unconfirmedCleanupCalls += 1 }

        #expect(mainWindow.delegate?.windowShouldClose?(mainWindow) == false)
        await nav.confirmPendingUserNavigation()
        #expect(unconfirmedCleanupCalls == 0)
        #expect(nav.unconfirmedStartStore.draft(for: draftKey)?.pendingStartRequestID == unconfirmedRequestID)
        #expect(controller.window == nil)
        #expect(performedMainCloseCount == 2)
        #expect(spyDelegate.shouldCloseCalls == 2)

        // AC2: Frame clamping and clean Esc/requestClose persistence.
        let clamped = WorkflowDetailPanelController.clampedFrame(
            NSRect(x: -500, y: 5_000, width: 300, height: 2_000),
            visibleFrame: NSRect(x: 0, y: 0, width: 1_280, height: 800)
        )
        #expect(clamped.width == 540)
        #expect(clamped.height == 776)
        #expect(clamped.minX >= 12)
        #expect(clamped.maxY <= 788)

        nav.applyNavigationImmediately(to: [.host("local"), detailB])
        controller.sync(
            detail: detailB,
            hostRoute: "local",
            requestToken: nav.detailPresentationRequestToken,
            navigation: nav
        ) {
            AnyView(Text("Detail B"))
        }
        let panelB = try #require(controller.window)
        let customFrame = NSRect(x: -9_940, y: -9_920, width: 660, height: 520)
        panelB.setFrame(customFrame, display: false)
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: panelB))
        #expect(controller.lastSavedFrame == panelB.frame)

        // Esc closes a clean floating panel immediately and resets navigation back to Host root.
        panelB.cancelOperation(nil)
        #expect(controller.window == nil)
        #expect(!controller.state.isVisible)
        #expect(nav.path == [.host("local")])

        // Native windowWillClose forwards to original delegate and restores delegate cleanly.
        mainWindow.delegate?.windowWillClose?(Notification(name: NSWindow.willCloseNotification, object: mainWindow))
        #expect(spyDelegate.willCloseCalls == 1)
        #expect(mainWindow.delegate === spyDelegate)
    }

    @Test("AC4: Closing panel vs switching Host distinguishes Discard & Close from Discard & Switch")
    func closeDetailVsSwitchHostIntent() {
        let nav = AgentWorkflowNavigation()
        let hostID = UUID()
        let defA = UUID()
        nav.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
        nav.activeStartDraft = .init(
            route: "local",
            hostID: hostID,
            definitionID: defA,
            hasUncommittedChanges: true,
            hasUnconfirmedStart: false
        )

        nav.requestCloseDetail(hostRoute: "local")
        #expect(nav.pendingUserNavigation?.isCloseDetail == true)
        #expect(nav.pendingUserNavigation?.path == [.host("local")])

        nav.cancelPendingUserNavigation()

        nav.requestNavigation(to: [.host("remote-host")], source: .userSelection)
        #expect(nav.pendingUserNavigation?.isCloseDetail == false)
        #expect(nav.pendingUserNavigation?.path == [.host("remote-host")])
    }

    @Test("AC4 & Constraint #6: Jumping to local, remote, and detached Workflow Agents preserves Workflows sidebar tab and targets owning window")
    func workflowAgentJumpPreservesSidebarTabAcrossLocalRemoteAndDetached() throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.mainSidebarTab = .workflows

            // 1. Local Agent in main window (unattached -> opens panes window, sidebar stays on Workflows).
            let localPane = PaneState(
                paneId: "%10",
                sessionName: "room-a",
                tmuxWindowId: "@10",
                windowName: "codex"
            )
            var openedPanesCount = 0
            var openedDetached: [UUID] = []
            coordinator.routeToWorkflowAgentPane(
                host: "local",
                pane: localPane,
                openPanesWindow: { openedPanesCount += 1 },
                openDetachedWindow: { openedDetached.append($0) }
            )
            #expect(coordinator.mainSidebarTab == .workflows)
            #expect(coordinator.detachedWindows.sourcePaneRequest?.hostID == nil)
            #expect(coordinator.detachedWindows.sourcePaneRequest?.pane.paneId == "%10")
            #expect(openedPanesCount == 1)
            #expect(openedDetached.isEmpty)

            // 2. Remote Host Agent in main window -> keeps Workflows sidebar tab and preserves pairID.
            let remotePane = PaneState(
                paneId: "%20",
                sessionName: "remote-room",
                tmuxWindowId: "@20",
                windowName: "claude"
            )
            coordinator.routeToWorkflowAgentPane(
                host: "pair-remote-1",
                pane: remotePane,
                openPanesWindow: { openedPanesCount += 1 },
                openDetachedWindow: { openedDetached.append($0) }
            )
            #expect(coordinator.mainSidebarTab == .workflows)
            #expect(coordinator.detachedWindows.sourcePaneRequest?.hostID == "pair-remote-1")
            #expect(coordinator.detachedWindows.sourcePaneRequest?.pane.paneId == "%20")
            #expect(openedPanesCount == 2)
            #expect(openedDetached.isEmpty)

            // 3. Detached window Agent -> opens/focuses detached workspace and keeps Workflows sidebar tab.
            let detachedTarget = try #require(DetachedTerminalTarget(hostID: nil, windowID: "@30"))
            let detachedWorkspace = try #require(coordinator.detachedWindows.detach(
                WorkbenchTabDrag(workspaceID: nil, hostID: nil, sessionName: "room-b", tab: .window("@30")),
                anchor: detachedTarget,
                position: .zero,
                session: { _ in "room-b" }
            ))
            let detachedPane = PaneState(
                paneId: "%30",
                sessionName: "room-b",
                tmuxWindowId: "@30",
                windowName: "codex"
            )
            coordinator.routeToWorkflowAgentPane(
                host: "local",
                pane: detachedPane,
                openPanesWindow: { openedPanesCount += 1 },
                openDetachedWindow: { openedDetached.append($0) }
            )
            #expect(coordinator.mainSidebarTab == .workflows)
            #expect(coordinator.detachedWindows.sourcePaneRequest?.pane.paneId == "%30")
            #expect(openedPanesCount == 2)
            #expect(openedDetached == [detachedWorkspace.id])
        }
    }

    @Test("Finding #1: Closing floating panel preserves latest split terminal focus (A -> Panel -> B -> Panel -> Close) and normal A -> Panel -> Close")
    func closingFloatingPanelPreservesLatestSplitTerminalFocus() throws {
        _ = NSApplication.shared
        let mainWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_000, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        mainWindow.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 700))
        mainWindow.contentView = container
        defer { mainWindow.close() }

        let terminalA = InteractiveTerminalView(frame: NSRect(x: 0, y: 0, width: 500, height: 700))
        let terminalB = InteractiveTerminalView(frame: NSRect(x: 500, y: 0, width: 500, height: 700))
        var inputA: [TmuxKey] = []
        var inputB: [TmuxKey] = []
        terminalA.onInput = { inputA.append(contentsOf: $0) }
        terminalB.onInput = { inputB.append(contentsOf: $0) }
        container.addSubview(terminalA)
        container.addSubview(terminalB)

        let controller = WorkflowDetailPanelController()
        controller.attach(to: mainWindow)
        let nav = AgentWorkflowNavigation()
        let hostID = UUID()
        let detail = AgentWorkflowNavigation.Destination.configuration(route: "local", hostID: hostID, id: UUID())

        // 1. Focus terminal A, open floating panel, click back to terminal B, reactivate panel, then close panel.
        #expect(terminalA.focusTerminal())
        #expect(mainWindow.firstResponder === terminalA.terminalView)
        nav.applyNavigationImmediately(to: [.host("local"), detail])
        controller.sync(detail: detail, hostRoute: "local", requestToken: nav.detailPresentationRequestToken, navigation: nav) {
            AnyView(Text("Panel"))
        }
        let panel = try #require(controller.window)

        // User clicks terminal B in the main window while panel stays non-modally open.
        #expect(terminalB.focusTerminal())
        #expect(mainWindow.firstResponder === terminalB.terminalView)
        controller.updateKeyWindowState(keyWindow: mainWindow)

        // User activates the panel again, then closes it.
        controller.bringToFront()
        controller.updateKeyWindowState(keyWindow: panel)
        controller.requestClose()

        #expect(controller.window == nil)
        #expect(mainWindow.firstResponder === terminalB.terminalView)
        let ctrlT = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .control,
            timestamp: 0,
            windowNumber: mainWindow.windowNumber,
            context: nil,
            characters: "\u{14}",
            charactersIgnoringModifiers: "\u{14}",
            isARepeat: false,
            keyCode: 17
        ))
        #expect(!terminalA.ownsTerminalKeyEvent(ctrlT, activeKeyWindow: mainWindow))
        #expect(terminalB.ownsTerminalKeyEvent(ctrlT, activeKeyWindow: mainWindow))
        #expect(terminalB.interceptTerminalKeyDown(ctrlT))
        #expect(inputA.isEmpty)
        #expect(inputB == [.ctrl("t")])

        // 2. Preserved path: A -> open panel -> close panel directly restores focus to A.
        #expect(terminalA.focusTerminal())
        nav.applyNavigationImmediately(to: [.host("local"), detail])
        controller.sync(detail: detail, hostRoute: "local", requestToken: nav.detailPresentationRequestToken, navigation: nav) {
            AnyView(Text("Panel 2"))
        }
        #expect(controller.window != nil)
        controller.requestClose()
        #expect(controller.window == nil)
        #expect(mainWindow.firstResponder === terminalA.terminalView)
    }

    @Test("Finding #2, #2b, #3b & #5: Unpairing preserves dirty remote draft with Copy/Discard without wedging close, re-pair recovers unconfirmed requestID by hostID, main-window close beats queued notification, and clean close resets stale detail")
    func remoteHostUnpairAndCleanMainWindowCloseResetState() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        func findAX(_ identifier: String, in root: Any, attributeName: String = "accessibilityIdentifier") -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func search(_ node: Any) -> NSObject? {
                guard let object = node as? NSObject else { return nil }
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                let selector = NSSelectorFromString(attributeName)
                if
                    object.responds(to: selector),
                    let value = object.perform(selector)?.takeUnretainedValue() as? String,
                    value == identifier {
                    return object
                }
                let childrenSel = NSSelectorFromString("accessibilityChildren")
                if
                    object.responds(to: childrenSel),
                    let children = object.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                    for child in children {
                        if let hit = search(child) {
                            return hit
                        }
                    }
                }
                if let view = object as? NSView {
                    for subview in view.subviews {
                        if let hit = search(subview) {
                            return hit
                        }
                    }
                }
                return nil
            }
            return search(root)
        }

        func pressAX(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard node.responds(to: selector), let imp = node.method(for: selector) else { return false }
            return unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        func waitFor(_ description: String, timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline {
                    Issue.record("Timed out waiting for: \(description)")
                    return
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        let spyDelegate = SpyWindowDelegate()
        let mainWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_000, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        mainWindow.isReleasedWhenClosed = false
        mainWindow.delegate = spyDelegate
        mainWindow.orderBack(nil)
        defer { mainWindow.close() }

        let controller = WorkflowDetailPanelController()
        controller.attach(to: mainWindow)
        let nav = AgentWorkflowNavigation()
        let localHostID = UUID()
        let remoteHostID = UUID()
        let remoteDef = UUID()
        let localDef = UUID()
        let remoteDetail = AgentWorkflowNavigation.Destination.configuration(route: "remote-1", hostID: remoteHostID, id: remoteDef)
        let remoteKey = AgentWorkflowNavigation.StartDraftKey(route: "remote-1", hostID: remoteHostID, definitionID: remoteDef)
        let endpointsBox = SwitchableWorkflowEndpointsBox()
        let copiedStrings = LockIsolated<[String]>([])

        let localEndpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { _ in
            AgentWorkflowResponse(hostID: localHostID)
        }
        let remoteEndpoint = AgentWorkflowEndpoint(id: "remote-1", name: "Remote Mac", connected: { true }, supported: { true }) { _ in
            AgentWorkflowResponse(hostID: remoteHostID)
        }
        func currentEndpoints() -> [AgentWorkflowEndpoint] {
            endpointsBox.includeRemote ? [localEndpoint, remoteEndpoint] : [localEndpoint]
        }
        func makeDetailContent() -> AnyView {
            withDependencies {
                var clipboard = ClipboardClient()
                clipboard.getString = { copiedStrings.value.last }
                clipboard.setString = { value in copiedStrings.withValue { $0.append(value) } }
                $0[ClipboardClient.self] = clipboard
            } operation: {
                AnyView(
                    AgentWorkflowDetailPaneView(
                        endpoints: currentEndpoints,
                        openAgent: { _, _ in },
                        navigation: nav
                    )
                    .environment(\.scenePhase, .active)
                    .dependency(\.continuousClock, TestClock())
                )
            }
        }

        // 1. Finding #2 (dirty draft on remote unpair): unpairing preserves unsaved task text
        // in the still-mounted panel so user can copy it, close/switch alerts remain reachable
        // (never wedged), and explicit Discard & Close cleanly exits.
        nav.applyNavigationImmediately(to: [.host("remote-1"), remoteDetail])
        nav.activeStartDraft = .init(route: "remote-1", hostID: remoteHostID, definitionID: remoteDef, hasUncommittedChanges: true, hasUnconfirmedStart: false)
        nav.storeStartDraft(
            .init(
                input: .init(text: "Preserved remote draft"), attachments: [:], importedIDs: [],
                roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                expiresAt: Date().addingTimeInterval(3_600), pendingStart: nil
            ),
            for: remoteKey
        )
        controller.sync(detail: remoteDetail, hostRoute: "remote-1", requestToken: nav.detailPresentationRequestToken, navigation: nav, makeContent: makeDetailContent)
        let panel = try #require(controller.window)

        // Simulate remote Host unpair while user has an uncommitted draft.
        endpointsBox.includeRemote = false
        let availableAfterUnpair = Set(currentEndpoints().map(\.id))
        let fallbackRoute = AgentWorkflowRouteResolution.resolvedHostRoute(in: currentEndpoints(), navigation: nav)
        nav.reconcileRemovedHosts(availableRoutes: availableAfterUnpair, fallbackRoute: fallbackRoute)
        let preservedDetail = AgentWorkflowRouteResolution.resolvedSplitDetail(
            for: fallbackRoute,
            availableRoutes: availableAfterUnpair,
            navigation: nav
        )
        #expect(preservedDetail == remoteDetail)
        controller.sync(detail: preservedDetail, hostRoute: fallbackRoute, requestToken: nav.detailPresentationRequestToken, navigation: nav, makeContent: makeDetailContent)
        #expect(controller.window === panel)
        #expect(nav.localStartDraft(for: remoteKey)?.input.text == "Preserved remote draft")
        #expect(nav.activeStartDraft?.blocksNavigation == true)

        try await waitFor("Unavailable-Host preservation view rendered with Copy & Discard buttons") {
            findAX("workflow-unavailable-host-copy-task", in: panel) != nil
                && findAX("workflow-unavailable-host-discard", in: panel) != nil
        }
        let copyBtn = try #require(findAX("workflow-unavailable-host-copy-task", in: panel))
        _ = pressAX(copyBtn)
        try await waitFor("Copy task wrote preserved draft to clipboard") {
            copiedStrings.value == ["Preserved remote draft"]
        }

        // Attempting to close mainWindow while preserved prompts confirmation on the panel (never wedged).
        #expect(mainWindow.delegate?.windowShouldClose?(mainWindow) == false)
        #expect(nav.pendingUserNavigation?.isCloseDetail == true)
        nav.cancelPendingUserNavigation()

        // Explicit Discard & Close clears the dead remote draft and unblocks local navigation.
        let discardBtn = try #require(findAX("workflow-unavailable-host-discard", in: panel))
        _ = pressAX(discardBtn)
        try await waitFor("Explicit Discard & Close cleared preserved remote draft") {
            nav.activeStartDraft == nil
                && nav.localStartDraft(for: remoteKey) == nil
                && nav.path == [.host("local")]
        }
        controller.sync(
            detail: AgentWorkflowRouteResolution.resolvedSplitDetail(for: "local", availableRoutes: availableAfterUnpair, navigation: nav),
            hostRoute: "local",
            requestToken: nav.detailPresentationRequestToken,
            navigation: nav,
            makeContent: makeDetailContent
        )
        #expect(controller.window == nil)

        // Preserved normal path: unpairing a remote Host with NO dirty draft closes panel immediately.
        let remoteRun = AgentWorkflowNavigation.Destination.run(route: "remote-1", hostID: remoteHostID, id: UUID())
        nav.applyNavigationImmediately(to: [.host("remote-1"), remoteRun])
        controller.sync(detail: remoteRun, hostRoute: "remote-1", requestToken: nav.detailPresentationRequestToken, navigation: nav) {
            AnyView(Text("Clean Remote Run"))
        }
        #expect(controller.window != nil)
        nav.reconcileRemovedHosts(availableRoutes: ["local"], fallbackRoute: "local")
        controller.sync(
            detail: AgentWorkflowRouteResolution.resolvedSplitDetail(for: "local", availableRoutes: ["local"], navigation: nav),
            hostRoute: "local",
            requestToken: nav.detailPresentationRequestToken,
            navigation: nav
        ) {
            AnyView(Text("Local"))
        }
        #expect(controller.window == nil)
        #expect(nav.path == [.host("local")])

        // Local navigation works immediately.
        let localDetail = AgentWorkflowNavigation.Destination.configuration(route: "local", hostID: localHostID, id: localDef)
        nav.requestNavigation(to: [.host("local"), localDetail], source: .userSelection)
        #expect(nav.path == [.host("local"), localDetail])

        // 2. Finding #2b: Unconfirmed start survives unpair & re-pair under a new pairId by verified hostID,
        // while a different Host with the same definitionID remains completely isolated.
        let reqID = UUID()
        let expiry = Date().addingTimeInterval(3_600)
        nav.applyNavigationImmediately(to: [.host("remote-1"), remoteDetail])
        nav.storeStartDraft(
            .init(
                input: .init(text: "Remote unconfirmed"), attachments: [:], importedIDs: [UUID()],
                roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                expiresAt: expiry,
                pendingStart: .start(definitionID: remoteDef, expectedRevision: 1, requestID: reqID, authorizationExpiresAt: expiry, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            ),
            for: remoteKey
        )
        nav.activeStartDraft = .init(route: "remote-1", hostID: remoteHostID, definitionID: remoteDef, hasUncommittedChanges: false, hasUnconfirmedStart: true)
        nav.reconcileRemovedHosts(availableRoutes: ["local"], fallbackRoute: "local")
        await nav.discardPreservedRemovedHostDraft(fallbackRoute: "local")
        #expect(nav.activeStartDraft == nil)
        #expect(nav.path == [.host("local")])

        // Same Host re-paired under brand-new pairId ("remote-2") recovers original requestID X and blocks Y.
        let repairedKey = AgentWorkflowNavigation.StartDraftKey(route: "remote-2", hostID: remoteHostID, definitionID: remoteDef)
        #expect(nav.unconfirmedStartStore.draft(for: repairedKey)?.pendingStartRequestID == reqID)
        let conflictingDraft = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "New attempt Y"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: expiry,
            pendingStart: .start(definitionID: remoteDef, expectedRevision: 1, requestID: UUID(), authorizationExpiresAt: expiry, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        )
        if case let .conflict(existing) = nav.unconfirmedStartStore.claimStart(conflictingDraft, for: repairedKey) {
            #expect(existing.pendingStartRequestID == reqID)
        } else {
            Issue.record("Expected conflict against original unconfirmed requestID after Host re-pair under new pairId")
        }

        // Different Host (distinct hostID) with the same definitionID stays isolated and claims cleanly.
        let otherHostKey = AgentWorkflowNavigation.StartDraftKey(route: "remote-3", hostID: UUID(), definitionID: remoteDef)
        #expect(nav.unconfirmedStartStore.draft(for: otherHostKey) == nil)
        #expect(nav.unconfirmedStartStore.claimStart(conflictingDraft, for: otherHostKey) == .claimed)

        // 3. Finding #3b preserved path: notification arriving during main-window Discard & Close cleanup
        // never blocks or reopens the closing window.
        let closeWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_000, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        closeWindow.isReleasedWhenClosed = false
        let closeSpy = SpyWindowDelegate()
        closeWindow.delegate = closeSpy
        defer { closeWindow.close() }
        let closeController = WorkflowDetailPanelController()
        closeController.attach(to: closeWindow)
        let closeNav = AgentWorkflowNavigation()
        closeNav.applyNavigationImmediately(to: [.host("local"), localDetail])
        closeNav.activeStartDraft = .init(route: "local", hostID: localHostID, definitionID: localDef, hasUncommittedChanges: true, hasUnconfirmedStart: false)
        var cleanupContinuation: CheckedContinuation<Void, Never>?
        closeNav.pendingStartDraftCleanup = {
            await withCheckedContinuation { continuation in
                cleanupContinuation = continuation
            }
        }
        closeController.sync(detail: localDetail, hostRoute: "local", requestToken: closeNav.detailPresentationRequestToken, navigation: closeNav) {
            AnyView(Text("Closing Dirty"))
        }
        #expect(closeWindow.delegate?.windowShouldClose?(closeWindow) == false)
        #expect(closeNav.pendingUserNavigation?.isCloseDetail == true)
        let confirmTask = Task { await closeNav.confirmPendingUserNavigation() }
        try await waitFor("Main-window close cleanup in flight") {
            closeNav.isDiscardingActiveDraft && cleanupContinuation != nil
        }
        let queuedRunDuringClose = AgentWorkflowNavigation.Destination.run(route: "local", hostID: localHostID, id: UUID())
        closeNav.requestNavigation(to: [.host("local"), queuedRunDuringClose], source: .externalNotification)
        #expect(closeNav.queuedExternalNavigation?.path == [.host("local"), queuedRunDuringClose])
        cleanupContinuation?.resume()
        cleanupContinuation = nil
        await confirmTask.value
        #expect(closeController.window == nil)
        #expect(closeSpy.shouldCloseCalls == 1)
        #expect(closeSpy.willCloseCalls == 1)
        #expect(closeNav.queuedExternalNavigation == nil)
        #expect(closeNav.path == [.host("local")])

        // 4. Finding #5: Clean main-window close resets stale detail navigation and clean draft metadata,
        // so re-attaching a reopened main window does NOT auto-pop the old floating panel.
        nav.applyNavigationImmediately(to: [.host("local"), localDetail])
        nav.activeStartDraft = .init(route: "local", hostID: localHostID, definitionID: localDef, hasUncommittedChanges: false, hasUnconfirmedStart: false)
        nav.pendingStartDraftCleanup = { }
        controller.sync(detail: localDetail, hostRoute: "local", requestToken: nav.detailPresentationRequestToken, navigation: nav) {
            AnyView(Text("Clean Local Detail"))
        }
        #expect(controller.window != nil)
        #expect(mainWindow.delegate?.windowShouldClose?(mainWindow) == true)
        #expect(controller.window == nil)
        #expect(nav.path == [.host("local")])
        #expect(nav.activeStartDraft == nil)
        #expect(nav.pendingStartDraftCleanup == nil)

        let reopenedMainWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_000, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        reopenedMainWindow.isReleasedWhenClosed = false
        defer { reopenedMainWindow.close() }
        controller.attach(to: reopenedMainWindow)
        #expect(controller.window == nil)
    }

    @Test("Round 3 #2-1, #2-3 & #3b: Multi-window unpair copies owned task, repeated token-driven reconcile keeps main-window close & valid-Host sheets alive, and unavailable-Host view handles queued notifications")
    func round3MultiWindowUnpairReconcileIdempotenceAndNotificationBanner() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        func findAX(_ identifier: String, in root: Any, attributeName: String = "accessibilityIdentifier") -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func search(_ node: Any) -> NSObject? {
                guard let object = node as? NSObject else { return nil }
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                let selector = NSSelectorFromString(attributeName)
                if
                    object.responds(to: selector),
                    let value = object.perform(selector)?.takeUnretainedValue() as? String,
                    value == identifier {
                    return object
                }
                let childrenSel = NSSelectorFromString("accessibilityChildren")
                if
                    object.responds(to: childrenSel),
                    let children = object.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                    for child in children {
                        if let hit = search(child) {
                            return hit
                        }
                    }
                }
                if let view = object as? NSView {
                    for subview in view.subviews {
                        if let hit = search(subview) {
                            return hit
                        }
                    }
                }
                return nil
            }
            return search(root)
        }

        func pressAX(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard node.responds(to: selector), let imp = node.method(for: selector) else { return false }
            return unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        func waitFor(_ description: String, timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline {
                    Issue.record("Timed out waiting for: \(description)")
                    return
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        let sharedStore = AgentWorkflowUnconfirmedStartStore()
        let navA = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
        let navB = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
        let localHostID = UUID()
        let remoteHostID = UUID()
        let sharedDefID = UUID()
        let localRun1 = UUID()
        let localRun2 = UUID()
        let localRun3 = UUID()
        let remoteKey = AgentWorkflowNavigation.StartDraftKey(route: "remote-1", hostID: remoteHostID, definitionID: sharedDefID)
        let remoteDetail = AgentWorkflowNavigation.Destination.configuration(route: "remote-1", hostID: remoteHostID, id: sharedDefID)
        let requestX = UUID()
        let expiry = Date().addingTimeInterval(3_600)

        let localEndpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { _ in
            AgentWorkflowResponse(hostID: localHostID)
        }
        let remoteEndpoint = AgentWorkflowEndpoint(id: "remote-1", name: "Remote Mac", connected: { true }, supported: { true }) { _ in
            AgentWorkflowResponse(hostID: remoteHostID)
        }
        let endpointsBox = SwitchableWorkflowEndpointsBox()
        let copiedStrings = LockIsolated<[String]>([])

        func currentEndpoints() -> [AgentWorkflowEndpoint] {
            endpointsBox.includeRemote ? [localEndpoint, remoteEndpoint] : [localEndpoint]
        }

        func makeDetailContent(for navigation: AgentWorkflowNavigation) -> AnyView {
            withDependencies {
                var clipboard = ClipboardClient()
                clipboard.getString = { copiedStrings.value.last }
                clipboard.setString = { value in copiedStrings.withValue { $0.append(value) } }
                $0[ClipboardClient.self] = clipboard
            } operation: {
                AnyView(
                    AgentWorkflowDetailPaneView(
                        endpoints: currentEndpoints,
                        openAgent: { _, _ in },
                        navigation: navigation
                    )
                    .environment(\.scenePhase, .active)
                    .dependency(\.continuousClock, TestClock())
                )
            }
        }

        // Mirrors MainView.syncWorkflowDetailPanel(snapshot) driven by requestToken changes.
        func runMainViewSync(controller: WorkflowDetailPanelController, navigation: AgentWorkflowNavigation) {
            let available = currentEndpoints()
            let availableRoutes = Set(available.map(\.id))
            let fallbackRoute = AgentWorkflowRouteResolution.resolvedHostRoute(in: available, navigation: navigation)
            navigation.reconcileRemovedHosts(availableRoutes: availableRoutes, fallbackRoute: fallbackRoute)
            let resolvedDetail = AgentWorkflowRouteResolution.resolvedSplitDetail(
                for: fallbackRoute,
                availableRoutes: availableRoutes,
                navigation: navigation
            )
            controller.sync(
                detail: resolvedDetail,
                hostRoute: fallbackRoute,
                requestToken: navigation.detailPresentationRequestToken,
                navigation: navigation
            ) {
                makeDetailContent(for: navigation)
            }
        }

        // 1. Finding #2-1: Window A holds unconfirmed X ("Task X from Window A"), Window B holds
        // independent local draft ("Task B from Window B"). On remote unpair, Window B displays and
        // copies Task B (never X), and Window A owns Task X.
        navA.applyNavigationImmediately(to: [.host("remote-1"), remoteDetail])
        navA.storeStartDraft(
            .init(
                input: .init(text: "Task X from Window A"), attachments: [:], importedIDs: [],
                roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                expiresAt: expiry,
                pendingStart: .start(definitionID: sharedDefID, expectedRevision: 1, requestID: requestX, authorizationExpiresAt: expiry, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            ),
            for: remoteKey
        )
        navA.activeStartDraft = .init(route: "remote-1", hostID: remoteHostID, definitionID: sharedDefID, hasUncommittedChanges: false, hasUnconfirmedStart: true)

        navB.applyNavigationImmediately(to: [.host("remote-1"), remoteDetail])
        navB.storeStartDraft(
            .init(
                input: .init(text: "Task B from Window B"), attachments: [:], importedIDs: [],
                roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                expiresAt: expiry, pendingStart: nil
            ),
            for: remoteKey
        )
        navB.activeStartDraft = .init(route: "remote-1", hostID: remoteHostID, definitionID: sharedDefID, hasUncommittedChanges: true, hasUnconfirmedStart: false)

        let spyDelegate = SpyWindowDelegate()
        let mainWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_000, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        mainWindow.isReleasedWhenClosed = false
        mainWindow.delegate = spyDelegate
        mainWindow.orderBack(nil)
        defer { mainWindow.close() }

        let controllerB = WorkflowDetailPanelController()
        controllerB.attach(to: mainWindow)
        runMainViewSync(controller: controllerB, navigation: navB)
        let panelB = try #require(controllerB.window)

        // Unpair remote-1.
        endpointsBox.includeRemote = false
        navA.reconcileRemovedHosts(availableRoutes: ["local"], fallbackRoute: "local")
        runMainViewSync(controller: controllerB, navigation: navB)

        let draftA = try #require(navA.activeStartDraft)
        let draftB = try #require(navB.activeStartDraft)
        #expect(navA.draft(for: draftA)?.input.text == "Task X from Window A")
        #expect(navB.draft(for: draftB)?.input.text == "Task B from Window B")

        try await waitFor("Window B unavailable-Host view rendered with Copy task") {
            findAX("workflow-unavailable-host-copy-task", in: panelB) != nil
        }
        _ = try pressAX(#require(findAX("workflow-unavailable-host-copy-task", in: panelB)))
        try await waitFor("Window B copied its own local Task B rather than shared X") {
            copiedStrings.value == ["Task B from Window B"]
        }

        // 2. Finding #2-3 (Part B): Opening a New Workflow sheet on fallback valid Host "local"
        // while remote-1 draft is preserved must NOT be dismissed when an external notification
        // triggers detailPresentationRequestToken -> MainView sync -> reconcileRemovedHosts.
        let localSheetID = UUID()
        let deadRemoteSheetID = UUID()
        navB.registerInternalSheet(localSheetID, route: "local", blocksAutoDismiss: true)
        navB.registerInternalSheet(deadRemoteSheetID, route: "remote-1", blocksAutoDismiss: true)
        let localDismissBefore = navB.internalSheetDismissToken(for: "local")
        let remoteDismissBefore = navB.internalSheetDismissToken(for: "remote-1")
        let tokenBeforeNotif = navB.detailPresentationRequestToken

        let localRunDest1 = AgentWorkflowNavigation.Destination.run(route: "local", hostID: localHostID, id: localRun1)
        navB.requestNavigation(to: [.host("local"), localRunDest1], source: .externalNotification)
        #expect(navB.detailPresentationRequestToken > tokenBeforeNotif)
        runMainViewSync(controller: controllerB, navigation: navB)

        // Local sheet survived untouched; dead remote sheet was cleaned up.
        #expect(navB.activeInternalSheets[localSheetID] == true)
        #expect(navB.internalSheetDismissToken(for: "local") == localDismissBefore)
        #expect(navB.activeInternalSheets[deadRemoteSheetID] == nil)
        #expect(navB.internalSheetDismissToken(for: "remote-1") == remoteDismissBefore + 1)
        #expect(navB.queuedExternalNavigation?.path == [.host("local"), localRunDest1])
        navB.unregisterInternalSheet(localSheetID)

        // 3. Finding #3b: Unavailable-Host view shows queued notification banner for valid Host;
        // verify Stay, Discard & Open, and explicit Close paths.
        try await waitFor("Queued notification banner appeared on unavailable-Host view") {
            findAX("workflow-queued-notification-open", in: panelB) != nil
                && findAX("workflow-queued-notification-dismiss", in: panelB) != nil
        }
        // Path A: Stay dismisses banner and preserves draft.
        _ = try pressAX(#require(findAX("workflow-queued-notification-dismiss", in: panelB)))
        try await waitFor("Stay dismissed queued notification banner and kept preserved draft") {
            navB.queuedExternalNavigation == nil && navB.activeStartDraft?.route == "remote-1"
        }

        // 4. Finding #2-3 (Part A): Triggering main-window close increments detailPresentationRequestToken
        // and re-runs MainView sync + reconcileRemovedHosts. Close confirmation MUST stay intact!
        let tokenBeforeClose = navB.detailPresentationRequestToken
        #expect(mainWindow.delegate?.windowShouldClose?(mainWindow) == false)
        #expect(navB.detailPresentationRequestToken > tokenBeforeClose)
        runMainViewSync(controller: controllerB, navigation: navB)
        #expect(navB.pendingUserNavigation?.isCloseDetail == true)
        try await waitFor("Discard & Close alert survived token-driven reconcileRemovedHosts") {
            panelB.sheets.contains { findAX("Discard & Close", in: $0, attributeName: "accessibilityLabel") != nil }
        }
        // Cancel via Keep Editing so we can also test sidebar local action + banner Open + real Close.
        let keepBtn = try #require(panelB.sheets.compactMap { findAX("Keep Editing", in: $0, attributeName: "accessibilityLabel") }.first)
        _ = pressAX(keepBtn)
        try await waitFor("Keep Editing dismissed close alert") {
            panelB.sheets.isEmpty && navB.pendingUserNavigation == nil
        }

        // Sidebar requestProtectedAction targeting valid "local" Host also survives repeated reconcile,
        // whereas one targeting removed "remote-1" is cleared cleanly.
        var localActionRan = false
        navB.requestProtectedAction(targetRoute: "local") { localActionRan = true }
        runMainViewSync(controller: controllerB, navigation: navB)
        #expect(navB.pendingUserNavigation != nil)
        navB.cancelPendingUserNavigation()
        #expect(!localActionRan)

        navB.requestProtectedAction(targetRoute: "remote-1") { Issue.record("Removed Host action must not run") }
        runMainViewSync(controller: controllerB, navigation: navB)
        #expect(navB.pendingUserNavigation == nil)

        // Path B of #3b: Clicking Discard & Open on banner discards local Task B (keeping Window A's X!)
        // and navigates directly to the notified local Run 2.
        let localRunDest2 = AgentWorkflowNavigation.Destination.run(route: "local", hostID: localHostID, id: localRun2)
        navB.requestNavigation(to: [.host("local"), localRunDest2], source: .externalNotification)
        runMainViewSync(controller: controllerB, navigation: navB)
        try await waitFor("Second queued notification banner appeared on unavailable-Host view") {
            findAX("workflow-queued-notification-open", in: panelB) != nil
        }
        _ = try pressAX(#require(findAX("workflow-queued-notification-open", in: panelB)))
        try await waitFor("Discard & Open navigated to local Run 2 and deleted local Task B while preserving X") {
            navB.activeStartDraft == nil
                && navB.localStartDraft(for: remoteKey) == nil
                && navB.path == [.host("local"), localRunDest2]
                && navB.queuedExternalNavigation == nil
                && sharedStore.draft(for: remoteKey)?.pendingStartRequestID == requestX
        }

        // Path C of #3b + full main-window close on preserved unconfirmed Window A:
        // First test explicit Close button on Window A while a notification is queued -> closes cleanly
        // to fallback local without hijacking to Run 3, while retaining X in unconfirmedStartStore.
        let winA = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_000, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        winA.isReleasedWhenClosed = false
        let spyA = SpyWindowDelegate()
        winA.delegate = spyA
        winA.orderBack(nil)
        defer { winA.close() }
        let controllerA = WorkflowDetailPanelController()
        controllerA.attach(to: winA)
        runMainViewSync(controller: controllerA, navigation: navA)
        let panelA = try #require(controllerA.window)

        let localRunDest3 = AgentWorkflowNavigation.Destination.run(route: "local", hostID: localHostID, id: localRun3)
        navA.requestNavigation(to: [.host("local"), localRunDest3], source: .externalNotification)
        runMainViewSync(controller: controllerA, navigation: navA)
        try await waitFor("Window A shows Leave & Open banner and Close button") {
            findAX("workflow-queued-notification-open", in: panelA) != nil
                && findAX("workflow-unavailable-host-discard", in: panelA) != nil
        }
        // Trigger real main-window close -> token-driven reconcile -> confirm Leave Anyway closes winA!
        #expect(winA.delegate?.windowShouldClose?(winA) == false)
        runMainViewSync(controller: controllerA, navigation: navA)
        try await waitFor("Window A main-window Leave Anyway alert survived repeated reconcile") {
            panelA.sheets.contains { findAX("Leave Anyway", in: $0, attributeName: "accessibilityLabel") != nil }
        }
        let leaveAnywayBtn = try #require(panelA.sheets.compactMap { findAX("Leave Anyway", in: $0, attributeName: "accessibilityLabel") }.first)
        _ = pressAX(leaveAnywayBtn)
        try await waitFor("Confirming Leave Anyway closed winA once, cleared queued notification, and kept X") {
            controllerA.window == nil
                && spyA.shouldCloseCalls == 1
                && spyA.willCloseCalls == 1
                && navA.activeStartDraft == nil
                && navA.queuedExternalNavigation == nil
                && navA.path == [.host("local")]
                && sharedStore.draft(for: remoteKey)?.pendingStartRequestID == requestX
        }

        // Also verify direct Close button on unavailable-Host view with queued notification closes cleanly.
        navA.applyNavigationImmediately(to: [.host("remote-1"), remoteDetail])
        navA.activeStartDraft = .init(route: "remote-1", hostID: remoteHostID, definitionID: sharedDefID, hasUncommittedChanges: false, hasUnconfirmedStart: true)
        navA.reconcileRemovedHosts(availableRoutes: ["local"], fallbackRoute: "local")
        navA.requestNavigation(to: [.host("local"), localRunDest3], source: .externalNotification)
        await navA.discardPreservedRemovedHostDraft(fallbackRoute: "local")
        #expect(navA.activeStartDraft == nil)
        #expect(navA.queuedExternalNavigation == nil)
        #expect(navA.path == [.host("local")])
        #expect(sharedStore.draft(for: remoteKey)?.pendingStartRequestID == requestX)
    }

    @Test("Round 4 #2-2a: Single-Agent toolbar popover Start sheet preserves edited draft on remote unpair (including teardown-first and concurrent main draft), while clean/dismissed popovers stay clean")
    func round4SingleAgentPopoverUnpairRecovery() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        func findAX(_ identifier: String, in root: Any, attributeName: String = "accessibilityIdentifier") -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func search(_ node: Any) -> NSObject? {
                guard let object = node as? NSObject else { return nil }
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                let selector = NSSelectorFromString(attributeName)
                if
                    object.responds(to: selector),
                    let value = object.perform(selector)?.takeUnretainedValue() as? String,
                    value == identifier {
                    return object
                }
                let childrenSel = NSSelectorFromString("accessibilityChildren")
                if
                    object.responds(to: childrenSel),
                    let children = object.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                    for child in children {
                        if let hit = search(child) {
                            return hit
                        }
                    }
                }
                if let view = object as? NSView {
                    for subview in view.subviews {
                        if let hit = search(subview) {
                            return hit
                        }
                    }
                }
                return nil
            }
            return search(root)
        }

        func pressAX(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard node.responds(to: selector), let imp = node.method(for: selector) else { return false }
            return unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        func findTextView(_ view: NSView) -> NSTextView? {
            (view as? NSTextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
        }

        func waitFor(_ description: String, timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline {
                    Issue.record("Timed out waiting for: \(description)")
                    return
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        let coordinator = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            AppCoordinator()
        }

        let localHostID = UUID()
        let remoteHostID = UUID()
        let devRole = UUID()
        let entryNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
        let remoteAgent = AgentWorkflowInstance(
            hostID: remoteHostID,
            pluginID: "codex",
            processID: 901,
            processRuntimeID: "rt-901",
            workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%901",
            conversationID: UUID().uuidString,
            displayName: "remote-room · codex",
            workingDirectory: "/Users/dev/ctrlx",
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        var remoteDef = AgentWorkflowDefinition(
            name: "Popover Remote Workflow",
            hostID: remoteHostID,
            nodes: [entryNode],
            edges: [],
            entryNodeID: entryNode.id
        )
        remoteDef.participants = [.init(agentInstanceID: devRole, name: "Developer")]
        remoteDef.usesRoles = true
        remoteDef.bind(remoteAgent.target, to: devRole)

        let remotePair = PairedHost(
            id: "remote-1",
            hostName: "Remote Mac",
            username: "dev",
            partnerPublicKey: "AAAA",
            partnerPublicKeyId: "key-1"
        )
        let localEndpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { _ in
            AgentWorkflowResponse(hostID: localHostID)
        }
        let remoteEndpoint = AgentWorkflowEndpoint(id: "remote-1", name: "Remote Mac", connected: { true }, supported: { true }) { request in
            var response = AgentWorkflowResponse(hostID: remoteHostID)
            switch request.operation {
            case .definition,
                 .runDefinition:
                response.definition = remoteDef
            case .definitions:
                response.definitions = .init(items: [.init(remoteDef, includingAgents: true)], nextOffset: nil)
            case .catalog:
                response.instances = .init(items: [remoteAgent], nextOffset: nil)
            case .runs:
                response.runs = .init(items: [], nextOffset: nil)
            case .launchCatalog:
                response.launchCatalog = .init(engines: [], sessions: [])
            default:
                break
            }
            return response
        }

        let copiedStrings = LockIsolated<[String]>([])
        func currentEndpoints() -> [AgentWorkflowEndpoint] {
            if coordinator.settings.pairedHosts.contains(where: { $0.id == "remote-1" }) {
                return [localEndpoint, remoteEndpoint]
            }
            return [localEndpoint]
        }
        func makeMainDetailContent() -> AnyView {
            withDependencies {
                var clipboard = ClipboardClient()
                clipboard.setString = { value in copiedStrings.withValue { $0.append(value) } }
                $0[ClipboardClient.self] = clipboard
            } operation: {
                AnyView(
                    AgentWorkflowDetailPaneView(
                        endpoints: currentEndpoints,
                        openAgent: { _, _ in },
                        navigation: coordinator.workflowNavigation
                    )
                    .environment(\.scenePhase, .active)
                    .dependency(\.continuousClock, TestClock())
                )
            }
        }

        // Opens the real single-Agent popover stack (AgentWorkflowsView stackBody -> AgentWorkflowAgentListView
        // -> Start sheet), returning the hosting window and the presented Start sheet window.
        func openRealAgentPopoverStartSheet(
            navigation popoverNav: AgentWorkflowNavigation
        ) async throws -> (popoverWin: NSWindow, sheetWin: NSWindow) {
            popoverNav.open(for: remoteAgent.workspacePane, route: "remote-1")
            let popoverWin = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 600),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            popoverWin.isReleasedWhenClosed = false
            popoverWin.contentView = NSHostingView(rootView: AgentWorkflowsView(
                endpoints: currentEndpoints,
                openAgent: { _, _ in },
                close: { },
                navigation: popoverNav,
                usesSplitView: false
            ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            popoverWin.orderBack(nil)

            let startBtnID = "workflow-agent-start-\(remoteDef.id)"
            try await waitFor("Single-Agent popover AgentWorkflowAgentListView loaded Start button") {
                findAX(startBtnID, in: popoverWin) != nil
            }
            _ = try pressAX(#require(findAX(startBtnID, in: popoverWin)))
            try await waitFor("Single-Agent popover presented real Start sheet with text editor") {
                popoverWin.sheets.contains { sheet in
                    findAX("workflow-start-confirm", in: sheet) != nil
                        && sheet.contentView.flatMap { findTextView($0) } != nil
                }
            }
            let sheetWin = try #require(popoverWin.sheets.first { sheet in
                findAX("workflow-start-confirm", in: sheet) != nil
            })
            return (popoverWin, sheetWin)
        }

        let mainWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_000, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        mainWindow.isReleasedWhenClosed = false
        mainWindow.orderBack(nil)
        defer { mainWindow.close() }
        let controller = WorkflowDetailPanelController()
        controller.attach(to: mainWindow)

        func syncMainPanel() {
            let available = currentEndpoints()
            let availableRoutes = Set(available.map(\.id))
            let fallbackRoute = AgentWorkflowRouteResolution.resolvedHostRoute(in: available, navigation: coordinator.workflowNavigation)
            coordinator.reconcileRemovedWorkflowHosts(availableRoutes: availableRoutes, fallbackRoute: fallbackRoute)
            let detail = AgentWorkflowRouteResolution.resolvedSplitDetail(
                for: fallbackRoute,
                availableRoutes: availableRoutes,
                navigation: coordinator.workflowNavigation
            )
            controller.sync(
                detail: detail,
                hostRoute: fallbackRoute,
                requestToken: coordinator.workflowNavigation.detailPresentationRequestToken,
                navigation: coordinator.workflowNavigation,
                makeContent: makeMainDetailContent
            )
        }

        // 1. Single-Agent popover -> AgentWorkflowAgentListView -> Start sheet edited -> remote Host unpairs
        // via handleRemoteHostUnpaired -> draft hands off to coordinator.workflowNavigation, opens floating
        // preservation panel, copies & discards cleanly.
        coordinator.settings.addHostPairing(remotePair)
        let popoverNav1 = coordinator.makeAuxiliaryWorkflowNavigation()
        let (popoverWin1, sheetWin1) = try await openRealAgentPopoverStartSheet(navigation: popoverNav1)
        defer { popoverWin1.close() }

        let tv1 = try #require(sheetWin1.contentView.flatMap { findTextView($0) })
        tv1.string = "Unsaved task from single-Agent popover"
        tv1.didChangeText()
        try await waitFor("Popover Start sheet registered live draft snapshot") {
            popoverNav1.activeSheetStartDrafts.values.contains { $0.stored?.input.text == "Unsaved task from single-Agent popover" }
        }

        // Remote unpair hands off before button/popover teardown.
        coordinator.handleRemoteHostUnpaired("remote-1")
        popoverWin1.contentView = nil
        coordinator.unregisterAuxiliaryWorkflowNavigation(popoverNav1)
        syncMainPanel()

        let handedOffDraft = try #require(coordinator.workflowNavigation.activeStartDraft)
        #expect(handedOffDraft.route == "remote-1")
        #expect(coordinator.workflowNavigation.draft(for: handedOffDraft)?.input.text == "Unsaved task from single-Agent popover")
        let panel = try #require(controller.window)
        try await waitFor("Floating preservation panel rendered popover draft Copy & Discard") {
            findAX("workflow-unavailable-host-copy-task", in: panel) != nil
                && findAX("workflow-unavailable-host-discard", in: panel) != nil
        }
        _ = try pressAX(#require(findAX("workflow-unavailable-host-copy-task", in: panel)))
        try await waitFor("Copied single-Agent popover draft to clipboard") {
            copiedStrings.value == ["Unsaved task from single-Agent popover"]
        }
        _ = try pressAX(#require(findAX("workflow-unavailable-host-discard", in: panel)))
        try await waitFor("Explicit Discard & Close cleared handed-off popover draft") {
            coordinator.workflowNavigation.activeStartDraft == nil
                && coordinator.workflowNavigation.path == [.host("local")]
        }
        syncMainPanel()
        #expect(controller.window == nil)

        // 2. Teardown-first order (removeHostPairing + StartView.onDisappear fires BEFORE reconcile)
        // PLUS concurrent blocking draft already open in coordinator.workflowNavigation -> queues without overwriting
        // and surfaces immediately once the first draft is discarded.
        coordinator.settings.addHostPairing(remotePair)
        let localDefID = UUID()
        let localDetail = AgentWorkflowNavigation.Destination.configuration(route: "local", hostID: localHostID, id: localDefID)
        coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("local"), localDetail])
        coordinator.workflowNavigation.activeStartDraft = .init(
            route: "local",
            hostID: localHostID,
            definitionID: localDefID,
            hasUncommittedChanges: true,
            hasUnconfirmedStart: false
        )

        let popoverNav2 = coordinator.makeAuxiliaryWorkflowNavigation()
        let (popoverWin2, sheetWin2) = try await openRealAgentPopoverStartSheet(navigation: popoverNav2)
        defer { popoverWin2.close() }

        let tv2 = try #require(sheetWin2.contentView.flatMap { findTextView($0) })
        tv2.string = "Queued popover draft behind local draft"
        tv2.didChangeText()
        try await waitFor("Second popover Start sheet registered draft") {
            popoverNav2.activeSheetStartDrafts.values.contains { $0.stored?.input.text == "Queued popover draft behind local draft" }
        }

        // Remove pairing and tear down popover/sheet BEFORE running coordinator.reconcileRemovedWorkflowHosts.
        coordinator.settings.removeHostPairing(id: "remote-1")
        popoverWin2.contentView = nil
        try await Task.sleep(for: .milliseconds(50))
        // Because isRouteAvailable("remote-1") is false, onDisappear preserved activeSheetStartDrafts for handoff!
        #expect(!popoverNav2.activeSheetStartDrafts.isEmpty)

        syncMainPanel()
        coordinator.unregisterAuxiliaryWorkflowNavigation(popoverNav2)
        // Active local draft stayed intact; remote popover draft queued safely.
        #expect(coordinator.workflowNavigation.activeStartDraft?.route == "local")
        #expect(coordinator.workflowNavigation.queuedRemovedHostDrafts.count == 1)

        // Closing/discarding the local draft automatically promotes the queued popover draft.
        coordinator.workflowNavigation.requestCloseDetail(hostRoute: "local")
        await coordinator.workflowNavigation.confirmPendingUserNavigation()
        let promotedQueued = try #require(coordinator.workflowNavigation.activeStartDraft)
        #expect(promotedQueued.route == "remote-1")
        #expect(coordinator.workflowNavigation.draft(for: promotedQueued)?.input.text == "Queued popover draft behind local draft")
        #expect(coordinator.workflowNavigation.queuedRemovedHostDrafts.isEmpty)
        await coordinator.workflowNavigation.discardPreservedRemovedHostDraft(fallbackRoute: "local")
        syncMainPanel()
        #expect(controller.window == nil)

        // 3. Preserved normal paths:
        // (a) Clean popover Start sheet on unpair produces NO preservation draft.
        coordinator.settings.addHostPairing(remotePair)
        let popoverClean = coordinator.makeAuxiliaryWorkflowNavigation()
        let (cleanWin, _) = try await openRealAgentPopoverStartSheet(navigation: popoverClean)
        defer { cleanWin.close() }
        coordinator.handleRemoteHostUnpaired("remote-1")
        cleanWin.contentView = nil
        coordinator.unregisterAuxiliaryWorkflowNavigation(popoverClean)
        #expect(coordinator.workflowNavigation.activeStartDraft == nil)
        #expect(coordinator.workflowNavigation.queuedRemovedHostDrafts.isEmpty)

        // (b) Edited popover sheet dismissed normally while Host IS still paired clears its draft
        // and does NOT resurrect on a later unpair.
        coordinator.settings.addHostPairing(remotePair)
        let popoverDismissed = coordinator.makeAuxiliaryWorkflowNavigation()
        let (dismissedWin, dismissedSheet) = try await openRealAgentPopoverStartSheet(navigation: popoverDismissed)
        defer { dismissedWin.close() }
        let tvDismiss = try #require(dismissedSheet.contentView.flatMap { findTextView($0) })
        tvDismiss.string = "Dismissed while still paired"
        tvDismiss.didChangeText()
        try await waitFor("Draft registered before normal dismiss") {
            !popoverDismissed.activeSheetStartDrafts.isEmpty
        }
        // Close via the sheet's Close button while remote-1 is still paired -> clears sheet draft cleanly.
        _ = try pressAX(#require(findAX("workflow-start-close", in: dismissedSheet)))
        try await waitFor("Normal Close while paired cleared activeSheetStartDrafts") {
            popoverDismissed.activeSheetStartDrafts.isEmpty
        }
        dismissedWin.contentView = nil
        coordinator.handleRemoteHostUnpaired("remote-1")
        coordinator.unregisterAuxiliaryWorkflowNavigation(popoverDismissed)
        #expect(coordinator.workflowNavigation.activeStartDraft == nil)
    }

    @Test("Round 5 #2-2a/#2-3 & #3b: Remote popover handoff preserves open local Editor/Run-again sheets and confirmed notification Run C while keeping queued draft B reviewable")
    func round5RemoteHandoffRespectsBlockingLocalSheetsAndConfirmedNotificationTarget() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        func findAX(_ identifier: String, in root: Any, attributeName: String = "accessibilityIdentifier") -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func search(_ node: Any) -> NSObject? {
                guard let object = node as? NSObject else { return nil }
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                let selector = NSSelectorFromString(attributeName)
                if
                    object.responds(to: selector),
                    let value = object.perform(selector)?.takeUnretainedValue() as? String,
                    value == identifier {
                    return object
                }
                let childrenSel = NSSelectorFromString("accessibilityChildren")
                if
                    object.responds(to: childrenSel),
                    let children = object.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                    for child in children {
                        if let hit = search(child) {
                            return hit
                        }
                    }
                }
                if let view = object as? NSView {
                    for subview in view.subviews {
                        if let hit = search(subview) {
                            return hit
                        }
                    }
                }
                return nil
            }
            return search(root)
        }

        func pressAX(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard node.responds(to: selector), let imp = node.method(for: selector) else { return false }
            return unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        func findTextView(_ view: NSView) -> NSTextView? {
            (view as? NSTextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
        }

        func waitFor(_ description: String, timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline {
                    Issue.record("Timed out waiting for: \(description)")
                    return
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        let coordinator = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            AppCoordinator()
        }

        let localHostID = UUID()
        let remoteHostID = UUID()
        let devRole = UUID()
        let localNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
        let localAgent = AgentWorkflowInstance(
            hostID: localHostID,
            pluginID: "codex",
            processID: 951,
            processRuntimeID: "rt-951",
            workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%951",
            conversationID: UUID().uuidString,
            displayName: "local-room · codex",
            workingDirectory: "/Users/dev/ctrlx",
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        var localDef = AgentWorkflowDefinition(
            name: "Local Workflow",
            hostID: localHostID,
            nodes: [localNode],
            edges: [],
            entryNodeID: localNode.id
        )
        localDef.participants = [.init(agentInstanceID: devRole, name: "Developer")]
        localDef.usesRoles = true
        localDef.bind(localAgent.target, to: devRole)

        let localRunC = AgentWorkflowRun(
            id: UUID(),
            definition: localDef,
            instances: [localAgent],
            createdAt: Date(timeIntervalSince1970: 2_000),
            authorizationExpiresAt: Date(timeIntervalSince1970: 5_600)
        )

        let remoteDefID = UUID()
        let remotePair = PairedHost(
            id: "remote-1",
            hostName: "Remote Mac",
            username: "dev",
            partnerPublicKey: "AAAA",
            partnerPublicKeyId: "key-1"
        )
        let localEndpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
            var response = AgentWorkflowResponse(hostID: localHostID)
            switch request.operation {
            case .definition:
                response.definition = localDef
            case .definitions:
                response.definitions = .init(items: [.init(localDef, includingAgents: true)], nextOffset: nil)
            case .catalog:
                response.instances = .init(items: [localAgent], nextOffset: nil)
            case .runs:
                response.runs = .init(items: [AgentWorkflowRunSummary(localRunC)], nextOffset: nil)
            case .run:
                response.run = AgentWorkflowRunState(localRunC, currentInstances: [localAgent])
            case .invocations:
                response.invocations = .init(items: [], nextOffset: nil)
            case .launchCatalog:
                response.launchCatalog = .init(engines: [], sessions: [])
            default:
                break
            }
            return response
        }
        let remoteEndpoint = AgentWorkflowEndpoint(id: "remote-1", name: "Remote Mac", connected: { true }, supported: { true }) { _ in
            AgentWorkflowResponse(hostID: remoteHostID)
        }

        let copiedStrings = LockIsolated<[String]>([])
        func currentEndpoints() -> [AgentWorkflowEndpoint] {
            if coordinator.settings.pairedHosts.contains(where: { $0.id == "remote-1" }) {
                return [localEndpoint, remoteEndpoint]
            }
            return [localEndpoint]
        }
        func makeMainDetailContent() -> AnyView {
            withDependencies {
                var clipboard = ClipboardClient()
                clipboard.setString = { value in copiedStrings.withValue { $0.append(value) } }
                $0[ClipboardClient.self] = clipboard
            } operation: {
                AnyView(
                    AgentWorkflowDetailPaneView(
                        endpoints: currentEndpoints,
                        openAgent: { _, _ in },
                        navigation: coordinator.workflowNavigation
                    )
                    .environment(\.scenePhase, .active)
                    .dependency(\.continuousClock, TestClock())
                )
            }
        }

        let mainWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_000, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        mainWindow.isReleasedWhenClosed = false
        mainWindow.orderBack(nil)
        defer { mainWindow.close() }
        let controller = WorkflowDetailPanelController()
        controller.attach(to: mainWindow)

        func syncMainPanel() {
            let available = currentEndpoints()
            let availableRoutes = Set(available.map(\.id))
            let fallbackRoute = AgentWorkflowRouteResolution.resolvedHostRoute(in: available, navigation: coordinator.workflowNavigation)
            coordinator.reconcileRemovedWorkflowHosts(availableRoutes: availableRoutes, fallbackRoute: fallbackRoute)
            let detail = AgentWorkflowRouteResolution.resolvedSplitDetail(
                for: fallbackRoute,
                availableRoutes: availableRoutes,
                navigation: coordinator.workflowNavigation
            )
            controller.sync(
                detail: detail,
                hostRoute: fallbackRoute,
                requestToken: coordinator.workflowNavigation.detailPresentationRequestToken,
                navigation: coordinator.workflowNavigation,
                makeContent: makeMainDetailContent
            )
        }

        // 1. Finding #2-2a / #2-3: Real local Editor modal sheet stays alive & unharmed when
        // a remote single-Agent popover unpairs and hands off its dirty draft.
        coordinator.settings.addHostPairing(remotePair)
        let localConfigDest = AgentWorkflowNavigation.Destination.configuration(route: "local", hostID: localHostID, id: localDef.id)
        coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("local"), localConfigDest])
        syncMainPanel()
        let panel = try #require(controller.window)

        try await waitFor("Local Quick Start loaded with enabled Edit button") {
            coordinator.workflowNavigation.activeStartDraft != nil
                && findAX("workflow-edit-configuration", in: panel) != nil
        }
        _ = try pressAX(#require(findAX("workflow-edit-configuration", in: panel)))
        try await waitFor("Real local AgentWorkflowEditor modal sheet presented and registered") {
            !panel.sheets.isEmpty && coordinator.workflowNavigation.hasBlockingInternalSheet
        }

        // Remote popover has dirty draft -> unpairs while local Editor sheet is open!
        let auxNav1 = coordinator.makeAuxiliaryWorkflowNavigation()
        let auxSheet1 = UUID()
        auxNav1.registerInternalSheet(auxSheet1, route: "remote-1", blocksAutoDismiss: true)
        auxNav1.registerSheetStartDraft(
            auxSheet1,
            draft: .init(route: "remote-1", hostID: remoteHostID, definitionID: remoteDefID, hasUncommittedChanges: true, hasUnconfirmedStart: false, ownerID: auxSheet1),
            stored: .init(
                input: .init(text: "Remote draft during local Editor"), attachments: [:], importedIDs: [],
                roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                expiresAt: Date().addingTimeInterval(3_600), pendingStart: nil
            )
        )
        coordinator.handleRemoteHostUnpaired("remote-1")
        syncMainPanel()
        coordinator.unregisterAuxiliaryWorkflowNavigation(auxNav1)

        // Local Editor modal sheet MUST remain presented and path MUST stay on localConfigDest!
        #expect(!panel.sheets.isEmpty)
        #expect(coordinator.workflowNavigation.hasBlockingInternalSheet)
        #expect(coordinator.workflowNavigation.path == [.host("local"), localConfigDest])
        #expect(coordinator.workflowNavigation.queuedRemovedHostDrafts.count == 1)
        #expect(coordinator.workflowNavigation.queuedRemovedHostDrafts.first?.stored?.input.text == "Remote draft during local Editor")

        // Close local Editor sheet -> Review draft banner appears -> clicking Review draft opens the preserved draft!
        let editorSheet = try #require(panel.sheets.first)
        if let cancelBtn = findAX("Cancel", in: editorSheet, attributeName: "accessibilityLabel") {
            _ = pressAX(cancelBtn)
        } else {
            panel.endSheet(editorSheet)
        }
        try await waitFor("Closing local Editor revealed Review draft banner without hijacking local config") {
            panel.sheets.isEmpty
                && !coordinator.workflowNavigation.hasBlockingInternalSheet
                && coordinator.workflowNavigation.path == [.host("local"), localConfigDest]
                && findAX("workflow-queued-removed-host-draft-review", in: panel) != nil
        }
        _ = try pressAX(#require(findAX("workflow-queued-removed-host-draft-review", in: panel)))
        try await waitFor("Clicking Review draft presented the queued remote draft for Copy & Discard") {
            coordinator.workflowNavigation.activeStartDraft?.route == "remote-1"
                && findAX("workflow-unavailable-host-copy-task", in: panel) != nil
        }
        _ = try pressAX(#require(findAX("workflow-unavailable-host-copy-task", in: panel)))
        try await waitFor("Copied queued remote draft after closing local Editor") {
            copiedStrings.value == ["Remote draft during local Editor"]
        }
        _ = try pressAX(#require(findAX("workflow-unavailable-host-discard", in: panel)))
        try await waitFor("Discarded reviewed remote draft cleanly") {
            coordinator.workflowNavigation.activeStartDraft == nil
                && coordinator.workflowNavigation.queuedRemovedHostDrafts.isEmpty
                && coordinator.workflowNavigation.path == [.host("local")]
        }
        syncMainPanel()
        #expect(controller.window == nil)

        // 2. Finding #2-2a / #3b: Local draft A editing + queued remote draft B + external notification for Run C
        // -> user confirms Discard & Open -> stays on Run C across repeated token-driven syncMainPanel()
        // -> closing the panel later automatically surfaces B so nothing is lost!
        coordinator.settings.addHostPairing(remotePair)
        coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("local"), localConfigDest])
        syncMainPanel()
        let panel2 = try #require(controller.window)
        try await waitFor("Local Quick Start loaded for #3b test") {
            findAX("workflow-start-confirm", in: panel2) != nil
                && panel2.contentView.flatMap { findTextView($0) } != nil
        }
        let localTV = try #require(panel2.contentView.flatMap { findTextView($0) })
        localTV.string = "Local draft A"
        localTV.didChangeText()
        try await waitFor("Local draft A registered as dirty") {
            coordinator.workflowNavigation.activeStartDraft?.hasUncommittedChanges == true
        }

        // Queue remote popover draft B while local draft A is active.
        let auxNav2 = coordinator.makeAuxiliaryWorkflowNavigation()
        let auxSheet2 = UUID()
        auxNav2.registerInternalSheet(auxSheet2, route: "remote-1", blocksAutoDismiss: true)
        auxNav2.registerSheetStartDraft(
            auxSheet2,
            draft: .init(route: "remote-1", hostID: remoteHostID, definitionID: remoteDefID, hasUncommittedChanges: true, hasUnconfirmedStart: false, ownerID: auxSheet2),
            stored: .init(
                input: .init(text: "Queued remote draft B"), attachments: [:], importedIDs: [],
                roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                expiresAt: Date().addingTimeInterval(3_600), pendingStart: nil
            )
        )
        coordinator.handleRemoteHostUnpaired("remote-1")
        syncMainPanel()
        coordinator.unregisterAuxiliaryWorkflowNavigation(auxNav2)
        #expect(coordinator.workflowNavigation.activeStartDraft?.route == "local")
        #expect(coordinator.workflowNavigation.queuedRemovedHostDrafts.count == 1)

        // External notification arrives for valid local Run C -> user clicks Discard & Open.
        let runCDest = AgentWorkflowNavigation.Destination.run(route: "local", hostID: localHostID, id: localRunC.id)
        coordinator.workflowNavigation.requestNavigation(to: [.host("local"), runCDest], source: .externalNotification)
        syncMainPanel()
        try await waitFor("Queued notification banner appeared on local draft A") {
            findAX("workflow-queued-notification-open", in: panel2) != nil
        }
        _ = try pressAX(#require(findAX("workflow-queued-notification-open", in: panel2)))
        try await waitFor("Discard & Open navigated to local Run C") {
            coordinator.workflowNavigation.activeStartDraft == nil
                && coordinator.workflowNavigation.path == [.host("local"), runCDest]
        }

        // Mirror MainView's token-driven sync immediately after navigating to Run C:
        // queued draft B MUST NOT hijack Run C, and Review draft banner stays available!
        syncMainPanel()
        #expect(coordinator.workflowNavigation.path == [.host("local"), runCDest])
        #expect(coordinator.workflowNavigation.activeStartDraft == nil)
        #expect(coordinator.workflowNavigation.queuedRemovedHostDrafts.count == 1)
        try await waitFor("Run C view stayed open with Review draft banner for queued B") {
            findAX("workflow-queued-removed-host-draft-review", in: panel2) != nil
        }

        // Closing the floating panel after viewing Run C automatically surfaces queued draft B!
        controller.requestClose()
        syncMainPanel()
        #expect(controller.window === panel2)
        #expect(coordinator.workflowNavigation.activeStartDraft?.route == "remote-1")
        #expect(coordinator.workflowNavigation.queuedRemovedHostDrafts.isEmpty)
        try await waitFor("Closing Run C panel surfaced queued remote draft B for Copy & Discard") {
            findAX("workflow-unavailable-host-copy-task", in: panel2) != nil
                && findAX("workflow-unavailable-host-discard", in: panel2) != nil
        }
        copiedStrings.withValue { $0.removeAll() }
        _ = try pressAX(#require(findAX("workflow-unavailable-host-copy-task", in: panel2)))
        try await waitFor("Copied queued remote draft B after closing Run C") {
            copiedStrings.value == ["Queued remote draft B"]
        }
        _ = try pressAX(#require(findAX("workflow-unavailable-host-discard", in: panel2)))
        try await waitFor("Discarding B cleanly closed detail to local root") {
            coordinator.workflowNavigation.activeStartDraft == nil
                && coordinator.workflowNavigation.path == [.host("local")]
        }
        syncMainPanel()
        #expect(controller.window == nil)
    }

    @Test("Round 6 #2-2a/#3b, #2b & #2-3: Host C switch & menu bar jump keep Host C, resolved/replaced unconfirmed X never resurfaces from queue, and real sidebar History Run again sheet survives remote unpair")
    func round6HostSwitchResolvedQueueAndRealSidebarRunAgainSheet() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        func findAX(_ identifier: String, in root: Any, attributeName: String = "accessibilityIdentifier") -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func search(_ node: Any) -> NSObject? {
                guard let object = node as? NSObject else { return nil }
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                let selector = NSSelectorFromString(attributeName)
                if
                    object.responds(to: selector),
                    let value = object.perform(selector)?.takeUnretainedValue() as? String,
                    value == identifier {
                    return object
                }
                let childrenSel = NSSelectorFromString("accessibilityChildren")
                if
                    object.responds(to: childrenSel),
                    let children = object.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                    for child in children {
                        if let hit = search(child) {
                            return hit
                        }
                    }
                }
                if let view = object as? NSView {
                    for subview in view.subviews {
                        if let hit = search(subview) {
                            return hit
                        }
                    }
                }
                return nil
            }
            return search(root)
        }

        func pressAX(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard node.responds(to: selector), let imp = node.method(for: selector) else { return false }
            return unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        func findTextView(_ view: NSView) -> NSTextView? {
            (view as? NSTextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
        }

        func waitFor(_ description: String, timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline {
                    Issue.record("Timed out waiting for: \(description)")
                    return
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        let coordinator = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            AppCoordinator()
        }

        let localHostID = UUID()
        let hostCID = UUID()
        let remoteHostID = UUID()
        let devRole = UUID()
        let localNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
        let localAgent = AgentWorkflowInstance(
            hostID: localHostID,
            pluginID: "codex",
            processID: 971,
            processRuntimeID: "rt-971",
            workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%971",
            conversationID: UUID().uuidString,
            displayName: "local-room · codex",
            workingDirectory: "/Users/dev/ctrlx",
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        var localDef = AgentWorkflowDefinition(
            name: "Local History Workflow",
            hostID: localHostID,
            nodes: [localNode],
            edges: [],
            entryNodeID: localNode.id
        )
        localDef.participants = [.init(agentInstanceID: devRole, name: "Developer")]
        localDef.usesRoles = true
        localDef.bind(localAgent.target, to: devRole)

        var completedLocalRun = AgentWorkflowRun(
            id: UUID(),
            definition: localDef,
            instances: [localAgent],
            createdAt: Date(timeIntervalSince1970: 3_000),
            authorizationExpiresAt: Date(timeIntervalSince1970: 6_600)
        )
        completedLocalRun.status = .completed

        let remoteDefID = UUID()
        let hostCPair = PairedHost(
            id: "host-c",
            hostName: "Host C",
            username: "dev",
            partnerPublicKey: "CCCC",
            partnerPublicKeyId: "key-c"
        )
        let remotePair = PairedHost(
            id: "remote-1",
            hostName: "Remote Mac",
            username: "dev",
            partnerPublicKey: "RRRR",
            partnerPublicKeyId: "key-r"
        )
        coordinator.settings.addHostPairing(hostCPair)

        let localEndpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
            var response = AgentWorkflowResponse(hostID: localHostID)
            switch request.operation {
            case .definition,
                 .runDefinition:
                response.definition = localDef
            case .definitions:
                response.definitions = .init(items: [.init(localDef, includingAgents: true)], nextOffset: nil)
            case .catalog:
                response.instances = .init(items: [localAgent], nextOffset: nil)
            case .runs:
                response.runs = .init(items: [AgentWorkflowRunSummary(completedLocalRun)], nextOffset: nil)
            case .run:
                response.run = AgentWorkflowRunState(completedLocalRun, currentInstances: [localAgent])
            case .invocations:
                response.invocations = .init(items: [], nextOffset: nil)
            case .launchCatalog:
                response.launchCatalog = .init(engines: [], sessions: [])
            default:
                break
            }
            return response
        }
        let hostCEndpoint = AgentWorkflowEndpoint(id: "host-c", name: "Host C", connected: { true }, supported: { true }) { request in
            var response = AgentWorkflowResponse(hostID: hostCID)
            switch request.operation {
            case .definitions:
                response.definitions = .init(items: [], nextOffset: nil)
            case .runs:
                response.runs = .init(items: [], nextOffset: nil)
            default:
                break
            }
            return response
        }
        let remoteEndpoint = AgentWorkflowEndpoint(id: "remote-1", name: "Remote Mac", connected: { true }, supported: { true }) { _ in
            AgentWorkflowResponse(hostID: remoteHostID)
        }

        let copiedStrings = LockIsolated<[String]>([])
        func currentEndpoints() -> [AgentWorkflowEndpoint] {
            var list = [localEndpoint, hostCEndpoint]
            if coordinator.settings.pairedHosts.contains(where: { $0.id == "remote-1" }) {
                list.append(remoteEndpoint)
            }
            return list
        }

        func makeMainDetailContent() -> AnyView {
            withDependencies {
                var clipboard = ClipboardClient()
                clipboard.setString = { value in copiedStrings.withValue { $0.append(value) } }
                $0[ClipboardClient.self] = clipboard
            } operation: {
                AnyView(
                    AgentWorkflowDetailPaneView(
                        endpoints: currentEndpoints,
                        openAgent: { _, _ in },
                        navigation: coordinator.workflowNavigation
                    )
                    .environment(\.scenePhase, .active)
                    .dependency(\.continuousClock, TestClock())
                )
            }
        }

        let mainWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_000, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        mainWindow.isReleasedWhenClosed = false
        mainWindow.orderBack(nil)
        defer { mainWindow.close() }
        let controller = WorkflowDetailPanelController()
        controller.attach(to: mainWindow)

        func syncMainPanel() {
            let available = currentEndpoints()
            let availableRoutes = Set(available.map(\.id))
            let fallbackRoute = AgentWorkflowRouteResolution.resolvedHostRoute(in: available, navigation: coordinator.workflowNavigation)
            coordinator.reconcileRemovedWorkflowHosts(availableRoutes: availableRoutes, fallbackRoute: fallbackRoute)
            let detail = AgentWorkflowRouteResolution.resolvedSplitDetail(
                for: fallbackRoute,
                availableRoutes: availableRoutes,
                navigation: coordinator.workflowNavigation
            )
            controller.sync(
                detail: detail,
                hostRoute: fallbackRoute,
                requestToken: coordinator.workflowNavigation.detailPresentationRequestToken,
                navigation: coordinator.workflowNavigation,
                makeContent: makeMainDetailContent
            )
        }

        // 1. Finding #2-2a / #3b: Local draft A editing + queued remote draft B -> user switches Host
        // picker to valid Host C and confirms Discard & Switch -> stays on Host C (never overwritten by B!),
        // menu bar jump to Host C also preserves Host C, sidebar shows Review draft banner, and reviewing
        // then discarding B returns cleanly to Host C (NOT local).
        coordinator.settings.addHostPairing(remotePair)
        let localConfigDest = AgentWorkflowNavigation.Destination.configuration(route: "local", hostID: localHostID, id: localDef.id)
        coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("local"), localConfigDest])
        coordinator.workflowNavigation.activeStartDraft = .init(
            route: "local",
            hostID: localHostID,
            definitionID: localDef.id,
            hasUncommittedChanges: true,
            hasUnconfirmedStart: false
        )
        syncMainPanel()

        let auxHostSwitch = coordinator.makeAuxiliaryWorkflowNavigation()
        let auxSheetB = UUID()
        auxHostSwitch.registerInternalSheet(auxSheetB, route: "remote-1", blocksAutoDismiss: true)
        auxHostSwitch.registerSheetStartDraft(
            auxSheetB,
            draft: .init(route: "remote-1", hostID: remoteHostID, definitionID: remoteDefID, hasUncommittedChanges: true, hasUnconfirmedStart: false, ownerID: auxSheetB),
            stored: .init(
                input: .init(text: "Queued B during Host C switch"), attachments: [:], importedIDs: [],
                roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                expiresAt: Date().addingTimeInterval(3_600), pendingStart: nil
            )
        )
        coordinator.handleRemoteHostUnpaired("remote-1")
        syncMainPanel()
        coordinator.unregisterAuxiliaryWorkflowNavigation(auxHostSwitch)
        #expect(coordinator.workflowNavigation.validQueuedRemovedHostDrafts.count == 1)

        // Mount real sidebar to observe Host C & sidebar Review draft banner.
        let sidebarWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 340, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        sidebarWin.isReleasedWhenClosed = false
        sidebarWin.contentView = NSHostingView(rootView: AgentWorkflowSidebarListView(
            endpoints: currentEndpoints,
            openAgent: { _, _ in },
            navigation: coordinator.workflowNavigation
        ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
        sidebarWin.orderBack(nil)
        defer { sidebarWin.close() }

        // User explicitly switches to Host C and confirms Discard & Switch.
        coordinator.workflowNavigation.requestNavigation(to: [.host("host-c")], source: .userSelection)
        #expect(coordinator.workflowNavigation.pendingUserNavigation?.isCloseDetail == false)
        await coordinator.workflowNavigation.confirmPendingUserNavigation()
        syncMainPanel()

        // Host C MUST remain selected (not hijacked by B!), panel closed, sidebar Review banner visible.
        #expect(coordinator.workflowNavigation.path == [.host("host-c")])
        #expect(coordinator.workflowNavigation.activeStartDraft == nil)
        #expect(controller.window == nil)
        #expect(coordinator.workflowNavigation.validQueuedRemovedHostDrafts.count == 1)

        // Menu bar / openHost entry targeting Host C also keeps Host C across sync.
        coordinator.workflowNavigation.openHost(route: "host-c", source: .userSelection)
        syncMainPanel()
        #expect(coordinator.workflowNavigation.path == [.host("host-c")])
        #expect(coordinator.workflowNavigation.validQueuedRemovedHostDrafts.count == 1)

        try await waitFor("Sidebar on Host C shows Review draft banner for queued B") {
            findAX("workflow-queued-removed-host-draft-review", in: sidebarWin) != nil
        }
        _ = try pressAX(#require(findAX("workflow-queued-removed-host-draft-review", in: sidebarWin)))
        syncMainPanel()
        let panelB = try #require(controller.window)
        try await waitFor("Clicking sidebar Review draft opened B while remembering Host C return route") {
            findAX("workflow-unavailable-host-copy-task", in: panelB) != nil
                && findAX("workflow-unavailable-host-discard", in: panelB) != nil
        }
        _ = try pressAX(#require(findAX("workflow-unavailable-host-discard", in: panelB)))
        try await waitFor("Discarding B returned cleanly to Host C (not local)") {
            coordinator.workflowNavigation.activeStartDraft == nil
                && coordinator.workflowNavigation.path == [.host("host-c")]
        }
        syncMainPanel()
        #expect(controller.window == nil)

        // 2. Finding #2-2a / #2b: Unconfirmed request X queued on unpair -> standalone window retries X
        // successfully (and optionally starts a new unconfirmed Y) -> main window drops stale X immediately,
        // never resurfaces X on Review/Close, and never reads Y's body under X.
        let reqX = UUID()
        let expiry = Date().addingTimeInterval(3_600)
        let remoteKey = AgentWorkflowNavigation.StartDraftKey(route: "remote-1", hostID: remoteHostID, definitionID: remoteDefID)
        let storedX = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "Original unconfirmed X"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: expiry,
            pendingStart: .start(definitionID: remoteDefID, expectedRevision: 1, requestID: reqX, authorizationExpiresAt: expiry, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        )
        coordinator.settings.addHostPairing(remotePair)
        let runDest = AgentWorkflowNavigation.Destination.run(route: "local", hostID: localHostID, id: completedLocalRun.id)
        coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("local"), runDest])
        syncMainPanel()
        let panelRun = try #require(controller.window)

        let auxX = coordinator.makeAuxiliaryWorkflowNavigation()
        let sheetX = UUID()
        auxX.registerInternalSheet(sheetX, route: "remote-1", blocksAutoDismiss: true)
        auxX.registerSheetStartDraft(
            sheetX,
            draft: .init(
                route: "remote-1", hostID: remoteHostID, definitionID: remoteDefID,
                hasUncommittedChanges: false, hasUnconfirmedStart: true,
                ownerID: sheetX, pendingStartRequestID: reqX
            ),
            stored: storedX
        )
        coordinator.handleRemoteHostUnpaired("remote-1")
        syncMainPanel()
        coordinator.unregisterAuxiliaryWorkflowNavigation(auxX)
        #expect(coordinator.workflowNavigation.validQueuedRemovedHostDrafts.count == 1)

        // Standalone window re-pairs under "remote-2" and resolves X!
        let repairedKey = AgentWorkflowNavigation.StartDraftKey(route: "remote-2", hostID: remoteHostID, definitionID: remoteDefID)
        coordinator.standaloneWorkflowNavigation.markStartRequestResolved(reqX, for: repairedKey)
        // Main window immediately sees validQueuedRemovedHostDrafts empty (reactive via shared store).
        #expect(coordinator.workflowNavigation.validQueuedRemovedHostDrafts.isEmpty)
        #expect(!coordinator.workflowNavigation.promoteNextQueuedRemovedHostDraftIfNeeded())
        // Closing Run panel closes cleanly without resurrecting resolved X!
        controller.requestClose()
        syncMainPanel()
        #expect(controller.window == nil)
        #expect(coordinator.workflowNavigation.activeStartDraft == nil)

        // Subcase 2b: Same configuration starts a new unconfirmed Y after X resolved -> stale X never
        // resurfaces and never reads Y's body!
        let reqX2 = UUID()
        let reqY = UUID()
        let storedX2 = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "Stale X2"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: expiry,
            pendingStart: .start(definitionID: remoteDefID, expectedRevision: 1, requestID: reqX2, authorizationExpiresAt: expiry, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        )
        let storedY = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "New unconfirmed Y"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: expiry,
            pendingStart: .start(definitionID: remoteDefID, expectedRevision: 1, requestID: reqY, authorizationExpiresAt: expiry, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        )
        coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("local"), runDest])
        syncMainPanel()
        coordinator.workflowNavigation.adoptPreservedRemovedHostDrafts(
            [.init(
                draft: .init(
                    route: "remote-1", hostID: remoteHostID, definitionID: remoteDefID,
                    hasUncommittedChanges: false, hasUnconfirmedStart: true,
                    ownerID: UUID(), pendingStartRequestID: reqX2
                ),
                stored: storedX2
            )],
            availableRoutes: ["local", "host-c"]
        )
        #expect(coordinator.workflowNavigation.validQueuedRemovedHostDrafts.count == 1)
        // Standalone resolves X2 and then stores new unconfirmed Y for the same (remoteHostID, remoteDefID).
        coordinator.standaloneWorkflowNavigation.markStartRequestResolved(reqX2, for: repairedKey)
        coordinator.standaloneWorkflowNavigation.storeStartDraft(storedY, for: repairedKey)
        #expect(coordinator.workflowNavigation.validQueuedRemovedHostDrafts.isEmpty)
        #expect(!coordinator.workflowNavigation.promoteNextQueuedRemovedHostDraftIfNeeded())
        #expect(coordinator.workflowNavigation.activeStartDraft == nil)
        // Clean up Y and close panel to test #3 below.
        coordinator.standaloneWorkflowNavigation.markStartRequestResolved(reqY, for: repairedKey)
        controller.requestClose()
        syncMainPanel()
        #expect(controller.window == nil)

        // Preserved normal path for #2b: an UNRESOLVED X still promotes cleanly with its exact text & reqID.
        let reqX3 = UUID()
        let storedX3 = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "Unresolved X3 preserved"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: expiry,
            pendingStart: .start(definitionID: remoteDefID, expectedRevision: 1, requestID: reqX3, authorizationExpiresAt: expiry, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        )
        coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("local"), runDest])
        syncMainPanel()
        coordinator.workflowNavigation.adoptPreservedRemovedHostDrafts(
            [.init(
                draft: .init(
                    route: "remote-1", hostID: remoteHostID, definitionID: remoteDefID,
                    hasUncommittedChanges: false, hasUnconfirmedStart: true,
                    ownerID: UUID(), pendingStartRequestID: reqX3
                ),
                stored: storedX3
            )],
            availableRoutes: ["local", "host-c"]
        )
        #expect(coordinator.workflowNavigation.validQueuedRemovedHostDrafts.count == 1)
        #expect(coordinator.workflowNavigation.promoteNextQueuedRemovedHostDraftIfNeeded())
        let activeX3 = try #require(coordinator.workflowNavigation.activeStartDraft)
        #expect(coordinator.workflowNavigation.draft(for: activeX3)?.input.text == "Unresolved X3 preserved")
        await coordinator.workflowNavigation.discardPreservedRemovedHostDraft(fallbackRoute: "local")
        coordinator.standaloneWorkflowNavigation.markStartRequestResolved(reqX3, for: remoteKey)
        syncMainPanel()
        #expect(controller.window == nil)

        // 3. Finding #2-2a / #2-3: REAL sidebar History Run again sheet with NO open detail panel!
        // Open real Run again sheet from sidebar -> edit task -> trigger remote unpair while sheet is open
        // -> assert sheet stays presented with edited text intact and floating panel does NOT hijack
        // -> close Run again sheet -> queued remote draft immediately surfaces in floating panel!
        coordinator.settings.addHostPairing(remotePair)
        coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("local")])
        syncMainPanel()
        #expect(controller.window == nil)

        let rerunButtonID = "workflow-rerun-\(completedLocalRun.id)"
        try await waitFor("Sidebar History loaded Run again button for completed local run") {
            findAX(rerunButtonID, in: sidebarWin) != nil
        }
        _ = try pressAX(#require(findAX(rerunButtonID, in: sidebarWin)))
        try await waitFor("Real sidebar History Run again sheet presented with text editor") {
            sidebarWin.sheets.contains { sheet in
                findAX("workflow-start-confirm", in: sheet) != nil
                    && sheet.contentView.flatMap { findTextView($0) } != nil
            }
        }
        let runAgainSheet = try #require(sidebarWin.sheets.first { sheet in
            findAX("workflow-start-confirm", in: sheet) != nil
        })
        let runAgainTV = try #require(runAgainSheet.contentView.flatMap { findTextView($0) })
        runAgainTV.string = "Local sidebar Run again edited text"
        runAgainTV.didChangeText()
        try await waitFor("Real Run again sheet registered blocking internal sheet") {
            coordinator.workflowNavigation.hasBlockingInternalSheet
        }

        // Trigger remote unpair while real Run again sheet is open & dirty (and NO detail panel is open!).
        let auxRunAgain = coordinator.makeAuxiliaryWorkflowNavigation()
        let auxSheetR = UUID()
        auxRunAgain.registerInternalSheet(auxSheetR, route: "remote-1", blocksAutoDismiss: true)
        auxRunAgain.registerSheetStartDraft(
            auxSheetR,
            draft: .init(route: "remote-1", hostID: remoteHostID, definitionID: remoteDefID, hasUncommittedChanges: true, hasUnconfirmedStart: false, ownerID: auxSheetR),
            stored: .init(
                input: .init(text: "Remote draft queued behind real Run again sheet"), attachments: [:], importedIDs: [],
                roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                expiresAt: expiry, pendingStart: nil
            )
        )
        coordinator.handleRemoteHostUnpaired("remote-1")
        syncMainPanel()
        coordinator.unregisterAuxiliaryWorkflowNavigation(auxRunAgain)

        // Real Run again sheet MUST remain presented with user's edits intact; no detail panel hijack!
        #expect(!sidebarWin.sheets.isEmpty)
        #expect(runAgainTV.string == "Local sidebar Run again edited text")
        #expect(coordinator.workflowNavigation.hasBlockingInternalSheet)
        #expect(coordinator.workflowNavigation.path == [.host("local")])
        #expect(controller.window == nil)
        #expect(coordinator.workflowNavigation.validQueuedRemovedHostDrafts.count == 1)

        // Close real Run again sheet -> onDismiss automatically surfaces the queued remote draft!
        _ = try pressAX(#require(findAX("workflow-start-close", in: runAgainSheet)))
        try await waitFor("Closing Run again sheet dismissed modal and promoted queued remote draft") {
            sidebarWin.sheets.isEmpty
                && !coordinator.workflowNavigation.hasBlockingInternalSheet
                && coordinator.workflowNavigation.activeStartDraft?.route == "remote-1"
                && coordinator.workflowNavigation.validQueuedRemovedHostDrafts.isEmpty
        }
        syncMainPanel()
        let panelAfterRunAgain = try #require(controller.window)
        try await waitFor("Floating preservation panel showed queued remote draft after Run again closed") {
            findAX("workflow-unavailable-host-copy-task", in: panelAfterRunAgain) != nil
                && findAX("workflow-unavailable-host-discard", in: panelAfterRunAgain) != nil
        }
        copiedStrings.withValue { $0.removeAll() }
        _ = try pressAX(#require(findAX("workflow-unavailable-host-copy-task", in: panelAfterRunAgain)))
        try await waitFor("Copied remote draft promoted after closing Run again sheet") {
            copiedStrings.value == ["Remote draft queued behind real Run again sheet"]
        }
        _ = try pressAX(#require(findAX("workflow-unavailable-host-discard", in: panelAfterRunAgain)))
        try await waitFor("Discarded remote draft cleanly after Run again test") {
            coordinator.workflowNavigation.activeStartDraft == nil
                && coordinator.workflowNavigation.path == [.host("local")]
        }
        syncMainPanel()
        #expect(controller.window == nil)
    }

    @Test("Round 7 #2-2a/#2b & #3b: Cross-window resolution clears displayed unconfirmed X and flushes valid queued notification, and consecutive queued drafts preserve Host C selection")
    func round7CrossWindowResolutionAndConsecutiveQueuedDrafts() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        func findAX(_ identifier: String, in root: Any, attributeName: String = "accessibilityIdentifier") -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func search(_ node: Any) -> NSObject? {
                guard let object = node as? NSObject else { return nil }
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                let selector = NSSelectorFromString(attributeName)
                if
                    object.responds(to: selector),
                    let value = object.perform(selector)?.takeUnretainedValue() as? String,
                    value == identifier {
                    return object
                }
                let childrenSel = NSSelectorFromString("accessibilityChildren")
                if
                    object.responds(to: childrenSel),
                    let children = object.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                    for child in children {
                        if let hit = search(child) {
                            return hit
                        }
                    }
                }
                if let view = object as? NSView {
                    for subview in view.subviews {
                        if let hit = search(subview) {
                            return hit
                        }
                    }
                }
                return nil
            }
            return search(root)
        }

        func pressAX(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard node.responds(to: selector), let imp = node.method(for: selector) else { return false }
            return unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        func waitFor(_ description: String, timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline {
                    Issue.record("Timed out waiting for: \(description)")
                    return
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        let coordinator = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            AppCoordinator()
        }

        let localHostID = UUID()
        let hostCID = UUID()
        let remote1HostID = UUID()
        let remote2HostID = UUID()
        let devRole = UUID()
        let localNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
        let localAgent = AgentWorkflowInstance(
            hostID: localHostID,
            pluginID: "codex",
            processID: 981,
            processRuntimeID: "rt-981",
            workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%981",
            conversationID: UUID().uuidString,
            displayName: "local-room · codex",
            workingDirectory: "/Users/dev/ctrlx",
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        var localDef = AgentWorkflowDefinition(
            name: "Local Workflow",
            hostID: localHostID,
            nodes: [localNode],
            edges: [],
            entryNodeID: localNode.id
        )
        localDef.participants = [.init(agentInstanceID: devRole, name: "Developer")]
        localDef.usesRoles = true
        localDef.bind(localAgent.target, to: devRole)

        let localRunR = AgentWorkflowRun(
            id: UUID(),
            definition: localDef,
            instances: [localAgent],
            createdAt: Date(timeIntervalSince1970: 4_000),
            authorizationExpiresAt: Date(timeIntervalSince1970: 7_600)
        )

        let hostCPair = PairedHost(
            id: "host-c",
            hostName: "Host C",
            username: "dev",
            partnerPublicKey: "CCCC",
            partnerPublicKeyId: "key-c"
        )
        coordinator.settings.addHostPairing(hostCPair)

        let localEndpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
            var response = AgentWorkflowResponse(hostID: localHostID)
            switch request.operation {
            case .definition,
                 .runDefinition:
                response.definition = localDef
            case .definitions:
                response.definitions = .init(items: [.init(localDef, includingAgents: true)], nextOffset: nil)
            case .catalog:
                response.instances = .init(items: [localAgent], nextOffset: nil)
            case .runs:
                response.runs = .init(items: [AgentWorkflowRunSummary(localRunR)], nextOffset: nil)
            case .run:
                response.run = AgentWorkflowRunState(localRunR, currentInstances: [localAgent])
            case .invocations:
                response.invocations = .init(items: [], nextOffset: nil)
            case .launchCatalog:
                response.launchCatalog = .init(engines: [], sessions: [])
            default:
                break
            }
            return response
        }
        let hostCEndpoint = AgentWorkflowEndpoint(id: "host-c", name: "Host C", connected: { true }, supported: { true }) { request in
            var response = AgentWorkflowResponse(hostID: hostCID)
            switch request.operation {
            case .definitions:
                response.definitions = .init(items: [], nextOffset: nil)
            case .runs:
                response.runs = .init(items: [], nextOffset: nil)
            default:
                break
            }
            return response
        }

        let endpoints: () -> [AgentWorkflowEndpoint] = { [localEndpoint, hostCEndpoint] }
        let copiedStrings = LockIsolated<[String]>([])
        let expiry = Date().addingTimeInterval(3_600)

        func makeDetailContent(for navigation: AgentWorkflowNavigation) -> AnyView {
            withDependencies {
                var clipboard = ClipboardClient()
                clipboard.setString = { value in copiedStrings.withValue { $0.append(value) } }
                $0[ClipboardClient.self] = clipboard
            } operation: {
                AnyView(
                    AgentWorkflowDetailPaneView(
                        endpoints: endpoints,
                        openAgent: { _, _ in },
                        navigation: navigation
                    )
                    .environment(\.scenePhase, .active)
                    .dependency(\.continuousClock, TestClock())
                )
            }
        }

        // 1a. Finding #2-2a / #2b (Standalone window): Displayed unconfirmed X on removed Host "remote-1"
        // is resolved in main window after re-pairing -> standalone clears activeStartDraft via
        // resolvedStartRequestVersion WITHOUT Host list changing, and next navigation never pops Leave Anyway!
        let standaloneWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        standaloneWin.isReleasedWhenClosed = false
        let standaloneHost = NSHostingView(rootView: makeDetailContent(for: coordinator.standaloneWorkflowNavigation))
        standaloneHost.frame = standaloneWin.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 560, height: 600)
        standaloneWin.contentView = standaloneHost
        standaloneWin.orderFrontRegardless()
        defer { standaloneWin.close() }

        let remoteDef1 = UUID()
        let reqX = UUID()
        let storedX = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "Displayed unconfirmed X"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: expiry,
            pendingStart: .start(definitionID: remoteDef1, expectedRevision: 1, requestID: reqX, authorizationExpiresAt: expiry, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        )
        coordinator.standaloneWorkflowNavigation.adoptPreservedRemovedHostDrafts(
            [.init(
                draft: .init(
                    route: "remote-1", hostID: remote1HostID, definitionID: remoteDef1,
                    hasUncommittedChanges: false, hasUnconfirmedStart: true,
                    ownerID: UUID(), pendingStartRequestID: reqX
                ),
                stored: storedX
            )],
            availableRoutes: ["local", "host-c"]
        )
        try await waitFor("Standalone detail rendered displayed unconfirmed X") {
            findAX("workflow-unavailable-host-copy-task", in: standaloneWin) != nil
                && findAX("workflow-unavailable-host-discard", in: standaloneWin) != nil
        }

        // Main window resolves X under re-paired route "remote-repaired" (Host list on standalone unchanged!).
        let repairedKey = AgentWorkflowNavigation.StartDraftKey(
            route: "remote-repaired",
            hostID: remote1HostID,
            definitionID: remoteDef1
        )
        coordinator.workflowNavigation.markStartRequestResolved(reqX, for: repairedKey)
        try await waitFor("Standalone automatically cleared resolved X and dismissed preservation view") {
            coordinator.standaloneWorkflowNavigation.activeStartDraft == nil
                && coordinator.standaloneWorkflowNavigation.path == [.host("local")]
                && findAX("workflow-split-empty", in: standaloneWin) != nil
        }

        // Next user navigation in standalone proceeds immediately with NO bogus Leave Anyway alert.
        let localConfigDest = AgentWorkflowNavigation.Destination.configuration(
            route: "local",
            hostID: localHostID,
            id: localDef.id
        )
        coordinator.standaloneWorkflowNavigation.requestNavigation(
            to: [.host("local"), localConfigDest],
            source: .userSelection
        )
        #expect(coordinator.standaloneWorkflowNavigation.pendingUserNavigation == nil)
        #expect(coordinator.standaloneWorkflowNavigation.path == [.host("local"), localConfigDest])

        // 1b. Finding #2-2a / #2b (Main window queued notification flush): Displayed unconfirmed X2 on
        // "remote-1" has a valid queued external notification for local Run R (and a background queued
        // draft B_bg). Standalone resolves X2 -> main window clears X2 and immediately flushes Run R
        // without stranding the notification or letting B_bg hijack Run R!
        let mainWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        mainWin.isReleasedWhenClosed = false
        mainWin.orderFrontRegardless()
        defer { mainWin.close() }

        let sidebarWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        sidebarWin.isReleasedWhenClosed = false
        let sidebarHost = NSHostingView(
            rootView: withDependencies {
                var clipboard = ClipboardClient()
                clipboard.setString = { value in copiedStrings.withValue { $0.append(value) } }
                $0[ClipboardClient.self] = clipboard
            } operation: {
                AgentWorkflowSidebarListView(
                    endpoints: endpoints,
                    openAgent: { _, _ in },
                    navigation: coordinator.workflowNavigation
                )
                .environment(\.scenePhase, .active)
                .dependency(\.continuousClock, TestClock())
            }
        )
        sidebarHost.frame = sidebarWin.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 360, height: 640)
        sidebarWin.contentView = sidebarHost
        sidebarWin.orderFrontRegardless()
        defer { sidebarWin.close() }

        let controller = WorkflowDetailPanelController()
        controller.attach(to: mainWin)

        func syncMainPanel() {
            let available = endpoints()
            let availableRoutes = Set(available.map(\.id))
            let initialRoute = AgentWorkflowRouteResolution.resolvedHostRoute(
                in: available,
                navigation: coordinator.workflowNavigation
            )
            coordinator.reconcileRemovedWorkflowHosts(availableRoutes: availableRoutes, fallbackRoute: initialRoute)
            let currentHostRoute = AgentWorkflowRouteResolution.resolvedHostRoute(
                in: available,
                navigation: coordinator.workflowNavigation
            )
            let detail = AgentWorkflowRouteResolution.resolvedSplitDetail(
                for: currentHostRoute,
                availableRoutes: availableRoutes,
                navigation: coordinator.workflowNavigation
            )
            controller.sync(
                detail: detail,
                hostRoute: currentHostRoute,
                requestToken: coordinator.workflowNavigation.detailPresentationRequestToken,
                navigation: coordinator.workflowNavigation
            ) {
                makeDetailContent(for: coordinator.workflowNavigation)
            }
        }

        let reqX2 = UUID()
        let storedX2 = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "Main displayed unconfirmed X2"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: expiry,
            pendingStart: .start(definitionID: remoteDef1, expectedRevision: 1, requestID: reqX2, authorizationExpiresAt: expiry, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        )
        let bgDraftID = UUID()
        coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("host-c")])
        coordinator.workflowNavigation.adoptPreservedRemovedHostDrafts(
            [
                .init(
                    draft: .init(
                        route: "remote-1", hostID: remote1HostID, definitionID: remoteDef1,
                        hasUncommittedChanges: false, hasUnconfirmedStart: true,
                        ownerID: UUID(), pendingStartRequestID: reqX2
                    ),
                    stored: storedX2
                ),
                .init(
                    draft: .init(
                        route: "remote-2", hostID: remote2HostID, definitionID: bgDraftID,
                        hasUncommittedChanges: true, hasUnconfirmedStart: false,
                        ownerID: UUID()
                    ),
                    stored: .init(
                        input: .init(text: "Background queued draft"), attachments: [:], importedIDs: [],
                        roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                        selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                        expiresAt: expiry, pendingStart: nil
                    )
                ),
            ],
            availableRoutes: ["local", "host-c"]
        )
        syncMainPanel()
        let panelX2 = try #require(controller.window)

        let runRDest = AgentWorkflowNavigation.Destination.run(route: "local", hostID: localHostID, id: localRunR.id)
        coordinator.workflowNavigation.requestNavigation(
            to: [.host("local"), runRDest],
            source: .externalNotification
        )
        try await waitFor("Queued notification banner appeared on displayed unconfirmed X2") {
            coordinator.workflowNavigation.queuedExternalNavigation?.path == [.host("local"), runRDest]
                && findAX("workflow-queued-notification-open", in: panelX2) != nil
        }

        // Standalone resolves X2 -> main window clears X2 and immediately delivers Run R!
        coordinator.standaloneWorkflowNavigation.markStartRequestResolved(reqX2, for: repairedKey)
        try await waitFor("Main window cleared resolved X2 and flushed queued Run R notification") {
            coordinator.workflowNavigation.activeStartDraft == nil
                && coordinator.workflowNavigation.queuedExternalNavigation == nil
                && coordinator.workflowNavigation.path == [.host("local"), runRDest]
        }
        syncMainPanel()
        #expect(controller.window === panelX2)
        #expect(coordinator.workflowNavigation.path == [.host("local"), runRDest])
        #expect(coordinator.workflowNavigation.validQueuedRemovedHostDrafts.count == 1)

        // Drain background queued draft and verify preserved normal path: an UNRESOLVED X3 still
        // blocks navigation and keeps its queued notification banner visible.
        controller.requestClose()
        syncMainPanel()
        #expect(coordinator.workflowNavigation.activeStartDraft?.route == "remote-2")
        await coordinator.workflowNavigation.discardPreservedRemovedHostDraft(fallbackRoute: "local")
        syncMainPanel()
        #expect(controller.window == nil)

        let reqX3 = UUID()
        let storedX3 = AgentWorkflowNavigation.StoredStartDraft(
            input: .init(text: "Unresolved X3 stays blocking"), attachments: [:], importedIDs: [],
            roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
            selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
            expiresAt: expiry,
            pendingStart: .start(definitionID: remoteDef1, expectedRevision: 1, requestID: reqX3, authorizationExpiresAt: expiry, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        )
        coordinator.workflowNavigation.adoptPreservedRemovedHostDrafts(
            [.init(
                draft: .init(
                    route: "remote-1", hostID: remote1HostID, definitionID: remoteDef1,
                    hasUncommittedChanges: false, hasUnconfirmedStart: true,
                    ownerID: UUID(), pendingStartRequestID: reqX3
                ),
                stored: storedX3
            )],
            availableRoutes: ["local", "host-c"]
        )
        syncMainPanel()
        let panelX3 = try #require(controller.window)
        coordinator.workflowNavigation.requestNavigation(to: [.host("local"), runRDest], source: .externalNotification)
        coordinator.workflowNavigation.requestNavigation(to: [.host("local"), localConfigDest], source: .userSelection)
        #expect(coordinator.workflowNavigation.pendingUserNavigation != nil)
        #expect(coordinator.workflowNavigation.queuedExternalNavigation != nil)
        try await waitFor("Unresolved X3 still displays queued notification banner") {
            findAX("workflow-queued-notification-open", in: panelX3) != nil
        }
        coordinator.workflowNavigation.cancelPendingUserNavigation()
        await coordinator.workflowNavigation.discardPreservedRemovedHostDraft(fallbackRoute: "local")
        coordinator.standaloneWorkflowNavigation.markStartRequestResolved(reqX3, for: repairedKey)
        syncMainPanel()
        #expect(controller.window == nil)

        // 2. Finding #2-2a / #3b: Host C selected with TWO consecutive queued removed-Host drafts ->
        // click Review draft -> discard B1 -> B2 promotes while Host C stays selected -> discard B2 ->
        // returns cleanly to Host C and clears returnHostRouteAfterPromotedDraft!
        coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("host-c")])
        syncMainPanel()
        #expect(controller.window == nil)
        #expect(coordinator.workflowNavigation.path == [.host("host-c")])

        // Open a local detail momentarily so both B1 and B2 queue while Host C is chosen,
        // or enqueue directly under Host C via sidebar Review draft flow.
        let batchDef1 = UUID()
        let batchDef2 = UUID()
        coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("host-c"), .configuration(route: "host-c", hostID: hostCID, id: UUID())])
        coordinator.workflowNavigation.adoptPreservedRemovedHostDrafts(
            [
                .init(
                    draft: .init(
                        route: "remote-1", hostID: remote1HostID, definitionID: batchDef1,
                        hasUncommittedChanges: true, hasUnconfirmedStart: false,
                        ownerID: UUID()
                    ),
                    stored: .init(
                        input: .init(text: "Batch draft 1"), attachments: [:], importedIDs: [],
                        roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                        selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                        expiresAt: expiry, pendingStart: nil
                    )
                ),
                .init(
                    draft: .init(
                        route: "remote-2", hostID: remote2HostID, definitionID: batchDef2,
                        hasUncommittedChanges: true, hasUnconfirmedStart: false,
                        ownerID: UUID()
                    ),
                    stored: .init(
                        input: .init(text: "Batch draft 2"), attachments: [:], importedIDs: [],
                        roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                        selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                        expiresAt: expiry, pendingStart: nil
                    )
                ),
            ],
            availableRoutes: ["local", "host-c"]
        )
        coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("host-c")])
        syncMainPanel()
        #expect(controller.window == nil)
        #expect(coordinator.workflowNavigation.path == [.host("host-c")])
        #expect(coordinator.workflowNavigation.validQueuedRemovedHostDrafts.count == 2)

        try await waitFor("Sidebar showed Review draft banner for 2 queued drafts under Host C") {
            findAX("workflow-queued-removed-host-draft-review", in: sidebarWin) != nil
        }
        let reviewButton = try #require(findAX("workflow-queued-removed-host-draft-review", in: sidebarWin))
        _ = pressAX(reviewButton)
        try await waitFor("Review draft promoted Batch draft 1 while preserving Host C return route") {
            coordinator.workflowNavigation.activeStartDraft?.route == "remote-1"
                && coordinator.workflowNavigation.validQueuedRemovedHostDrafts.count == 1
                && coordinator.workflowNavigation.returnHostRouteAfterPromotedDraft == "host-c"
        }
        syncMainPanel()
        let batchPanel = try #require(controller.window)
        try await waitFor("Floating panel rendered Batch draft 1 copy & discard controls") {
            findAX("workflow-unavailable-host-copy-task", in: batchPanel) != nil
                && findAX("workflow-unavailable-host-discard", in: batchPanel) != nil
        }
        #expect(
            AgentWorkflowRouteResolution.resolvedHostRoute(
                in: endpoints(),
                navigation: coordinator.workflowNavigation
            ) == "host-c"
        )
        copiedStrings.withValue { $0.removeAll() }
        let copyB1 = try #require(findAX("workflow-unavailable-host-copy-task", in: batchPanel))
        _ = pressAX(copyB1)
        try await waitFor("Copied Batch draft 1") { copiedStrings.value == ["Batch draft 1"] }

        // Discard B1 -> B2 immediately promotes AND Host C return route MUST stay "host-c"!
        let discardB1 = try #require(findAX("workflow-unavailable-host-discard", in: batchPanel))
        _ = pressAX(discardB1)
        try await waitFor("Discarding Batch draft 1 promoted Batch draft 2 with Host C still preserved") {
            coordinator.workflowNavigation.activeStartDraft?.route == "remote-2"
                && coordinator.workflowNavigation.validQueuedRemovedHostDrafts.isEmpty
                && coordinator.workflowNavigation.returnHostRouteAfterPromotedDraft == "host-c"
        }
        syncMainPanel()
        #expect(controller.window === batchPanel)
        #expect(
            AgentWorkflowRouteResolution.resolvedHostRoute(
                in: endpoints(),
                navigation: coordinator.workflowNavigation
            ) == "host-c"
        )
        copiedStrings.withValue { $0.removeAll() }
        let activeB2 = try #require(coordinator.workflowNavigation.activeStartDraft)
        #expect(coordinator.workflowNavigation.draft(for: activeB2)?.input.text == "Batch draft 2")
        try await waitFor("Floating panel mounted fresh Batch draft 2 copy & discard controls") {
            guard
                let copyBtn = findAX("workflow-unavailable-host-copy-task", in: batchPanel),
                findAX("workflow-unavailable-host-discard", in: batchPanel) != nil,
                findAX("Batch draft 2", in: batchPanel, attributeName: "accessibilityValue") != nil else {
                return false
            }
            let labelSel = NSSelectorFromString("accessibilityLabel")
            let label = copyBtn.responds(to: labelSel)
                ? copyBtn.perform(labelSel)?.takeUnretainedValue() as? String
                : nil
            return label == "Copy task"
        }
        let copyB2 = try #require(findAX("workflow-unavailable-host-copy-task", in: batchPanel))
        _ = pressAX(copyB2)
        try await waitFor("Copied Batch draft 2") { copiedStrings.value == ["Batch draft 2"] }

        // Discard B2 -> queue drained -> returns cleanly to Host C and clears returnHostRouteAfterPromotedDraft!
        let discardB2 = try #require(findAX("workflow-unavailable-host-discard", in: batchPanel))
        _ = pressAX(discardB2)
        try await waitFor("Discarding final Batch draft 2 returned to Host C and cleared returnHostRoute") {
            coordinator.workflowNavigation.activeStartDraft == nil
                && coordinator.workflowNavigation.path == [.host("host-c")]
                && coordinator.workflowNavigation.returnHostRouteAfterPromotedDraft == nil
        }
        syncMainPanel()
        #expect(controller.window == nil)

        // Subsequent explicit switch from Host C to local still works cleanly.
        coordinator.workflowNavigation.requestNavigation(to: [.host("local")], source: .userSelection)
        #expect(coordinator.workflowNavigation.path == [.host("local")])
    }

    @Test("Finding #8: Real WorkflowDetailPanelController hosting real AgentWorkflowDetailPaneView handles native parent-sheet notifications and native mainWindow.performClose")
    func integratedRealPanelSheetSuspensionAndNativeMainWindowClose() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        func findAX(_ identifier: String, in root: Any, attributeName: String = "accessibilityIdentifier") -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func search(_ node: Any) -> NSObject? {
                guard let object = node as? NSObject else { return nil }
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                let selector = NSSelectorFromString(attributeName)
                if
                    object.responds(to: selector),
                    let value = object.perform(selector)?.takeUnretainedValue() as? String,
                    value == identifier {
                    return object
                }
                let childrenSel = NSSelectorFromString("accessibilityChildren")
                if
                    object.responds(to: childrenSel),
                    let children = object.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                    for child in children {
                        if let hit = search(child) {
                            return hit
                        }
                    }
                }
                if let view = object as? NSView {
                    for subview in view.subviews {
                        if let hit = search(subview) {
                            return hit
                        }
                    }
                }
                return nil
            }
            return search(root)
        }

        func pressAX(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard node.responds(to: selector), let imp = node.method(for: selector) else { return false }
            return unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        func waitFor(_ description: String, timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline {
                    Issue.record("Timed out waiting for: \(description)")
                    return
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        let hostID = UUID()
        let runID = UUID()
        let devRole = UUID()
        let entryNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
        let agent = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 301,
            processRuntimeID: "rt-301",
            workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%301",
            conversationID: UUID().uuidString,
            displayName: "room-a · codex",
            workingDirectory: "/Users/dev/ctrlx",
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        var definition = AgentWorkflowDefinition(
            name: "Integrated Workflow",
            hostID: hostID,
            nodes: [entryNode],
            edges: [],
            entryNodeID: entryNode.id
        )
        definition.participants = [.init(agentInstanceID: devRole, name: "Developer")]
        definition.usesRoles = true
        definition.bind(agent.target, to: devRole)

        var run = AgentWorkflowRun(
            id: runID,
            definition: definition,
            instances: [agent],
            createdAt: Date(timeIntervalSince1970: 1_000),
            authorizationExpiresAt: Date(timeIntervalSince1970: 4_600)
        )
        run.status = .completed
        let unreadNotification = AgentWorkflowNotification(run: run, hostID: hostID, kind: .completed)

        final class FixtureBox: @unchecked Sendable {
            var runReads = 0
            var invocationReads = 0
            var acknowledgedEvents: [UUID] = []
            var run: AgentWorkflowRun
            var notification: AgentWorkflowNotification?
            init(run: AgentWorkflowRun) {
                self.run = run
            }
        }
        let box = FixtureBox(run: run)

        let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
            var response = AgentWorkflowResponse(hostID: hostID)
            response.supportsNotificationRead = true
            switch request.operation {
            case .run:
                box.runReads += 1
                var state = AgentWorkflowRunState(box.run, currentInstances: [agent])
                state.notification = box.notification
                response.run = state
            case .invocations:
                box.invocationReads += 1
                response.invocations = .init(items: [], nextOffset: nil)
            case .definition:
                response.definition = definition
            case .catalog:
                response.instances = .init(items: [agent], nextOffset: nil)
            case .runs:
                response.runs = .init(items: [], nextOffset: nil)
            case .launchCatalog:
                response.launchCatalog = .init(engines: [], sessions: [])
            case let .acknowledgeNotification(ackedRunID, eventID):
                if ackedRunID == runID, box.notification?.target.eventID == eventID {
                    box.notification?.viewedAt = Date(timeIntervalSince1970: 1_100)
                    box.acknowledgedEvents.append(eventID)
                }
                var state = AgentWorkflowRunState(box.run, currentInstances: [agent])
                state.notification = box.notification
                response.run = state
            default:
                break
            }
            return response
        }

        let spyDelegate = SpyWindowDelegate()
        let mainWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_040, height: 740),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        mainWindow.isReleasedWhenClosed = false
        mainWindow.delegate = spyDelegate
        mainWindow.orderBack(nil)
        defer { mainWindow.close() }

        let clock = TestClock()
        // Real controller with default native window close (NO test closure override!).
        let controller = WorkflowDetailPanelController()
        controller.attach(to: mainWindow)
        let nav = AgentWorkflowNavigation()
        let runDest = AgentWorkflowNavigation.Destination.run(route: "local", hostID: hostID, id: runID)
        let configDest = AgentWorkflowNavigation.Destination.configuration(route: "local", hostID: hostID, id: definition.id)

        func makeRealDetailContent() -> AnyView {
            AnyView(
                AgentWorkflowDetailPaneView(
                    endpoints: { [endpoint] },
                    openAgent: { _, _ in },
                    navigation: nav
                )
                .environment(\.scenePhase, .active)
                .dependency(\.continuousClock, clock)
            )
        }

        // Part A: Real RunView inside WorkflowDetailPanelController suspended via REAL AppKit beginSheet/endSheet
        // and verified by advancing the injected TestClock across the 3-second polling interval.
        nav.applyNavigationImmediately(to: [.host("local"), runDest])
        controller.sync(detail: runDest, hostRoute: "local", requestToken: nav.detailPresentationRequestToken, navigation: nav, makeContent: makeRealDetailContent)
        let panel = try #require(controller.window)
        try await waitFor("Real RunView completed initial load inside floating panel") {
            box.runReads >= 1 && box.invocationReads >= 1
        }

        let parentSheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        parentSheet.isReleasedWhenClosed = false
        mainWindow.beginSheet(parentSheet) { _ in }
        try await waitFor("Real mainWindow.beginSheet suspended floating panel") {
            controller.isSuspendedForParentSheet && !controller.state.isVisible && !panel.isVisible
        }

        let readsWhileSuspendedStart = box.runReads
        let invocationsWhileSuspendedStart = box.invocationReads
        box.notification = unreadNotification
        // Advance TestClock past the 3-second polling interval while parent sheet is open.
        await clock.advance(by: .seconds(4))
        try await Task.sleep(for: .milliseconds(50))
        #expect(box.runReads == readsWhileSuspendedStart)
        #expect(box.acknowledgedEvents.isEmpty)

        // End real parent sheet -> restores same panel instance, reloads & acknowledges notification,
        // and resumes 3-second periodic polling on the injected TestClock.
        mainWindow.endSheet(parentSheet)
        try await waitFor("Real mainWindow.endSheet restored same floating panel") {
            !controller.isSuspendedForParentSheet && controller.state.isVisible && controller.window === panel
        }
        try await waitFor("Restored RunView reloaded and acknowledged completion notification") {
            box.runReads > readsWhileSuspendedStart
                && box.invocationReads > invocationsWhileSuspendedStart
                && box.acknowledgedEvents == [unreadNotification.target.eventID]
        }

        let readsAfterRestore = box.runReads
        await clock.advance(by: .seconds(4))
        try await waitFor("Restored RunView resumed 3-second periodic polling on TestClock") {
            box.runReads > readsAfterRestore
        }

        // Part B: Real AgentWorkflowStartView dirty draft + native mainWindow close -> Cancel & Confirm.
        func findTextView(_ view: NSView) -> NSTextView? {
            (view as? NSTextView) ?? view.subviews.lazy.compactMap { findTextView($0) }.first
        }
        nav.requestNavigation(to: [.host("local"), configDest], source: .userSelection)
        controller.sync(detail: configDest, hostRoute: "local", requestToken: nav.detailPresentationRequestToken, navigation: nav, makeContent: makeRealDetailContent)
        try await waitFor("Real StartView loaded inside floating panel") {
            findAX("workflow-start-confirm", in: panel) != nil
                && panel.contentView.flatMap { findTextView($0) } != nil
        }

        // Edit the live task text to create a real dirty Start draft.
        let textView = try #require(panel.contentView.flatMap { findTextView($0) })
        textView.string = "Unsaved task in integrated panel"
        textView.didChangeText()
        try await waitFor("Live StartView registered dirty activeStartDraft") {
            nav.activeStartDraft?.hasUncommittedChanges == true
        }

        // Trigger the window's native titlebar close button action (equivalent to a real
        // mouse click on the red close button: routes through AppKit -> MainWindowCloseProxy
        // -> windowShouldClose / window.close without NSButtonCell.performClick:'s highlight
        // timer calling CFRunLoopStop(CFRunLoopGetMain()) on swift-testing's CFMainExecutor).
        func triggerNativeClose(on window: NSWindow) {
            if let button = window.standardWindowButton(.closeButton), let action = button.action {
                button.sendAction(action, to: button.target)
            } else if window.delegate?.windowShouldClose?(window) ?? true {
                window.close()
            }
        }

        // Native close button must be intercepted, keeping mainWindow open and showing Discard & Close alert on panel.
        triggerNativeClose(on: mainWindow)
        #expect(spyDelegate.willCloseCalls == 0)
        #expect(nav.pendingUserNavigation?.isCloseDetail == true)
        try await waitFor("Real Discard & Close alert presented on floating panel") {
            panel.sheets.contains { findAX("Discard & Close", in: $0, attributeName: "accessibilityLabel") != nil }
        }

        // Cancel via Keep Editing -> mainWindow stays open, draft preserved.
        let keepBtn = try #require(panel.sheets.compactMap { findAX("Keep Editing", in: $0, attributeName: "accessibilityLabel") }.first)
        _ = pressAX(keepBtn)
        try await waitFor("Keep Editing dismissed alert and preserved draft") {
            panel.sheets.isEmpty && nav.pendingUserNavigation == nil && nav.activeStartDraft?.hasUncommittedChanges == true
        }
        #expect(spyDelegate.willCloseCalls == 0)

        // Native close button again -> confirm Discard & Close -> panel disposes & mainWindow actually closes once.
        triggerNativeClose(on: mainWindow)
        try await waitFor("Second Discard & Close alert presented on floating panel") {
            panel.sheets.contains { findAX("Discard & Close", in: $0, attributeName: "accessibilityLabel") != nil }
        }
        let discardBtn = try #require(panel.sheets.compactMap { findAX("Discard & Close", in: $0, attributeName: "accessibilityLabel") }.first)
        _ = pressAX(discardBtn)
        try await waitFor("Confirmed Discard & Close closed mainWindow once and cleaned panel") {
            controller.window == nil
                && spyDelegate.shouldCloseCalls == 1
                && spyDelegate.willCloseCalls == 1
                && nav.path == [.host("local")]
                && nav.activeStartDraft == nil
        }
    }

    @MainActor @Observable
    final class HostScenePhaseBox {
        var phase: ScenePhase = .active
    }

    @MainActor
    private struct HostScenePhaseWindowView: View {
        let controller: WorkflowDetailPanelController
        let phaseBox: HostScenePhaseBox

        var body: some View {
            Color.clear
                .frame(width: 200, height: 200)
                .background(
                    WorkflowDetailWindowAnchor(controller: controller)
                        .frame(width: 0, height: 0)
                )
                .environment(\.scenePhase, phaseBox.phase)
        }
    }

    @Test("Floating workflow panel forwards host scenePhase so RunView loads, polls, acknowledges completion, pauses in background, and reloads after reopen")
    func floatingPanelForwardsHostScenePhaseForRunLoadingAndReopen() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        func containsText(_ needle: String, in root: Any) -> Bool {
            var visited: Set<ObjectIdentifier> = []
            func search(_ node: Any) -> Bool {
                guard let object = node as? NSObject else { return false }
                guard visited.insert(ObjectIdentifier(object)).inserted else { return false }
                for attr in ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"] {
                    let sel = NSSelectorFromString(attr)
                    if
                        object.responds(to: sel),
                        let value = object.perform(sel)?.takeUnretainedValue() as? String,
                        value.contains(needle) {
                        return true
                    }
                }
                let childrenSel = NSSelectorFromString("accessibilityChildren")
                if
                    object.responds(to: childrenSel),
                    let children = object.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                    for child in children where search(child) {
                        return true
                    }
                }
                if let view = object as? NSView {
                    for subview in view.subviews where search(subview) {
                        return true
                    }
                }
                if let window = object as? NSWindow, let content = window.contentView {
                    return search(content)
                }
                return false
            }
            return search(root)
        }

        func waitFor(_ description: String, timeout: Duration = .seconds(2), _ condition: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline {
                    return false
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            return true
        }

        let hostID = UUID()
        let runID1 = UUID()
        let runID2 = UUID()
        let devRole = UUID()
        let entryNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole)
        let agent = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 401,
            processRuntimeID: "rt-401",
            workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%401",
            conversationID: UUID().uuidString,
            displayName: "room-a · codex",
            workingDirectory: "/Users/dev/ctrlx",
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        var definition = AgentWorkflowDefinition(
            name: "Floating Panel Run",
            hostID: hostID,
            nodes: [entryNode],
            edges: [],
            entryNodeID: entryNode.id,
            initialInput: .init(text: "Verify floating panel scenePhase")
        )
        definition.participants = [.init(agentInstanceID: devRole, name: "Developer")]
        definition.usesRoles = true
        definition.bind(agent.target, to: devRole)

        var run1 = AgentWorkflowRun(
            id: runID1,
            definition: definition,
            instances: [agent],
            createdAt: Date(timeIntervalSince1970: 1_000),
            authorizationExpiresAt: Date(timeIntervalSince1970: 4_600)
        )
        run1.status = .completed
        let notif1 = AgentWorkflowNotification(run: run1, hostID: hostID, kind: .completed)

        var run2 = AgentWorkflowRun(
            id: runID2,
            definition: definition,
            instances: [agent],
            createdAt: Date(timeIntervalSince1970: 2_000),
            authorizationExpiresAt: Date(timeIntervalSince1970: 5_600)
        )
        run2.status = .running

        @MainActor
        final class FixtureBox {
            var runReads: [UUID: Int] = [:]
            var invocationReads: [UUID: Int] = [:]
            var runDefinitionReads: [UUID: Int] = [:]
            var ackAttempts: [UUID: Int] = [:]
            var failAckForEvents: Set<UUID> = []
            var acknowledgedEvents: [UUID] = []
            var runs: [UUID: AgentWorkflowRun]
            var notifications: [UUID: AgentWorkflowNotification]

            init(runs: [UUID: AgentWorkflowRun], notifications: [UUID: AgentWorkflowNotification]) {
                self.runs = runs
                self.notifications = notifications
            }
        }
        let box = FixtureBox(runs: [runID1: run1, runID2: run2], notifications: [runID1: notif1])

        let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
            var response = AgentWorkflowResponse(hostID: hostID)
            response.supportsNotificationRead = true
            switch request.operation {
            case let .run(id):
                box.runReads[id, default: 0] += 1
                if let run = box.runs[id] {
                    var state = AgentWorkflowRunState(run, currentInstances: [agent])
                    state.notification = box.notifications[id]
                    response.run = state
                }
            case let .invocations(id, _):
                box.invocationReads[id, default: 0] += 1
                response.invocations = .init(items: [], nextOffset: nil)
            case let .runDefinition(id):
                box.runDefinitionReads[id, default: 0] += 1
                response.definition = box.runs[id]?.definition
            case let .acknowledgeNotification(ackedRunID, eventID):
                box.ackAttempts[eventID, default: 0] += 1
                if box.failAckForEvents.contains(eventID) {
                    throw AgentWorkflowError("Transient ack failure")
                }
                if box.notifications[ackedRunID]?.target.eventID == eventID {
                    box.notifications[ackedRunID]?.viewedAt = Date(timeIntervalSince1970: 1_100)
                    box.acknowledgedEvents.append(eventID)
                }
                if let run = box.runs[ackedRunID] {
                    var state = AgentWorkflowRunState(run, currentInstances: [agent])
                    state.notification = box.notifications[ackedRunID]
                    response.run = state
                }
            default:
                break
            }
            return response
        }

        let phaseBox = HostScenePhaseBox()
        let controller = WorkflowDetailPanelController()
        let mainWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_040, height: 740),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        mainWindow.isReleasedWhenClosed = false
        mainWindow.contentView = NSHostingView(rootView: HostScenePhaseWindowView(controller: controller, phaseBox: phaseBox))
        mainWindow.orderBack(nil)
        defer {
            controller.disposePanel(restoreFocus: false)
            mainWindow.close()
        }

        let attached = try await waitFor("WorkflowDetailWindowAnchor attached to mainWindow") {
            controller.attachedParentWindow === mainWindow
        }
        try #require(attached, "WorkflowDetailWindowAnchor did not attach to mainWindow")

        let clock = TestClock()
        let nav = AgentWorkflowNavigation()
        let runDest1 = AgentWorkflowNavigation.Destination.run(route: "local", hostID: hostID, id: runID1)
        let runDest2 = AgentWorkflowNavigation.Destination.run(route: "local", hostID: hostID, id: runID2)

        // Mirrors production MainView.syncWorkflowDetailPanel: NO hardcoded `.environment(\.scenePhase, .active)`!
        func makeProductionLikeContent() -> AnyView {
            AnyView(
                AgentWorkflowDetailPaneView(
                    endpoints: { [endpoint] },
                    openAgent: { _, _ in },
                    navigation: nav
                )
                .dependency(\.continuousClock, clock)
            )
        }

        nav.applyNavigationImmediately(to: [.host("local"), runDest1])
        controller.sync(
            detail: runDest1,
            hostRoute: "local",
            requestToken: nav.detailPresentationRequestToken,
            navigation: nav,
            makeContent: makeProductionLikeContent
        )
        let panel1 = try #require(controller.window)

        // Initial task always loads (does not gate on scenePhase), matching the reported symptom.
        let initialTaskLoaded = try await waitFor("Initial task loaded inside floating panel") {
            box.runDefinitionReads[runID1, default: 0] >= 1
        }
        try #require(initialTaskLoaded, "Expected AgentWorkflowRunTaskView to load initial task")

        // The run itself must also load automatically (not stay stuck on "Loading workflow…") and acknowledge completion.
        let run1Loaded = try await waitFor("RunView automatically loaded inside floating panel without hardcoded scenePhase") {
            box.runReads[runID1, default: 0] >= 1
                && box.invocationReads[runID1, default: 0] >= 1
                && box.acknowledgedEvents == [notif1.target.eventID]
                && !containsText("Loading workflow…", in: panel1)
        }
        try #require(run1Loaded, "RunView stayed stuck on Loading workflow… (runReads=\(box.runReads[runID1, default: 0]), runDefinitionReads=\(box.runDefinitionReads[runID1, default: 0]))")

        // Periodic 3-second polling runs while host scenePhase is .active.
        let readsBeforePoll = box.runReads[runID1, default: 0]
        await clock.advance(by: .seconds(4))
        let polledActive = try await waitFor("RunView polled on TestClock while host scenePhase is .active") {
            box.runReads[runID1, default: 0] > readsBeforePoll
        }
        try #require(polledActive, "RunView did not poll while active")

        // Deliver a second unread notification while STILL active and fail its initial ack so
        // RunView holds `viewedAt == nil` in state and enters its 3-second retry sleep on `clock`.
        let notifAfterBackground = AgentWorkflowNotification(run: run1, hostID: hostID, kind: .completed)
        box.notifications[runID1] = notifAfterBackground
        box.failAckForEvents.insert(notifAfterBackground.target.eventID)
        await clock.advance(by: .seconds(4))
        let initialAckAttempted = try await waitFor("RunView loaded second unread notification and attempted initial ack while active") {
            box.ackAttempts[notifAfterBackground.target.eventID, default: 0] >= 1
                && !box.acknowledgedEvents.contains(notifAfterBackground.target.eventID)
        }
        try #require(initialAckAttempted, "Expected initial failed ack attempt before moving to background")

        // Host scenePhase -> .background pauses polling AND cancels pending notification ack retries without disposing panel.
        phaseBox.phase = .background
        let enteredBackground = try await waitFor("Controller observed host scenePhase == .background") {
            controller.state.scenePhase == .background
        }
        try #require(enteredBackground, "Controller did not observe .background scenePhase")
        box.failAckForEvents.remove(notifAfterBackground.target.eventID)
        let readsWhileBackground = box.runReads[runID1, default: 0]
        let ackAttemptsWhileBackground = box.ackAttempts[notifAfterBackground.target.eventID, default: 0]
        await clock.advance(by: .seconds(4))
        try await Task.sleep(for: .milliseconds(50))
        #expect(box.runReads[runID1, default: 0] == readsWhileBackground)
        #expect(box.ackAttempts[notifAfterBackground.target.eventID, default: 0] == ackAttemptsWhileBackground)
        #expect(!box.acknowledgedEvents.contains(notifAfterBackground.target.eventID))
        #expect(controller.window === panel1)

        // Host scenePhase -> .active resumes polling & retries/acknowledges the unread notification on the same panel.
        phaseBox.phase = .active
        let resumedActive = try await waitFor("RunView resumed polling and acknowledged notification when host scenePhase returned to .active") {
            controller.state.scenePhase == .active
                && box.runReads[runID1, default: 0] > readsWhileBackground
                && box.acknowledgedEvents.contains(notifAfterBackground.target.eventID)
                && controller.window === panel1
        }
        try #require(resumedActive, "RunView did not resume after host scenePhase returned to .active")

        // Parent sheet suspension (isVisible = false) still pauses polling even while host scenePhase == .active.
        controller.handleParentWillBeginSheet()
        let suspendedForSheet = try await waitFor("Controller hid floating panel for parent sheet") {
            !controller.state.isVisible
        }
        try #require(suspendedForSheet, "Controller did not mark panel hidden for parent sheet")
        let readsWhileSheetSuspended = box.runReads[runID1, default: 0]
        await clock.advance(by: .seconds(4))
        try await Task.sleep(for: .milliseconds(50))
        #expect(box.runReads[runID1, default: 0] == readsWhileSheetSuspended)
        controller.handleParentDidEndSheet()
        let resumedAfterSheet = try await waitFor("RunView resumed polling after parent sheet ended") {
            box.runReads[runID1, default: 0] > readsWhileSheetSuspended
        }
        try #require(resumedAfterSheet, "RunView did not resume after parent sheet ended")

        // Closing and reopening a second run while host scenePhase remains .active must still load automatically.
        controller.requestClose()
        #expect(controller.window == nil)
        nav.applyNavigationImmediately(to: [.host("local"), runDest2])
        controller.sync(
            detail: runDest2,
            hostRoute: "local",
            requestToken: nav.detailPresentationRequestToken,
            navigation: nav,
            makeContent: makeProductionLikeContent
        )
        let panel2 = try #require(controller.window)
        let run2Loaded = try await waitFor("Second reopened RunView automatically loaded while host scenePhase remained .active") {
            box.runReads[runID2, default: 0] >= 1
                && box.invocationReads[runID2, default: 0] >= 1
                && !containsText("Loading workflow…", in: panel2)
        }
        try #require(run2Loaded, "Reopened RunView stayed stuck on Loading workflow…")
    }

    @MainActor @Observable
    final class PanelVoiceDraftBox {
        var text = "Initial"
    }

    @MainActor
    private struct PanelVoiceHarnessView: View {
        @Bindable var box: PanelVoiceDraftBox
        let voice: VoiceInputController

        var body: some View {
            AgentWorkflowTaskInput(
                title: "Task for this run",
                text: $box.text,
                ids: [],
                attachments: [:],
                add: { },
                photos: { },
                canAddPhotos: false,
                receive: { _ in },
                remove: { _ in },
                progress: nil,
                error: nil,
                voice: voice
            )
            .padding()
        }
    }

    final private class PanelMockVoiceRecorder: VoiceInputRecognitionSession {
        var result: CheckedContinuation<VoiceRecognitionResult, Never>?
        var cancelled = false

        func start(
            localeIdentifier _: String,
            canStart: @escaping @MainActor @Sendable () -> Bool,
            onFailure _: @escaping @MainActor @Sendable (String) -> Void,
            onUpdate: @escaping @MainActor @Sendable (String) -> Void
        ) async throws {
            guard canStart() else { throw VoiceInputStartError.targetChanged }
            onUpdate("panel draft")
        }

        func finish(onStage _: (VoiceInputStage) -> Void) async throws -> VoiceRecognitionResult {
            await withCheckedContinuation { result = $0 }
        }

        func cancel() async {
            cancelled = true
        }
    }

    @Test("Hiding floating workflow panel behind a parent sheet cancels Quick Start voice recording, releases microphone ownership, and pauses AgentList polling")
    func floatingPanelParentSheetCancelsVoiceAndPausesAgentListPolling() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        func findAX(_ identifier: String, in root: Any) -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func search(_ node: Any) -> NSObject? {
                guard let object = node as? NSObject else { return nil }
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                let idSel = NSSelectorFromString("accessibilityIdentifier")
                if
                    object.responds(to: idSel),
                    let value = object.perform(idSel)?.takeUnretainedValue() as? String,
                    value == identifier {
                    return object
                }
                let childrenSel = NSSelectorFromString("accessibilityChildren")
                if
                    object.responds(to: childrenSel),
                    let children = object.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                    for child in children {
                        if let match = search(child) {
                            return match
                        }
                    }
                }
                if let view = object as? NSView {
                    for subview in view.subviews {
                        if let match = search(subview) {
                            return match
                        }
                    }
                }
                if let window = object as? NSWindow, let content = window.contentView {
                    return search(content)
                }
                return nil
            }
            return search(root)
        }

        func pressAX(_ node: NSObject) -> Bool {
            let sel = NSSelectorFromString("accessibilityPerformPress")
            guard node.responds(to: sel) else { return false }
            _ = node.perform(sel)
            return true
        }

        func isAXEnabled(_ object: NSObject?) -> Bool {
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            guard let object, let method = object.method(for: selector) else { return false }
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }

        func waitFor(_ description: String, timeout: Duration = .seconds(2), _ condition: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline {
                    return false
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            return true
        }

        let phaseBox = HostScenePhaseBox()
        let controller = WorkflowDetailPanelController()
        let mainWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_040, height: 740),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        mainWindow.isReleasedWhenClosed = false
        mainWindow.contentView = NSHostingView(rootView: HostScenePhaseWindowView(controller: controller, phaseBox: phaseBox))
        mainWindow.orderBack(nil)
        defer {
            controller.disposePanel(restoreFocus: false)
            mainWindow.close()
        }

        let attached = try await waitFor("WorkflowDetailWindowAnchor attached to mainWindow") {
            controller.attachedParentWindow === mainWindow && controller.state.scenePhase == .active
        }
        try #require(attached, "WorkflowDetailWindowAnchor did not attach with .active scenePhase")

        let hostID = UUID()
        let pane = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let nav = AgentWorkflowNavigation()

        // Part A: Real WorkflowDetailPanelController hiding for parent sheet cancels Quick Start voice recording and releases mic ownership.
        if #available(macOS 26, *) {
            let first = PanelMockVoiceRecorder()
            let second = PanelMockVoiceRecorder()
            var queue = [first, second]
            let ownership = VoiceInputRecordingOwnership()
            let draftBox = PanelVoiceDraftBox()

            func canAcquireMicrophone() -> Bool {
                guard let lease = ownership.acquire() else { return false }
                ownership.release(lease)
                return true
            }

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[VoiceInputAuthorization.self] = .init(speech: { .authorized }, microphone: { true })
            } operation: {
                let voice = VoiceInputController(
                    ownership: ownership,
                    makeSession: { _, _ in queue.removeFirst() },
                    correct: { result, _, _, _, _ in .init(text: result.bestAvailableTranscript, outcome: .accepted) }
                )
                let configDest = AgentWorkflowNavigation.Destination.configuration(route: "local", hostID: hostID, id: UUID())
                nav.applyNavigationImmediately(to: [.host("local"), configDest])
                controller.sync(
                    detail: configDest,
                    hostRoute: "local",
                    requestToken: nav.detailPresentationRequestToken,
                    navigation: nav
                ) {
                    AnyView(PanelVoiceHarnessView(box: draftBox, voice: voice))
                }
                let panel = try #require(controller.window)
                let buttonReady = try await waitFor("Voice button mounted in floating panel") {
                    findAX("workflow-task-voice-input", in: panel) != nil
                }
                try #require(buttonReady)
                let button = try #require(findAX("workflow-task-voice-input", in: panel))
                #expect(pressAX(button))
                let recordingStarted = try await waitFor("Voice recording active in floating panel") {
                    voice.phase == .recording && !canAcquireMicrophone()
                }
                try #require(recordingStarted, "Voice recording did not start in floating panel")

                controller.handleParentWillBeginSheet()
                let cancelledOnSheet = try await waitFor("Parent sheet hides floating panel, cancels recording, and releases microphone") {
                    !controller.state.isVisible
                        && controller.state.scenePhase == .active
                        && voice.phase == .idle
                        && first.cancelled
                        && canAcquireMicrophone()
                }
                try #require(cancelledOnSheet, "Hiding floating panel behind parent sheet did not cancel recording and release microphone")
                #expect(draftBox.text == "Initial")

                // Ending parent sheet restores normal dictation in the same floating panel.
                controller.handleParentDidEndSheet()
                let restoredVisible = try await waitFor("Floating panel visible and voice button re-enabled after parent sheet ended") {
                    controller.state.isVisible && isAXEnabled(findAX("workflow-task-voice-input", in: panel))
                }
                try #require(restoredVisible)
                let restoredButton = try #require(findAX("workflow-task-voice-input", in: panel))
                #expect(pressAX(restoredButton))
                let secondStarted = try await waitFor("Second recording started after sheet ended") {
                    voice.phase == .recording
                }
                try #require(secondStarted)
                #expect(pressAX(restoredButton))
                let secondFinalizing = try await waitFor("Second recording finalizing") {
                    second.result != nil
                }
                try #require(secondFinalizing)
                second.result?.resume(returning: .init(primaryTranscript: "after sheet"))
                second.result = nil
                let secondDelivered = try await waitFor("Second recording delivered transcript") {
                    draftBox.text == "Initial after sheet" && voice.phase == .idle && canAcquireMicrophone()
                }
                try #require(secondDelivered)
            }
            controller.disposePanel(restoreFocus: false)
        }

        // Part B: Sibling AgentWorkflowAgentListView inside floating panel pauses 5-second polling when hidden behind parent sheet.
        @MainActor
        final class OverviewCounter {
            var reads = 0
        }
        let overviewCounter = OverviewCounter()
        let clock = TestClock()
        let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
            var response = AgentWorkflowResponse(hostID: hostID)
            switch request.operation {
            case .definitions:
                overviewCounter.reads += 1
                response.definitions = .init(items: [], nextOffset: nil)
            case .runs:
                response.runs = .init(items: [], nextOffset: nil)
            default:
                break
            }
            return response
        }
        let agentDest = AgentWorkflowNavigation.Destination.agent(route: "local", pane: pane)
        nav.applyNavigationImmediately(to: [.host("local"), agentDest])
        controller.sync(
            detail: agentDest,
            hostRoute: "local",
            requestToken: nav.detailPresentationRequestToken,
            navigation: nav
        ) {
            AnyView(
                AgentWorkflowDetailPaneView(
                    endpoints: { [endpoint] },
                    openAgent: { _, _ in },
                    navigation: nav
                )
                .dependency(\.continuousClock, clock)
            )
        }
        let initialOverviewLoaded = try await waitFor("AgentWorkflowAgentListView loaded inside floating panel") {
            overviewCounter.reads >= 1
        }
        try #require(initialOverviewLoaded, "AgentWorkflowAgentListView did not load inside floating panel")

        let readsBeforeActivePoll = overviewCounter.reads
        await clock.advance(by: .seconds(6))
        let polledWhileVisible = try await waitFor("AgentWorkflowAgentListView polled while visible") {
            overviewCounter.reads > readsBeforeActivePoll
        }
        try #require(polledWhileVisible, "AgentWorkflowAgentListView did not poll while visible")

        controller.handleParentWillBeginSheet()
        let hiddenForSheet = try await waitFor("Floating panel hidden for parent sheet") {
            !controller.state.isVisible && controller.state.scenePhase == .active
        }
        try #require(hiddenForSheet)
        let readsWhileHidden = overviewCounter.reads
        await clock.advance(by: .seconds(6))
        try await Task.sleep(for: .milliseconds(50))
        #expect(overviewCounter.reads == readsWhileHidden)

        controller.handleParentDidEndSheet()
        let resumedPolling = try await waitFor("AgentWorkflowAgentListView resumed after parent sheet ended") {
            controller.state.isVisible && overviewCounter.reads > readsWhileHidden
        }
        try #require(resumedPolling, "AgentWorkflowAgentListView did not resume after parent sheet ended")
    }
}
