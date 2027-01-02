#if os(iOS)
    import CryptoKit
    import CtrlxCommon
    import CtrlxEncryption
    import CtrlxNetworking
    import Dependencies
    import Observation
    import SwiftTerm
    import SwiftUI
    import UIKit
    import XCTest
    @testable import CtrlxFeature

    /// Verifies the production `IOSRootTabShell` against a real UIKit `UITabBarController`
    /// and `UINavigationController` across direct room-row tap (`NavigationLink`),
    /// keyboard collapse/re-expand, destination replacement, launch recovery, cross-tab
    /// switching, disconnect/reconnect, `Room Unavailable` fallback, and interactive-pop
    /// cancellation / stale-callback protection.
    @MainActor
    final class IOSRoomTabBarVisibilityTests: XCTestCase {
        func testDirectRoomRowTapKeyboardToggleSwapAndCrossTabHideAndRestoreTabBar() async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[IOSWorkspaceRecoveryStore.self] = .inMemory()
            } operation: {
                let fixture = try await TabBarFixture(connectedAgentWorkspace: true)
                let (window, hasAppWindowScene) = makeWindow(fixture)
                defer {
                    window.endEditing(true)
                    window.isHidden = true
                }

                let tabBarController = try await waitForTabBarController(in: window)
                let navController = try await waitForNavigationController(in: tabBarController)
                try await waitUntil("Root Rooms list settled", in: window) {
                    navController.transitionCoordinator == nil && navController.viewControllers.count == 1
                }

                // Working path: root Rooms list displays the visible, hittable tab bar with active badge.
                XCTAssertNotNil(fixture.connectionManager.connection(for: "host-1"))
                XCTAssertNotNil(fixture.fileWorkspaces.workspace(hostID: "host-1", sessionName: "ux"))
                XCTAssertNotNil(fixture.fileWorkspaces.workspace(hostID: "host-1", sessionName: "other"))
                XCTAssertGreaterThan(fixture.workflowBadgeCount, 0)
                XCTAssertEqual(tabBarController.tabBar.items?.last?.badgeValue, "\(fixture.workflowBadgeCount)")
                let rootTabBarCenter = assertTabBarVisibleAndHittable(tabBarController, in: window)

                // Exercise List selection push path inside headless xctest (full AX-identifier
                // `.tap()` on `room-row-host-1-ux` is verified in foreground `CtrlxUITests`).
                try await selectUXRoomRowInList(in: window)
                let uxTerminal = try await waitForConnectedAgentRoom(
                    "Connected Agent room ux mounted via direct row tap",
                    expectedPrompt: "ux dev agent prompt",
                    hasAppWindowScene: hasAppWindowScene,
                    tabBarController: tabBarController,
                    navController: navController,
                    in: window
                )
                assertTabBarHiddenAndNotHittable(
                    tabBarController,
                    in: window,
                    priorVisibleTabBarCenter: rootTabBarCenter
                )

                // Expanding and re-collapsing the software keyboard keeps the tab bar hidden
                // and preserves the transparent hiddenKeyboardView + CtrlxTerminalAccessory.
                uxTerminal.updateInput(isEnabled: true, keyboardRequested: true)
                try await waitUntil("Software keyboard expanded", in: window) {
                    uxTerminal.keyboardRequested && uxTerminal.inputView == nil
                }
                assertTabBarHiddenAndNotHittable(
                    tabBarController,
                    in: window,
                    priorVisibleTabBarCenter: rootTabBarCenter
                )

                uxTerminal.updateInput(isEnabled: true, keyboardRequested: false)
                try await waitUntil("Software keyboard re-collapsed to shortcut accessory", in: window) {
                    uxTerminal.inputEnabled
                        && !uxTerminal.keyboardRequested
                        && uxTerminal.inputView?.backgroundColor == .clear
                        && uxTerminal.inputAccessoryView is CtrlxTerminalAccessory
                }
                assertTabBarHiddenAndNotHittable(
                    tabBarController,
                    in: window,
                    priorVisibleTabBarCenter: rootTabBarCenter
                )

                // Replacing destination (e.g. onMoved / .id(destination) swap) must mount
                // the replacement room (`other`) and keep the root tab bar hidden.
                let movedRoom = try XCTUnwrap(fixture.otherRoomDestination)
                fixture.roomsNavigationPath = NavigationPath([movedRoom])
                _ = try await waitForConnectedAgentRoom(
                    "Replaced Agent room other mounted",
                    expectedPrompt: "other room prompt",
                    stalePrompt: "ux dev agent prompt",
                    hasAppWindowScene: hasAppWindowScene,
                    tabBarController: tabBarController,
                    navController: navController,
                    in: window
                )
                assertTabBarHiddenAndNotHittable(
                    tabBarController,
                    in: window,
                    priorVisibleTabBarCenter: rootTabBarCenter
                )

                // Switching to Workflows tab restores the visible, hittable native tab bar.
                fixture.selectedTab = .workflows
                try await waitUntil("Switched to Workflows tab", in: window) {
                    tabBarController.selectedIndex == 1 && !tabBarController.isTabBarHidden
                }
                _ = assertTabBarVisibleAndHittable(tabBarController, in: window)

                // Cross-tab jump back into `ux` replaces `other` and hides the tab bar again.
                let uxRoom = try XCTUnwrap(fixture.uxRoomDestination)
                fixture.roomsNavigationPath = NavigationPath([uxRoom])
                fixture.selectedTab = .rooms
                _ = try await waitForConnectedAgentRoom(
                    "Cross-tab return to Agent room ux mounted",
                    expectedPrompt: "ux dev agent prompt",
                    stalePrompt: "other room prompt",
                    hasAppWindowScene: hasAppWindowScene,
                    tabBarController: tabBarController,
                    navController: navController,
                    in: window
                )
                assertTabBarHiddenAndNotHittable(
                    tabBarController,
                    in: window,
                    priorVisibleTabBarCenter: rootTabBarCenter
                )

                // Host disconnect inside a pushed room transitions to Room Unavailable while
                // keeping the tab bar hidden, and reconnect restores the terminal with tab bar still hidden.
                fixture.simulateDisconnect()
                try await waitUntil("Disconnected room shows unavailable state", in: window) {
                    navController.transitionCoordinator == nil
                        && navController.viewControllers.count == 2
                        && self.findInteractiveTerminalView(in: window) == nil
                }
                assertTabBarHiddenAndNotHittable(
                    tabBarController,
                    in: window,
                    priorVisibleTabBarCenter: rootTabBarCenter
                )

                fixture.simulateReconnect()
                _ = try await waitForConnectedAgentRoom(
                    "Reconnected Agent room ux restored",
                    expectedPrompt: "ux dev agent prompt",
                    hasAppWindowScene: hasAppWindowScene,
                    tabBarController: tabBarController,
                    navController: navController,
                    in: window
                )
                assertTabBarHiddenAndNotHittable(
                    tabBarController,
                    in: window,
                    priorVisibleTabBarCenter: rootTabBarCenter
                )

                // Popping back to RoomListView restores the visible, hittable tab bar with badge.
                fixture.roomsNavigationPath = NavigationPath()
                try await waitUntil("Popped back to Rooms list", in: window) {
                    navController.transitionCoordinator == nil
                        && navController.viewControllers.count == 1
                        && !tabBarController.isTabBarHidden
                }
                XCTAssertEqual(tabBarController.tabBar.items?.last?.badgeValue, "\(fixture.workflowBadgeCount)")
                _ = assertTabBarVisibleAndHittable(tabBarController, in: window)
            }
        }

        func testLaunchRecoveryAutoPushHidesRootTabBar() async throws {
            let recoveryStore = IOSWorkspaceRecoveryStore.inMemory()
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[IOSWorkspaceRecoveryStore.self] = recoveryStore
            } operation: {
                let fixture = try await TabBarFixture(connectedAgentWorkspace: true)
                let uxReference = try XCTUnwrap(fixture.uxRoomDestination?.reference)
                var snapshot = IOSWorkspaceRecoverySnapshot()
                snapshot.selectedSession = uxReference
                snapshot.sessions = [.init(reference: uxReference, name: "ux")]
                try await recoveryStore.save(snapshot)
                await fixture.fileWorkspaces.prepareRecovery()

                let (window, hasAppWindowScene) = makeWindow(fixture)
                defer {
                    window.endEditing(true)
                    window.isHidden = true
                }

                let tabBarController = try await waitForTabBarController(in: window)
                let navController = try await waitForNavigationController(in: tabBarController)
                _ = try await waitForConnectedAgentRoom(
                    "Launch recovery auto-pushed ux room",
                    expectedPrompt: "ux dev agent prompt",
                    hasAppWindowScene: hasAppWindowScene,
                    tabBarController: tabBarController,
                    navController: navController,
                    in: window
                )
                assertTabBarHiddenAndNotHittable(
                    tabBarController,
                    in: window,
                    priorVisibleTabBarCenter: CGPoint(x: window.bounds.midX, y: window.bounds.maxY - 41)
                )

                // Popping back to root Rooms list restores the tab bar cleanly.
                fixture.roomsNavigationPath = NavigationPath()
                try await waitUntil("Popped back from recovered room", in: window) {
                    navController.transitionCoordinator == nil
                        && navController.viewControllers.count == 1
                        && !tabBarController.isTabBarHidden
                }
                _ = assertTabBarVisibleAndHittable(tabBarController, in: window)
            }
        }

        func testRoomUnavailableFallbackHidesRootTabBarAndRestoresOnPop() async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[IOSWorkspaceRecoveryStore.self] = .inMemory()
            } operation: {
                let fixture = try await TabBarFixture(connectedAgentWorkspace: false)
                let (window, _) = makeWindow(fixture)
                defer { window.isHidden = true }

                let tabBarController = try await waitForTabBarController(in: window)
                let navController = try await waitForNavigationController(in: tabBarController)
                try await waitUntil("Root Rooms list settled", in: window) {
                    navController.transitionCoordinator == nil && navController.viewControllers.count == 1
                }
                let rootTabBarCenter = assertTabBarVisibleAndHittable(tabBarController, in: window)

                fixture.roomsNavigationPath = NavigationPath([RoomNavigation(sessionName: "missing", hostId: "missing-host")])
                try await waitUntil("Room Unavailable pushed", in: window) {
                    navController.transitionCoordinator == nil
                        && navController.viewControllers.count == 2
                        && tabBarController.isTabBarHidden
                }
                XCTAssertNil(findInteractiveTerminalView(in: window))
                assertTabBarHiddenAndNotHittable(
                    tabBarController,
                    in: window,
                    priorVisibleTabBarCenter: rootTabBarCenter
                )

                fixture.roomsNavigationPath = NavigationPath()
                try await waitUntil("Popped back from Room Unavailable", in: window) {
                    navController.transitionCoordinator == nil
                        && navController.viewControllers.count == 1
                        && !tabBarController.isTabBarHidden
                }
                _ = assertTabBarVisibleAndHittable(tabBarController, in: window)
            }
        }

        func testBridgeHandlesCancelledInteractivePopStaleCompletionAndMultiWindowIsolation() async {
            let primaryTabBar = CountingTabBarController()
            let secondaryTabBar = CountingTabBarController()
            let primaryNav = UINavigationController(rootViewController: UIViewController())
            primaryTabBar.viewControllers = [primaryNav]
            secondaryTabBar.viewControllers = [UINavigationController(rootViewController: UIViewController())]

            let bridge = IOSRootTabBarVisibilityBridge.Controller(shouldHideTabBar: true)
            primaryNav.topViewController?.addChild(bridge)
            primaryNav.topViewController?.view.addSubview(bridge.view)
            bridge.didMove(toParent: primaryNav.topViewController)

            XCTAssertTrue(primaryTabBar.isTabBarHidden)
            XCTAssertFalse(secondaryTabBar.isTabBarHidden, "Bridge must only mutate its owning window's UITabBarController")
            let initialCalls = primaryTabBar.setHiddenCallCount
            XCTAssertEqual(initialCalls, 1)

            // Idempotent repeated desired state must not invoke redundant transitions.
            bridge.updateDesiredHidden(true, animated: true)
            await Task.yield()
            XCTAssertEqual(primaryTabBar.setHiddenCallCount, initialCalls)

            // Cancelled interactive swipe-back: UIKit temporarily reveals the tab bar mid-drag,
            // then cancels. Bridge must re-hide immediately without touching the other window.
            primaryTabBar.setTabBarHidden(false, animated: false)
            XCTAssertFalse(primaryTabBar.isTabBarHidden)
            bridge.handleTransitionInteractionChange(isCancelled: true)
            XCTAssertTrue(primaryTabBar.isTabBarHidden)
            XCTAssertFalse(secondaryTabBar.isTabBarHidden)

            // Stale transition completion: user jumped to Workflows (`shouldHideTabBar = false`)
            // before an earlier push/pop completion fired. Completion must re-read latest state.
            bridge.updateDesiredHidden(false, animated: false)
            await Task.yield()
            XCTAssertFalse(primaryTabBar.isTabBarHidden)
            bridge.handleTransitionCompletion()
            XCTAssertFalse(primaryTabBar.isTabBarHidden)
        }

        // MARK: - Strict Tab Bar Assertions

        private func assertTabBarHiddenAndNotHittable(
            _ tabBarController: UITabBarController,
            in window: UIWindow,
            priorVisibleTabBarCenter: CGPoint,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            window.layoutIfNeeded()
            let tabBar = tabBarController.tabBar
            let frameInWindow = tabBar.convert(tabBar.bounds, to: window)
            let isVisiblyDisplayed = !tabBar.isHidden
                && tabBar.alpha > 0.01
                && tabBar.window === window
                && frameInWindow.height > 0
                && window.bounds.intersects(frameInWindow)

            XCTAssertTrue(
                tabBarController.isTabBarHidden,
                "Owning UITabBarController must report isTabBarHidden == true inside RoomWorkspaceDestination",
                file: file,
                line: line
            )
            XCTAssertFalse(
                isVisiblyDisplayed,
                "Root Rooms / Workflows tab bar must not remain visually displayed inside RoomWorkspaceDestination (frame=\(frameInWindow), isHidden=\(tabBar.isHidden), alpha=\(tabBar.alpha))",
                file: file,
                line: line
            )

            let probes = [
                priorVisibleTabBarCenter,
                CGPoint(x: window.bounds.midX, y: window.bounds.maxY - 28),
            ]
            for probe in probes {
                let hit = window.hitTest(probe, with: nil)
                XCTAssertFalse(
                    hit?.isDescendant(of: tabBar) == true,
                    "Bottom-edge touch at \(probe) inside RoomWorkspaceDestination must not hit UITabBar",
                    file: file,
                    line: line
                )
            }
        }

        private func assertTabBarVisibleAndHittable(
            _ tabBarController: UITabBarController,
            in window: UIWindow,
            file: StaticString = #filePath,
            line: UInt = #line
        ) -> CGPoint {
            window.layoutIfNeeded()
            let tabBar = tabBarController.tabBar
            let frameInWindow = tabBar.convert(tabBar.bounds, to: window)
            XCTAssertFalse(tabBarController.isTabBarHidden, "Root tab bar controller must not be hidden", file: file, line: line)
            XCTAssertFalse(tabBar.isHidden, "Root tab bar must be visible", file: file, line: line)
            XCTAssertGreaterThan(tabBar.alpha, 0.9, "Root tab bar must be opaque/visible", file: file, line: line)
            XCTAssertTrue(tabBar.window === window, "Root tab bar must be attached to window", file: file, line: line)
            XCTAssertGreaterThan(frameInWindow.height, 0, "Root tab bar must have non-zero height", file: file, line: line)
            XCTAssertTrue(window.bounds.intersects(frameInWindow), "Root tab bar must lie within window bounds", file: file, line: line)
            XCTAssertTrue(tabBar.isUserInteractionEnabled, "Root tab bar must accept touches", file: file, line: line)

            let center = CGPoint(x: frameInWindow.midX, y: frameInWindow.midY)
            let hit = window.hitTest(center, with: nil)
            XCTAssertTrue(
                hit?.isDescendant(of: tabBar) == true,
                "Center of visible root tab bar must hit UITabBar hierarchy",
                file: file,
                line: line
            )
            return center
        }

        // MARK: - Helpers

        private func makeWindow(_ fixture: TabBarFixture) -> (window: UIWindow, hasAppWindowScene: Bool) {
            let frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            let app = UIApplication.perform(#selector(getter: UIApplication.shared))?.takeUnretainedValue() as? UIApplication
            let scene = app?.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            let window = if let scene {
                UIWindow(windowScene: scene)
            } else {
                UIWindow(frame: frame)
            }
            window.frame = frame
            window.rootViewController = UIHostingController(rootView: TabBarHost(fixture: fixture))
            window.makeKeyAndVisible()
            return (window, scene != nil)
        }

        private func selectUXRoomRowInList(in window: UIWindow) async throws {
            let targetIndexPath = IndexPath(item: 0, section: 0)
            var roomsCollectionView: UICollectionView?
            try await waitUntil("Active ux room row rendered in Rooms List", in: window) {
                for collectionView in self.allCollectionViews(in: window) {
                    collectionView.layoutIfNeeded()
                    // In explicit activityFirst grouping with `ux` needing workflow attention,
                    // section 0 is Active (1 item: `ux`) and section 1 is Host (header + 2 rooms).
                    if
                        collectionView.numberOfSections >= 2,
                        collectionView.numberOfItems(inSection: 0) == 1,
                        collectionView.cellForItem(at: targetIndexPath) != nil {
                        roomsCollectionView = collectionView
                        return true
                    }
                }
                return false
            }
            let collectionView = try XCTUnwrap(roomsCollectionView)
            collectionView.selectItem(at: targetIndexPath, animated: false, scrollPosition: [])
            collectionView.delegate?.collectionView?(collectionView, didSelectItemAt: targetIndexPath)
        }

        private func waitForConnectedAgentRoom(
            _ description: String,
            expectedPrompt: String,
            stalePrompt: String? = nil,
            hasAppWindowScene: Bool,
            tabBarController: UITabBarController,
            navController: UINavigationController,
            in window: UIWindow
        ) async throws -> InteractiveTerminalView {
            var mountedTerminal: InteractiveTerminalView?
            try await waitUntil(description, in: window) {
                guard
                    tabBarController.selectedIndex == 0,
                    navController.transitionCoordinator == nil,
                    navController.viewControllers.count == 2,
                    let terminal = self.findInteractiveTerminalView(in: window) else { return false }
                let bufferText = self.terminalText(in: terminal)
                guard bufferText.contains(expectedPrompt) else { return false }
                if let stalePrompt, bufferText.contains(stalePrompt) {
                    return false
                }
                let hasShortcutAccessory = terminal.inputEnabled
                    && !terminal.keyboardRequested
                    && terminal.inputView?.backgroundColor == .clear
                    && terminal.inputAccessoryView is CtrlxTerminalAccessory
                    && self.hasTerminalInputProxyFirstResponder(in: window)
                // When running inside a windowed app host, also verify UIKit attached
                // `inputAccessoryView` to the keyboard window.
                let hostInputReady = !hasAppWindowScene || terminal.isInputPresentationReady
                guard hasShortcutAccessory, hostInputReady else { return false }
                mountedTerminal = terminal
                return true
            }
            return try XCTUnwrap(mountedTerminal)
        }

        private func waitUntil(
            _ description: String,
            timeout: Duration = .seconds(5),
            in window: UIWindow,
            condition: () -> Bool
        ) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while ContinuousClock.now < deadline {
                window.layoutIfNeeded()
                window.rootViewController?.view.layoutIfNeeded()
                if condition() {
                    return
                }
                await Task.yield()
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("Timed out waiting for: \(description)")
        }

        private func waitForTabBarController(in window: UIWindow) async throws -> UITabBarController {
            var found: UITabBarController?
            try await waitUntil("UITabBarController mounted", in: window) {
                found = self.findTabBarController(window.rootViewController)
                return found != nil
            }
            return try XCTUnwrap(found)
        }

        private func waitForNavigationController(in tabBarController: UITabBarController) async throws -> UINavigationController {
            var found: UINavigationController?
            guard let window = tabBarController.view.window else {
                throw XCTSkip("Tab bar controller not attached to window")
            }
            try await waitUntil("UINavigationController mounted", in: window) {
                found = self.findNavigationController(tabBarController.selectedViewController)
                return found != nil
            }
            return try XCTUnwrap(found)
        }

        private func findTabBarController(_ controller: UIViewController?) -> UITabBarController? {
            guard let controller else { return nil }
            if let tabBar = controller as? UITabBarController {
                return tabBar
            }
            for child in controller.children {
                if let match = findTabBarController(child) {
                    return match
                }
            }
            return nil
        }

        private func findNavigationController(_ controller: UIViewController?) -> UINavigationController? {
            guard let controller else { return nil }
            if let nav = controller as? UINavigationController {
                return nav
            }
            for child in controller.children {
                if let match = findNavigationController(child) {
                    return match
                }
            }
            return nil
        }

        private func findInteractiveTerminalView(in view: UIView?) -> InteractiveTerminalView? {
            guard let view else { return nil }
            if let terminal = view as? InteractiveTerminalView {
                return terminal
            }
            for subview in view.subviews {
                if let found = findInteractiveTerminalView(in: subview) {
                    return found
                }
            }
            return nil
        }

        private func terminalText(in terminalView: InteractiveTerminalView) -> String {
            TerminalTextSnapshot(terminal: terminalView.getTerminal())?.text ?? ""
        }

        private func hasTerminalInputProxyFirstResponder(in view: UIView) -> Bool {
            if view is TerminalInputProxyView, view.isFirstResponder {
                return true
            }
            return view.subviews.contains { hasTerminalInputProxyFirstResponder(in: $0) }
        }

        private func allCollectionViews(in view: UIView) -> [UICollectionView] {
            var matches: [UICollectionView] = []
            if let collectionView = view as? UICollectionView {
                matches.append(collectionView)
            }
            for subview in view.subviews {
                matches.append(contentsOf: allCollectionViews(in: subview))
            }
            return matches
        }
    }

    @MainActor
    final private class CountingTabBarController: UITabBarController {
        private(set) var setHiddenCallCount = 0

        override func setTabBarHidden(_ hidden: Bool, animated: Bool) {
            setHiddenCallCount += 1
            super.setTabBarHidden(hidden, animated: animated)
        }
    }

    @MainActor
    @Observable
    final private class TabBarFixture {
        var selectedTab: IOSRootTab = .rooms
        var roomsNavigationPath = NavigationPath()
        let settings = IOSSettings()
        let roomStore = RoomStore()
        let dashboardStore = DashboardStore()
        let fileWorkspaces = IOSFileBrowserWorkspaceStore()
        let shareInbox = IOSShareInbox()
        let workflowNavigation = AgentWorkflowNavigation()
        let connectionManager: ViewerConnectionManager
        var uxRoomDestination: RoomNavigation?
        var otherRoomDestination: RoomNavigation?
        private var relayClient: ViewerRelayClient?
        private var connectedSnapshot: SessionStateMessage?

        var workflowBadgeCount: Int {
            let statuses = settings.pairedHosts.flatMap { host in
                roomStore.rooms(for: host.id).flatMap(\.windows).flatMap(\.panes).compactMap(\.workflow)
            }
            return WorkflowEntrySummary(statuses: statuses).badgeCount
        }

        init(connectedAgentWorkspace: Bool) async throws {
            self.connectionManager = try await ViewerConnectionManager()
            settings.roomGroupingMode = .activityFirst
            guard connectedAgentWorkspace else { return }

            let hostUUID = UUID()
            let serverID = "test-server"
            let uxSessionID = UUID()
            let uxWindowID = UUID()
            let uxPaneID = UUID()
            let otherSessionID = UUID()
            let otherWindowID = UUID()
            let otherPaneID = UUID()

            let partnerKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let pairedHost = PairedHost(
                id: "host-1",
                hostName: "Dev Mac",
                username: "dev",
                partnerPublicKey: partnerKey.base64EncodedString(),
                partnerPublicKeyId: "host-key-1"
            )
            settings.addPairing(pairedHost)

            let e2ee = try await E2EEService()
            let connection = ViewerConnection(pairedDevice: pairedHost, e2eeService: e2ee)
            let relayClient = connection.relayClient
            relayClient.testCommandHandler = { [weak relayClient] command in
                if case let .startTerminalStream(spec) = command.command {
                    let prompt = command.paneId == "%2"
                        ? "other room prompt\r\n"
                        : "ux dev agent prompt\r\n"
                    relayClient?.deliverTerminalStreamForTesting(TerminalStreamMessage(
                        paneId: command.paneId,
                        updateType: .initialState(.init(
                            width: 80,
                            height: 24,
                            content: Data(prompt.utf8)
                        )),
                        leaseId: spec.leaseId
                    ))
                }
                return CommandResponseMessage.success(for: command.id)
            }
            connectionManager.registerConnectionForTesting(connection)

            let node = AgentWorkflowNode(name: "Review", content: .init(text: "Verify"))
            let definition = AgentWorkflowDefinition(
                name: "UX Verification",
                hostID: hostUUID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id
            )
            let activeRun = AgentWorkflowRun(
                definition: definition,
                instances: [],
                createdAt: Date(),
                authorizationExpiresAt: Date().addingTimeInterval(3_600)
            )
            let workflowStatus = AgentWorkflowPaneStatus(run: activeRun, hostID: hostUUID, needsAttention: true)

            var uxPane = PaneState(
                paneId: "%1",
                sessionName: "ux",
                tmuxWindowId: "@1",
                currentPath: "/repo/ux",
                isActive: true,
                isWindowActive: true,
                agentSession: AgentSession(paneId: "%1", pluginID: "codex"),
                workspaceIdentity: .init(serverID: serverID, sessionID: uxSessionID, windowID: uxWindowID, paneID: uxPaneID)
            )
            uxPane.workflow = workflowStatus
            let otherPane = PaneState(
                paneId: "%2",
                sessionName: "other",
                tmuxWindowId: "@2",
                currentPath: "/repo/other",
                isActive: true,
                isWindowActive: true,
                agentSession: AgentSession(paneId: "%2", pluginID: "codex"),
                workspaceIdentity: .init(serverID: serverID, sessionID: otherSessionID, windowID: otherWindowID, paneID: otherPaneID)
            )
            let snapshot = SessionStateMessage(
                pairId: pairedHost.id,
                paneStates: [uxPane.paneId: uxPane, otherPane.paneId: otherPane],
                workspaceIdentity: .init(hostID: hostUUID, serverID: serverID),
                independentResources: .init(rooms: [
                    .init(id: uxSessionID, name: "ux", directory: "/repo/ux"),
                    .init(id: otherSessionID, name: "other", directory: "/repo/other"),
                ])
            )

            self.relayClient = relayClient
            self.connectedSnapshot = snapshot
            relayClient.simulateConnectedSessionStateForTesting(snapshot)
            roomStore.handleStateUpdate(snapshot)
            fileWorkspaces.update(snapshot, client: relayClient)

            self.uxRoomDestination = RoomNavigation(
                sessionName: "ux",
                hostId: pairedHost.id,
                reference: .init(pairID: pairedHost.id, hostID: hostUUID, sessionID: uxSessionID)
            )
            self.otherRoomDestination = RoomNavigation(
                sessionName: "other",
                hostId: pairedHost.id,
                reference: .init(pairID: pairedHost.id, hostID: hostUUID, sessionID: otherSessionID)
            )
        }

        func simulateDisconnect() {
            fileWorkspaces.suspendHost("host-1")
            roomStore.clearRooms(for: "host-1")
        }

        func simulateReconnect() {
            guard let relayClient, let connectedSnapshot else { return }
            relayClient.simulateConnectedSessionStateForTesting(connectedSnapshot)
            roomStore.handleStateUpdate(connectedSnapshot)
            fileWorkspaces.update(connectedSnapshot, client: relayClient)
        }
    }

    private struct TabBarHost: View {
        @Bindable var fixture: TabBarFixture

        var body: some View {
            IOSRootTabShell(
                selectedTab: $fixture.selectedTab,
                roomsNavigationPath: $fixture.roomsNavigationPath,
                workflowNavigation: fixture.workflowNavigation,
                workflowBadgeCount: fixture.workflowBadgeCount,
                onOpenSettings: { },
                onOpenDashboard: { }
            )
            .environment(fixture.settings)
            .environment(fixture.roomStore)
            .environment(fixture.dashboardStore)
            .environment(fixture.fileWorkspaces)
            .environment(fixture.connectionManager)
            .environment(fixture.shareInbox)
            .environment(\.scenePhase, .active)
        }
    }
#endif
