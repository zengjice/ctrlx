import AppKit
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct MainSidebarWorkflowsTests {
    @Test("Main window and standalone Workflows window keep independent navigation state and queue notifications on dirty drafts")
    func dualWindowWorkflowNavigationIsolation() {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            let hostID = UUID()
            let defA = UUID()
            let runID = UUID()
            var openCalls = 0
            coordinator.openWorkflowsAction = { openCalls += 1 }

            coordinator.standaloneWorkflowNavigation.applyNavigationImmediately(to: [.host("remote-host")])
            coordinator.workflowNavigation.applyNavigationImmediately(to: [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
            coordinator.workflowNavigation.activeStartDraft = .init(
                route: "local",
                hostID: hostID,
                definitionID: defA,
                hasUncommittedChanges: true,
                hasUnconfirmedStart: false
            )

            // Incoming workflow notification routes to main window Workflows tab and queues while draft is dirty.
            coordinator.openMainWorkflows(
                path: [.host("local"), .run(route: "local", hostID: hostID, id: runID)],
                source: .externalNotification
            )
            #expect(coordinator.mainSidebarTab == .workflows)
            #expect(openCalls == 1)
            #expect(coordinator.workflowNavigation.path == [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
            #expect(coordinator.workflowNavigation.queuedExternalNavigation?.path == [.host("local"), .run(route: "local", hostID: hostID, id: runID)])

            // Standalone window navigation state is completely untouched.
            #expect(coordinator.standaloneWorkflowNavigation.path == [.host("remote-host")])
            #expect(coordinator.standaloneWorkflowNavigation.queuedExternalNavigation == nil)

            // Round 4 #4-1 sibling: main and standalone windows share unconfirmed start idempotency
            // without sharing editable navigation paths.
            #expect(coordinator.workflowNavigation.unconfirmedStartStore === coordinator.standaloneWorkflowNavigation.unconfirmedStartStore)
            let sharedKey = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: defA)
            let reqID = UUID()
            coordinator.workflowNavigation.storeStartDraft(
                .init(
                    input: .init(text: "Timed out in main"), attachments: [:], importedIDs: [],
                    roleTargets: nil, roleLaunchSpecs: nil, modifiedRoleIDs: [], unfilledRoleIDs: [],
                    selectedRoomID: nil, roomFillNotice: nil, roomFillUnavailableEngineNotice: nil,
                    expiresAt: Date().addingTimeInterval(3_600),
                    pendingStart: .start(definitionID: defA, expectedRevision: 1, requestID: reqID, authorizationExpiresAt: Date().addingTimeInterval(3_600))
                ),
                for: sharedKey
            )
            #expect(coordinator.standaloneWorkflowNavigation.storedStartDraft(for: sharedKey)?.pendingStartRequestID == reqID)
            coordinator.standaloneWorkflowNavigation.markStartRequestResolved(reqID, for: sharedKey)
            #expect(coordinator.workflowNavigation.storedStartDraft(for: sharedKey) == nil)

            // Finding #14: Invoking `openMainWorkflows(route: nil)` (as detached terminal Cmd-Shift-W does
            // when a draft path is already active) re-opens/activates the main window without clobbering the draft.
            coordinator.mainSidebarTab = .rooms
            coordinator.openMainWorkflows(route: nil, source: .userSelection)
            #expect(coordinator.mainSidebarTab == .workflows)
            #expect(openCalls == 2)
            #expect(coordinator.workflowNavigation.path == [.host("local"), .configuration(route: "local", hostID: hostID, id: defA)])
        }
    }

    @Test("Hiding the Room workspace resigns terminal focus and blocks keyboard interception, split clicks, and tab swipes")
    func hiddenRoomWorkspaceIsolatesTerminalFocusAndInputMonitors() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        window.contentView = container
        defer { window.close() }

        let terminal = InteractiveTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        var rawInputs: [Data] = []
        terminal.onRawInput = { rawInputs.append($0) }
        container.addSubview(terminal)
        #expect(terminal.focusTerminal())
        #expect(window.firstResponder === terminal.terminalView)

        // Switching main window sidebar to Workflows hides the mounted terminal via setTerminalHidden(true).
        terminal.setTerminalHidden(true, deferInViewUpdate: false)
        #expect(terminal.isEffectivelyHidden)
        #expect(terminal.isHidden)
        #expect(window.firstResponder !== terminal.terminalView)

        let keyEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "c",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: 8
        ))
        #expect(!terminal.interceptTerminalKeyDown(keyEvent))
        #expect(!terminal.performKeyEquivalent(with: keyEvent))
        #expect(rawInputs.isEmpty)

        // Split focus monitor ignores clicks when disabled (Room workspace hidden).
        let splitFocus = WorkbenchSplitFocusView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let tabs = RoomFileTabsState()
        tabs.rightSide = [.window("@2")]
        tabs.splitRatio = 0.5
        splitFocus.tabs = tabs
        splitFocus.isEnabled = false
        var interactions = 0
        splitFocus.onInteraction = { interactions += 1 }
        container.addSubview(splitFocus)
        defer { splitFocus.stop() }

        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 800, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        splitFocus.record(click)
        #expect(!tabs.isRightPaneFocused)
        #expect(interactions == 0)

        // Tab swipe monitor resets and ignores events when disabled (Room workspace hidden).
        let swipe = WorkbenchTabSwipeView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        swipe.tabs = tabs
        swipe.isEnabled = false
        var swiped = false
        swipe.onSwipe = { _, _ in swiped = true }
        container.addSubview(swipe)
        defer { swipe.stop() }
        #expect(!swiped)

        // Finding #1: Main window toolbar & close-tab actions are gated off on Workflows tab,
        // while remaining enabled in Rooms tab and detached terminal windows.
        #expect(!MainView.allowsRoomWorkspaceActions(hasDetachedWorkspace: false, mainSidebarTab: .workflows))
        #expect(MainView.allowsRoomWorkspaceActions(hasDetachedWorkspace: false, mainSidebarTab: .rooms))
        #expect(MainView.allowsRoomWorkspaceActions(hasDetachedWorkspace: true, mainSidebarTab: .workflows))
    }
}
