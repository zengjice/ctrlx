#if os(iOS)
    import CtrlxCommon
    import SwiftUI
    import UIKit

    extension EnvironmentValues {
        /// Authoritative root `Rooms` / `Workflows` tab-bar hidden state published
        /// by `IOSRootTabShell` from `IOSRootTab.hidesTabBar(selectedTab:roomsNavigationDepth:)`.
        @Entry var hidesRootTabBar: Bool?
    }

    /// Production root `Rooms` / `Workflows` tab container shared by `MainView`
    /// and UIKit visibility tests so both exercise the exact same `TabView`,
    /// `NavigationStack`, toolbar visibility, and `UITabBarController` bridge.
    struct IOSRootTabShell: View {
        @Binding var selectedTab: IOSRootTab
        @Binding var roomsNavigationPath: NavigationPath
        let workflowNavigation: AgentWorkflowNavigation
        let workflowBadgeCount: Int
        var hasPendingExternalNavigation = false
        let onOpenSettings: () -> Void
        let onOpenDashboard: () -> Void
        var onOpenAttention: () -> Void = { }
        var onOpenWorkflows: () -> Void = { }
        var onOpenWorkflowSession: ((RoomNavigation) -> Void)?
        var onOpenOrbie: (PairedHost) -> Void = { _ in }

        @Environment(RoomStore.self) private var roomStore
        @Environment(WorkspaceRoomStore.self) private var workspaceRoomStore: WorkspaceRoomStore?

        private var hidesTabBar: Bool {
            IOSRootTab.hidesTabBar(
                selectedTab: selectedTab,
                roomsNavigationDepth: roomsNavigationPath.count
            )
        }

        var body: some View {
            TabView(selection: $selectedTab) {
                Tab(value: IOSRootTab.rooms) {
                    NavigationStack(path: $roomsNavigationPath) {
                        RoomListView(
                            navigationPath: $roomsNavigationPath,
                            hasPendingExternalNavigation: hasPendingExternalNavigation,
                            onOpenSettings: onOpenSettings,
                            onOpenDashboard: onOpenDashboard,
                            onOpenAttention: onOpenAttention,
                            onOpenWorkflows: onOpenWorkflows,
                            onOpenOrbie: onOpenOrbie
                        )
                    }
                } label: {
                    Label("Rooms", symbol: .rectangleStack)
                }

                Tab(value: IOSRootTab.workflows) {
                    IOSWorkflowsView(
                        openSession: { destination in
                            if let onOpenWorkflowSession {
                                onOpenWorkflowSession(destination)
                                return
                            }
                            switch IOSWorkspaceNavigationDestination.resolve(
                                destination,
                                catalog: roomStore.workspaceCatalogsByHost[destination.hostId],
                                rooms: workspaceRoomStore?.rooms ?? [],
                                allowsWorkspaceRoom: workspaceRoomStore?.allowsRemoteHost(pairID: destination.hostId) != false
                            ) {
                            case let .workspaceRoom(roomDestination):
                                roomsNavigationPath = NavigationPath([roomDestination])
                                selectedTab = .rooms
                            case let .folder(folderDestination):
                                roomsNavigationPath = NavigationPath([folderDestination])
                                selectedTab = .rooms
                            case .unavailable:
                                break
                            }
                        },
                        navigation: workflowNavigation,
                        isEmbeddedTab: true
                    )
                    .environment(\.isWorkflowWorkspaceVisible, selectedTab == .workflows)
                } label: {
                    Label("Workflows", symbol: .flowchart)
                }
                .badge(workflowBadgeCount)
            }
            .environment(\.hidesRootTabBar, hidesTabBar)
        }
    }

    /// Single, window-scoped UIKit fallback synchronizing the owning `UITabBarController`
    /// with the authoritative root navigation state via iOS 18+ public APIs.
    /// Never mutates `UITabBarController` inside `viewDidLayoutSubviews` (which triggers
    /// iOS 27 UIKit Observation tracking feedback loops) and always re-reads the latest
    /// desired state on transition completion/cancellation so stale callbacks never
    /// override a cross-tab jump or a cancelled interactive swipe-back.
    @MainActor
    struct IOSRootTabBarVisibilityBridge: UIViewControllerRepresentable {
        let shouldHideTabBar: Bool

        func makeUIViewController(context: Context) -> Controller {
            Controller(shouldHideTabBar: shouldHideTabBar)
        }

        func updateUIViewController(_ controller: Controller, context: Context) {
            controller.updateDesiredHidden(
                shouldHideTabBar,
                animated: context.transaction.animation != nil
            )
        }

        @MainActor
        final class Controller: UIViewController {
            private var desiredHidden: Bool
            private var observedTransitionID: ObjectIdentifier?
            private var pendingSyncTask: Task<Void, Never>?

            init(shouldHideTabBar: Bool) {
                self.desiredHidden = shouldHideTabBar
                super.init(nibName: nil, bundle: nil)
            }

            @available(*, unavailable)
            required init?(coder: NSCoder) {
                fatalError("init(coder:) has not been implemented")
            }

            override func loadView() {
                let view = UIView(frame: .zero)
                view.isHidden = true
                view.isUserInteractionEnabled = false
                self.view = view
            }

            override func viewWillAppear(_ animated: Bool) {
                super.viewWillAppear(animated)
                observeInteractiveTransitionIfNeeded()
                syncIfNeeded(animated: animated)
            }

            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                syncIfNeeded(animated: false)
            }

            override func didMove(toParent parent: UIViewController?) {
                super.didMove(toParent: parent)
                if parent == nil {
                    pendingSyncTask?.cancel()
                    pendingSyncTask = nil
                    return
                }
                observeInteractiveTransitionIfNeeded()
                syncIfNeeded(animated: false)
            }

            func updateDesiredHidden(_ hidden: Bool, animated: Bool) {
                let changed = desiredHidden != hidden
                desiredHidden = hidden
                observeInteractiveTransitionIfNeeded()
                guard changed || needsFallbackSync else { return }
                scheduleFallbackSync(animated: changed && animated)
            }

            func handleTransitionInteractionChange(
                isCancelled: Bool,
                tabBarController: UITabBarController? = nil
            ) {
                guard isCancelled else { return }
                pendingSyncTask?.cancel()
                pendingSyncTask = nil
                applyDesiredHidden(
                    to: tabBarController ?? resolveOwningTabBarController(),
                    animated: false
                )
            }

            func handleTransitionCompletion(
                tabBarController: UITabBarController? = nil
            ) {
                observedTransitionID = nil
                pendingSyncTask?.cancel()
                pendingSyncTask = nil
                applyDesiredHidden(
                    to: tabBarController ?? resolveOwningTabBarController(),
                    animated: false
                )
            }

            private var needsFallbackSync: Bool {
                guard let tabBarController = resolveOwningTabBarController() else { return false }
                return tabBarController.isTabBarHidden != desiredHidden
            }

            private func scheduleFallbackSync(animated: Bool) {
                pendingSyncTask?.cancel()
                pendingSyncTask = Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    self.pendingSyncTask = nil
                    self.syncIfNeeded(animated: animated)
                }
            }

            private func resolveOwningTabBarController() -> UITabBarController? {
                if let direct = tabBarController {
                    return direct
                }
                var current: UIViewController? = parent
                while let controller = current {
                    if let tabBar = controller as? UITabBarController {
                        return tabBar
                    }
                    if let tabBar = controller.tabBarController {
                        return tabBar
                    }
                    current = controller.parent
                }
                return nil
            }

            private func resolveOwningNavigationController() -> UINavigationController? {
                if let direct = navigationController {
                    return direct
                }
                var current: UIViewController? = parent
                while let controller = current {
                    if let nav = controller as? UINavigationController {
                        return nav
                    }
                    if let nav = controller.navigationController {
                        return nav
                    }
                    current = controller.parent
                }
                return nil
            }

            private func syncIfNeeded(animated: Bool) {
                guard parent != nil else { return }
                if
                    let coordinator = resolveOwningNavigationController()?.transitionCoordinator,
                    coordinator.isInteractive {
                    observeInteractiveTransitionIfNeeded()
                    return
                }
                applyDesiredHidden(to: resolveOwningTabBarController(), animated: animated)
            }

            private func applyDesiredHidden(
                to tabBarController: UITabBarController?,
                animated: Bool
            ) {
                guard let tabBarController else { return }
                guard tabBarController.isTabBarHidden != desiredHidden else { return }
                tabBarController.setTabBarHidden(desiredHidden, animated: animated)
            }

            private func observeInteractiveTransitionIfNeeded() {
                guard let coordinator = resolveOwningNavigationController()?.transitionCoordinator else {
                    observedTransitionID = nil
                    return
                }
                let coordinatorID = ObjectIdentifier(coordinator)
                guard observedTransitionID != coordinatorID else { return }
                observedTransitionID = coordinatorID
                coordinator.notifyWhenInteractionChanges { [weak self] context in
                    self?.handleTransitionInteractionChange(isCancelled: context.isCancelled)
                }
                coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                    self?.handleTransitionCompletion()
                }
            }
        }
    }
#endif
