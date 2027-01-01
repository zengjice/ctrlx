#if os(iOS) && DEBUG
    import CryptoKit
    import CtrlxCommon
    import CtrlxEncryption
    import CtrlxNetworking
    import Dependencies
    import Observation
    import SwiftTerm
    import SwiftUI
    import UIKit

    /// Isolated, zero-network debug harness mounted only when `CtrlX.app` is
    /// launched with `--ui-test-room-tabbar`. Exercises the real production
    /// `IOSRootTabShell` inside a foreground `UIWindowScene` for `CtrlxUITests`.
    public struct IOSTabBarUITestHostView: View {
        @State private var model: IOSTabBarUITestModel?
        @State private var initError: String?
        @State private var probeSummary = "initializing"
        @State private var priorVisibleTabBarCenter: CGPoint?

        public init() { }

        public static func prepareTestDependencies() {
            prepareDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[IOSWorkspaceRecoveryStore.self] = .inMemory()
            }
        }

        public var body: some View {
            Group {
                if let model {
                    IOSTabBarUITestShellContainer(model: model)
                } else if let initError {
                    ContentUnavailableView(
                        "UI Test Fixture Failed",
                        symbol: .exclamationmarkTriangle,
                        description: initError
                    )
                } else {
                    ProgressView("Preparing UI test fixture…")
                }
            }
            .overlay(alignment: .topLeading) {
                Text("probe")
                    .font(.system(size: 2))
                    .opacity(0.02)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("TabBarProbe")
                    .accessibilityIdentifier("ui-test-tabbar-probe")
                    .accessibilityValue(probeSummary)
            }
            .task {
                guard model == nil, initError == nil else { return }
                do {
                    model = try await IOSTabBarUITestModel()
                } catch {
                    initError = error.localizedDescription
                }
            }
            .task {
                while !Task.isCancelled {
                    probeSummary = captureLiveUIKitProbe()
                    do {
                        try await Task.sleep(for: .milliseconds(100))
                    } catch {
                        return
                    }
                }
            }
        }

        private func captureLiveUIKitProbe() -> String {
            guard
                let window = UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene })
                    .flatMap(\.windows)
                    .first(where: \.isKeyWindow) else {
                return "no-key-window"
            }
            let tabBarController = findTabBarController(window.rootViewController)
            let navController = findNavigationController(tabBarController?.selectedViewController)
            let terminal = findInteractiveTerminalView(in: window)

            var isTabBarVisiblyDisplayed = false
            var bottomHitTabBar = false
            if let tabBar = tabBarController?.tabBar {
                let frameInWindow = tabBar.convert(tabBar.bounds, to: window)
                isTabBarVisiblyDisplayed = !tabBar.isHidden
                    && tabBar.alpha > 0.01
                    && tabBar.window === window
                    && frameInWindow.height > 0
                    && window.bounds.intersects(frameInWindow)
                if isTabBarVisiblyDisplayed, tabBar.alpha > 0.9 {
                    priorVisibleTabBarCenter = CGPoint(x: frameInWindow.midX, y: frameInWindow.midY)
                }
                let probes = [
                    priorVisibleTabBarCenter ?? CGPoint(x: window.bounds.midX, y: window.bounds.maxY - 41),
                    CGPoint(x: window.bounds.midX, y: window.bounds.maxY - 28),
                ]
                bottomHitTabBar = probes.contains { point in
                    window.hitTest(point, with: nil)?.isDescendant(of: tabBar) == true
                }
            }

            let inputReady = terminal?.isInputPresentationReady == true
            let accessoryInWindow = terminal?.inputAccessoryView is CtrlxTerminalAccessory
                && terminal?.inputAccessoryView?.window != nil
            let keyboardRequested = terminal?.keyboardRequested == true
            let inputViewClear = terminal?.inputView?.backgroundColor == .clear
            let tabBarHidden = tabBarController?.isTabBarHidden == true
            let navDepth = navController?.viewControllers.count ?? 0
            let selectedTab = tabBarController?.selectedIndex ?? -1
            let badge = tabBarController?.tabBar.items?.last?.badgeValue ?? "none"
            let promptLine = terminal.flatMap { TerminalTextSnapshot(terminal: $0.getTerminal())?.text }
                .map { $0.split(whereSeparator: \.isNewline).first.map(String.init) ?? "" } ?? ""
            var cursorPointText = "none"
            if let terminal, let cursorRect = terminal.liveCursorRect {
                let inWindow = terminal.convert(cursorRect, to: window)
                cursorPointText = "\(Int(inWindow.midX)),\(Int(inWindow.midY))"
            }

            return [
                "inputReady=\(inputReady)",
                "accessoryInWindow=\(accessoryInWindow)",
                "keyboardRequested=\(keyboardRequested)",
                "inputViewClear=\(inputViewClear)",
                "tabBarHidden=\(tabBarHidden)",
                "tabBarVisible=\(isTabBarVisiblyDisplayed)",
                "bottomHitTabBar=\(bottomHitTabBar)",
                "navDepth=\(navDepth)",
                "selectedTab=\(selectedTab)",
                "badge=\(badge)",
                "cursor=\(cursorPointText)",
                "prompt=\(promptLine)",
            ].joined(separator: ";")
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
    }

    private struct IOSTabBarUITestShellContainer: View {
        @Bindable var model: IOSTabBarUITestModel

        var body: some View {
            IOSRootTabShell(
                selectedTab: $model.selectedTab,
                roomsNavigationPath: $model.roomsNavigationPath,
                workflowNavigation: model.workflowNavigation,
                workflowBadgeCount: model.workflowBadgeCount,
                onOpenSettings: { },
                onOpenDashboard: { }
            )
            .environment(model.settings)
            .environment(model.roomStore)
            .environment(model.workspaceRoomStore)
            .environment(model.dashboardStore)
            .environment(model.fileWorkspaces)
            .environment(model.connectionManager)
            .environment(model.shareInbox)
            .environment(\.agentModelSwitches, model.agentModelSwitches)
        }
    }

    @MainActor
    @Observable
    final private class IOSTabBarUITestModel {
        var selectedTab: IOSRootTab = .rooms
        var roomsNavigationPath = NavigationPath()
        let settings = IOSSettings()
        let roomStore = RoomStore()
        let workspaceRoomStore = WorkspaceRoomStore()
        let dashboardStore = DashboardStore()
        let fileWorkspaces = IOSFileBrowserWorkspaceStore()
        let shareInbox = IOSShareInbox()
        let workflowNavigation = AgentWorkflowNavigation()
        let agentModelSwitches = AgentModelSwitches()
        let connectionManager: ViewerConnectionManager

        var workflowBadgeCount: Int {
            let statuses = settings.pairedHosts.flatMap { host in
                roomStore.rooms(for: host.id).flatMap(\.windows).flatMap(\.panes).compactMap(\.workflow)
            }
            return WorkflowEntrySummary(statuses: statuses).badgeCount
        }

        init() async throws {
            self.connectionManager = try await ViewerConnectionManager()
            settings.showTerminalKeyboardOnEntry = false

            let hostUUID = UUID()
            let serverID = "ui-test-server"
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
                    let prompt = command.paneId == "%1"
                        ? "ux dev agent prompt\r\n> "
                        : "room \(command.paneId) prompt\r\n> "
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

            var paneStates: [String: PaneState] = [:]
            var rooms: [ResourceRoom] = []

            let uxSessionID = UUID()
            var uxPane = PaneState(
                paneId: "%1",
                sessionName: "ux",
                tmuxWindowId: "@1",
                currentPath: "/repo/ux",
                isActive: true,
                isWindowActive: true,
                agentSession: AgentSession(paneId: "%1", pluginID: "codex"),
                workspaceIdentity: .init(serverID: serverID, sessionID: uxSessionID, windowID: UUID(), paneID: UUID())
            )
            uxPane.workflow = workflowStatus
            paneStates[uxPane.paneId] = uxPane
            rooms.append(.init(id: uxSessionID, name: "ux", directory: "/repo/ux"))

            // Additional rooms make the Rooms list genuinely scrollable for back-navigation checks.
            for index in 1...12 {
                let name = String(format: "room-%02d", index)
                let paneID = "%\(index + 1)"
                let windowID = "@\(index + 1)"
                let sessionID = UUID()
                let pane = PaneState(
                    paneId: paneID,
                    sessionName: name,
                    tmuxWindowId: windowID,
                    currentPath: "/repo/\(name)",
                    isActive: true,
                    isWindowActive: true,
                    agentSession: AgentSession(paneId: paneID, pluginID: "codex"),
                    workspaceIdentity: .init(serverID: serverID, sessionID: sessionID, windowID: UUID(), paneID: UUID())
                )
                paneStates[pane.paneId] = pane
                rooms.append(.init(id: sessionID, name: name, directory: "/repo/\(name)"))
            }

            let snapshot = SessionStateMessage(
                pairId: pairedHost.id,
                paneStates: paneStates,
                workspaceIdentity: .init(hostID: hostUUID, serverID: serverID),
                independentResources: .init(rooms: rooms)
            )

            relayClient.simulateConnectedSessionStateForTesting(snapshot)
            roomStore.handleStateUpdate(snapshot)
            fileWorkspaces.update(snapshot, client: relayClient)

            // Seed unified WorkspaceRooms with distinct UUIDs, RoomColor, and custom emoji
            // so TC4/TC12 verify 5×5 identicon variety and emoji override on the root Rooms list.
            workspaceRoomStore.configureSource(.localHost(hostID: hostUUID))
            workspaceRoomStore.applyLocalHostSnapshot(
                WorkspaceRoomsSnapshot(
                    revision: 1,
                    rooms: [
                        WorkspaceRoom(
                            id: UUID(uuid: (0x11, 0x11, 0x11, 0x11, 0x22, 0x22, 0x33, 0x33, 0x44, 0x44, 0x55, 0x55, 0x55, 0x55, 0x55, 0x51)),
                            name: "Alpha Identicon",
                            description: "Default 5x5 identicon",
                            sortOrder: 0
                        ),
                        WorkspaceRoom(
                            id: UUID(uuid: (0x22, 0x22, 0x22, 0x22, 0x33, 0x33, 0x44, 0x44, 0x55, 0x55, 0x66, 0x66, 0x66, 0x66, 0x66, 0x62)),
                            name: "Beta Emerald",
                            description: "Color-matched identicon",
                            color: RoomColor.green.rawValue,
                            sortOrder: 1
                        ),
                        WorkspaceRoom(
                            id: UUID(uuid: (0x33, 0x33, 0x33, 0x33, 0x44, 0x44, 0x55, 0x55, 0x66, 0x66, 0x77, 0x77, 0x77, 0x77, 0x77, 0x73)),
                            name: "Rocket Override",
                            description: "Custom emoji overrides identicon",
                            emoji: "🚀",
                            color: RoomColor.blue.rawValue,
                            sortOrder: 2
                        ),
                    ]
                ),
                hostID: hostUUID
            )
        }
    }
#endif
