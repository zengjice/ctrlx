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

    /// Must run with an iOS UIKit application host. Verifies real `UITabBarController`
    /// and `UINavigationController` tab-bar visibility, geometry, and hit-testing across
    /// both a connected Agent terminal room (with collapsed software keyboard / shortcut
    /// accessory + Workflows badge) and the `Room Unavailable` fallback.
    @MainActor
    final class IOSRoomTabBarVisibilityTests: XCTestCase {
        func testConnectedAgentWorkspaceHidesRootTabBarWithShortcutAccessoryAndWorkflowBadge() async throws {
            let fixture = try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[IOSWorkspaceRecoveryStore.self] = .inMemory()
            } operation: {
                try await TabBarFixture(connectedAgentWorkspace: true)
            }
            let window = try makeWindow(fixture)
            defer {
                window.endEditing(true)
                window.isHidden = true
            }

            let tabBarController = try await waitForTabBarController(in: window)
            let navController = try await waitForNavigationController(in: tabBarController)
            try await waitUntil("Root Rooms list settled", in: window) {
                navController.transitionCoordinator == nil && navController.viewControllers.count == 1
            }

            // Working path: root Rooms list shows the Rooms / Workflows tab bar with active badge.
            XCTAssertNotNil(fixture.connectionManager.connection(for: "host-1"))
            XCTAssertNotNil(fixture.fileWorkspaces.workspace(hostID: "host-1", sessionName: "ux"))
            XCTAssertNotNil(fixture.fileWorkspaces.workspace(hostID: "host-1", sessionName: "other"))
            XCTAssertGreaterThan(fixture.workflowBadgeCount, 0)
            XCTAssertEqual(tabBarController.tabBar.items?.last?.badgeValue, "\(fixture.workflowBadgeCount)")
            let rootTabBarCenter = assertTabBarVisibleAndHittable(tabBarController, in: window)

            // Failing bug case before fix: pushing a real connected Agent room mounts
            // InteractiveTerminalView + TerminalKeyboardBar + transparent hiddenKeyboardView
            // with TerminalAccessory attached to window, and MUST hide the root tab bar completely.
            let uxRoom = try XCTUnwrap(fixture.uxRoomDestination)
            fixture.roomsNavigationPath = NavigationPath([uxRoom])
            try await waitForConnectedAgentRoom(
                "Connected Agent room ux mounted with shortcut accessory",
                windowStableID: "@1",
                tabBarController: tabBarController,
                navController: navController,
                in: window
            )
            assertTabBarHiddenAndNotHittable(
                tabBarController,
                navController: navController,
                in: window,
                priorVisibleTabBarCenter: rootTabBarCenter
            )

            // Replacing destination (e.g. onMoved / .id(destination) swap) must mount the
            // replacement room (@2) before checking that the root tab bar stays hidden.
            let movedRoom = try XCTUnwrap(fixture.otherRoomDestination)
            fixture.roomsNavigationPath = NavigationPath([movedRoom])
            try await waitForConnectedAgentRoom(
                "Replaced Agent room other mounted with shortcut accessory",
                windowStableID: "@2",
                replacedWindowStableID: "@1",
                tabBarController: tabBarController,
                navController: navController,
                in: window
            )
            assertTabBarHiddenAndNotHittable(
                tabBarController,
                navController: navController,
                in: window,
                priorVisibleTabBarCenter: rootTabBarCenter
            )

            // Switching from a pushed Agent room to Workflows tab restores a visible, hittable tab bar.
            fixture.selectedTab = .workflows
            try await waitUntil("Switched to Workflows tab", in: window) {
                tabBarController.selectedIndex == 1 && !tabBarController.tabBar.isHidden
            }
            _ = assertTabBarVisibleAndHittable(tabBarController, in: window)

            // Cross-tab jump back into ux (@1) must replace the previous room (@2) and hide the tab bar again.
            fixture.roomsNavigationPath = NavigationPath([uxRoom])
            fixture.selectedTab = .rooms
            try await waitForConnectedAgentRoom(
                "Returned to pushed Agent room ux with shortcut accessory",
                windowStableID: "@1",
                replacedWindowStableID: "@2",
                tabBarController: tabBarController,
                navController: navController,
                in: window
            )
            assertTabBarHiddenAndNotHittable(
                tabBarController,
                navController: navController,
                in: window,
                priorVisibleTabBarCenter: rootTabBarCenter
            )

            // Popping back to RoomListView restores the visible, hittable tab bar.
            fixture.roomsNavigationPath = NavigationPath()
            try await waitUntil("Popped back to Rooms list", in: window) {
                navController.transitionCoordinator == nil && navController.viewControllers.count == 1
            }
            _ = assertTabBarVisibleAndHittable(tabBarController, in: window)
        }

        func testRoomUnavailableFallbackAlsoHidesRootTabBarAndRestoresOnPop() async throws {
            let fixture = try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[IOSWorkspaceRecoveryStore.self] = .inMemory()
            } operation: {
                try await TabBarFixture(connectedAgentWorkspace: false)
            }
            let window = try makeWindow(fixture)
            defer { window.isHidden = true }

            let tabBarController = try await waitForTabBarController(in: window)
            let navController = try await waitForNavigationController(in: tabBarController)
            try await waitUntil("Root Rooms list settled", in: window) {
                navController.transitionCoordinator == nil && navController.viewControllers.count == 1
            }
            let rootTabBarCenter = assertTabBarVisibleAndHittable(tabBarController, in: window)

            fixture.roomsNavigationPath = NavigationPath([RoomNavigation(sessionName: "missing", hostId: "missing-host")])
            try await waitUntil("Room Unavailable pushed", in: window) {
                navController.transitionCoordinator == nil && navController.viewControllers.count == 2
            }
            XCTAssertNil(findInteractiveTerminalView(in: window))
            assertTabBarHiddenAndNotHittable(
                tabBarController,
                navController: navController,
                in: window,
                priorVisibleTabBarCenter: rootTabBarCenter
            )

            fixture.roomsNavigationPath = NavigationPath()
            try await waitUntil("Popped back from Room Unavailable", in: window) {
                navController.transitionCoordinator == nil && navController.viewControllers.count == 1
            }
            _ = assertTabBarVisibleAndHittable(tabBarController, in: window)
        }

        // MARK: - Strict Tab Bar Assertions

        private func assertTabBarHiddenAndNotHittable(
            _ tabBarController: UITabBarController,
            navController: UINavigationController,
            in window: UIWindow,
            priorVisibleTabBarCenter: CGPoint,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let tabBar = tabBarController.tabBar
            let frameInWindow = tabBar.convert(tabBar.bounds, to: window)
            let isVisiblyDisplayed = !tabBar.isHidden
                && tabBar.alpha > 0.01
                && tabBar.window === window
                && frameInWindow.height > 0
                && window.bounds.intersects(frameInWindow)

            XCTAssertEqual(
                navController.topViewController?.hidesBottomBarWhenPushed,
                true,
                "Pushed destination controller must declare hidesBottomBarWhenPushed",
                file: file,
                line: line
            )
            XCTAssertFalse(
                isVisiblyDisplayed,
                "Root Rooms / Workflows tab bar must not remain visually displayed inside RoomWorkspaceDestination (frame=\(frameInWindow), isHidden=\(tabBar.isHidden), alpha=\(tabBar.alpha))",
                file: file,
                line: line
            )

            // Confirm touches at both the prior visible tab-bar center and the bottom-center slot never hit UITabBar.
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
            let tabBar = tabBarController.tabBar
            let frameInWindow = tabBar.convert(tabBar.bounds, to: window)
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

        private func makeWindow(_ fixture: TabBarFixture) throws -> UIWindow {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.rootViewController = UIHostingController(rootView: TabBarHost(fixture: fixture))
            window.makeKeyAndVisible()
            return window
        }

        private func waitForConnectedAgentRoom(
            _ description: String,
            windowStableID: String,
            replacedWindowStableID: String? = nil,
            tabBarController: UITabBarController,
            navController: UINavigationController,
            in window: UIWindow
        ) async throws {
            let expectedActionsID = "window-actions-\(windowStableID)"
            let staleActionsID = replacedWindowStableID.map { "window-actions-\($0)" }
            try await waitUntil(description, in: window) {
                guard
                    tabBarController.selectedIndex == 0,
                    navController.transitionCoordinator == nil,
                    navController.viewControllers.count == 2,
                    self.hasAccessibilityElement(identifier: expectedActionsID, in: window),
                    staleActionsID.map({ !self.hasAccessibilityElement(identifier: $0, in: window) }) ?? true,
                    let terminal = self.findInteractiveTerminalView(in: window) else { return false }
                let hasKeyboardBar = self.hasAccessibilityElement(identifier: "terminal-return-control", in: window)
                let hasMountedCollapsedShortcutAccessory = terminal.inputEnabled
                    && !terminal.keyboardRequested
                    && terminal.isInputPresentationReady
                    && terminal.inputView?.backgroundColor == .clear
                    && terminal.inputAccessoryView is TerminalAccessory
                return hasKeyboardBar && hasMountedCollapsedShortcutAccessory
            }
        }

        private func waitUntil(
            _ description: String,
            timeout: Duration = .seconds(3),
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

        private func hasAccessibilityElement(identifier: String, in root: UIView?) -> Bool {
            var visited = Set<ObjectIdentifier>()
            return containsAccessibilityElement(identifier: identifier, in: root, visited: &visited)
        }

        private func containsAccessibilityElement(
            identifier: String,
            in node: Any?,
            visited: inout Set<ObjectIdentifier>
        ) -> Bool {
            guard let object = node as? AnyObject else { return false }
            guard visited.insert(ObjectIdentifier(object)).inserted else { return false }

            if
                let identified = object as? any UIAccessibilityIdentification,
                identified.accessibilityIdentifier == identifier {
                return true
            }
            if let view = object as? UIView {
                for subview in view.subviews where containsAccessibilityElement(identifier: identifier, in: subview, visited: &visited) {
                    return true
                }
            }
            if let nsObject = object as? NSObject, let elements = nsObject.accessibilityElements {
                for element in elements where containsAccessibilityElement(identifier: identifier, in: element, visited: &visited) {
                    return true
                }
            }
            return false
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

        var workflowBadgeCount: Int {
            let statuses = settings.pairedHosts.flatMap { host in
                roomStore.rooms(for: host.id).flatMap(\.windows).flatMap(\.panes).compactMap(\.workflow)
            }
            return WorkflowEntrySummary(statuses: statuses).badgeCount
        }

        init(connectedAgentWorkspace: Bool) async throws {
            self.connectionManager = try await ViewerConnectionManager()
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
                    relayClient?.deliverTerminalStreamForTesting(TerminalStreamMessage(
                        paneId: command.paneId,
                        updateType: .initialState(.init(
                            width: 80,
                            height: 24,
                            content: Data("ux dev agent prompt\r\n".utf8)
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
    }

    private struct TabBarHost: View {
        @Bindable var fixture: TabBarFixture

        var body: some View {
            TabView(selection: $fixture.selectedTab) {
                NavigationStack(path: $fixture.roomsNavigationPath) {
                    RoomListView(
                        navigationPath: $fixture.roomsNavigationPath,
                        onOpenSettings: { },
                        onOpenDashboard: { }
                    )
                }
                .tabItem {
                    Label("Rooms", symbol: .rectangleStack)
                }
                .tag(IOSRootTab.rooms)

                IOSWorkflowsView(
                    openSession: { destination in
                        fixture.roomsNavigationPath = NavigationPath([destination])
                        fixture.selectedTab = .rooms
                    },
                    navigation: fixture.workflowNavigation,
                    isEmbeddedTab: true
                )
                .environment(\.isWorkflowWorkspaceVisible, fixture.selectedTab == .workflows)
                .toolbarVisibility(.visible, for: .tabBar)
                .tabItem {
                    Label("Workflows", symbol: .flowchart)
                }
                .badge(fixture.workflowBadgeCount)
                .tag(IOSRootTab.workflows)
            }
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
