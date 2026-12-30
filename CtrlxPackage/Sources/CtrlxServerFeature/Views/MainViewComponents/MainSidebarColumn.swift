import CtrlxCommon
import SwiftUI

/// Non-observed frame cache for drag hit-testing so `.onGeometryChange` updates
/// never trigger SwiftUI body invalidations during scrolling, layout, or tab swaps.
@MainActor
final class SidebarFrameCache {
    var frames: [String: CGRect] = [:]
}

/// Reference-backed per-window sidebar visibility state so already-running async
/// tasks (`duplicate` / `delete` / polling) observe live `.detailOnly` collapse
/// instead of reading a stale value snapshot captured from `MainView`.
@MainActor
@Observable
final class MainSidebarVisibilityState {
    var isVisible = true
}

/// Hosts the Mac main-window left sidebar switcher (`Rooms` / `Projects` / `Workflows`)
/// in its own observation scope and keeps visited tabs mounted so switching never tears
/// down `NSOutlineView`, mutates `NSWindow.toolbar`, invalidates `MainView.body`,
/// or re-evaluates sibling lists.
@MainActor
struct MainSidebarColumn<RoomsContent: View, ProjectsContent: View, WorkflowsContent: View>: View {
    let coordinator: AppCoordinator
    let visibilityState: MainSidebarVisibilityState
    let workflowSummary: () -> WorkflowEntrySummary
    let ensureWorkflowsRoute: () -> Void
    private let roomsContent: ObservationScope<RoomsContent>
    private let projectsContent: ObservationScope<ProjectsContent>
    private let workflowsContent: ObservationScope<WorkflowsContent>

    init(
        coordinator: AppCoordinator,
        visibilityState: MainSidebarVisibilityState = MainSidebarVisibilityState(),
        workflowSummary: @escaping () -> WorkflowEntrySummary,
        ensureWorkflowsRoute: @escaping () -> Void,
        @ViewBuilder rooms: @escaping () -> RoomsContent,
        @ViewBuilder projects: @escaping () -> ProjectsContent,
        @ViewBuilder workflows: @escaping () -> WorkflowsContent
    ) {
        self.coordinator = coordinator
        self.visibilityState = visibilityState
        self.workflowSummary = workflowSummary
        self.ensureWorkflowsRoute = ensureWorkflowsRoute
        self.roomsContent = ObservationScope(content: rooms)
        self.projectsContent = ObservationScope(content: projects)
        self.workflowsContent = ObservationScope(content: workflows)
    }

    init(
        coordinator: AppCoordinator,
        visibilityState: MainSidebarVisibilityState = MainSidebarVisibilityState(),
        workflowSummary: @escaping () -> WorkflowEntrySummary,
        ensureWorkflowsRoute: @escaping () -> Void,
        @ViewBuilder rooms: @escaping () -> RoomsContent,
        @ViewBuilder workflows: @escaping () -> WorkflowsContent
    ) where ProjectsContent == EmptyView {
        self.init(
            coordinator: coordinator,
            visibilityState: visibilityState,
            workflowSummary: workflowSummary,
            ensureWorkflowsRoute: ensureWorkflowsRoute,
            rooms: rooms,
            projects: { EmptyView() },
            workflows: workflows
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            MainSidebarTabBar(
                coordinator: coordinator,
                workflowSummary: workflowSummary,
                ensureWorkflowsRoute: ensureWorkflowsRoute
            )
            Divider()
            ZStack {
                roomsContent
                    .ctrlxScrollEdgeEffect(for: .top)
                    .modifier(SidebarTabLayerVisibility(coordinator: coordinator, tab: .rooms))

                LazySidebarTabLayer(
                    coordinator: coordinator,
                    visibilityState: visibilityState,
                    tab: .projects,
                    content: projectsContent
                )

                LazySidebarTabLayer(
                    coordinator: coordinator,
                    visibilityState: visibilityState,
                    tab: .workflows,
                    content: workflowsContent
                )
            }
            .clipped()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 200)
    }
}

@MainActor
private struct SidebarTabLayerVisibility: ViewModifier {
    let coordinator: AppCoordinator
    let tab: AppCoordinator.MainSidebarTab

    func body(content: Content) -> some View {
        let isActive = coordinator.mainSidebarTab == tab
        // Move inactive sidebar layers outside the clipped frame instead of
        // toggling `.allowsHitTesting`, which triggers ~25 ms AppKit
        // NSOutlineView layout churn across mounted Lists on every tab swap.
        content
            .opacity(isActive ? 1 : 0)
            .zIndex(isActive ? 1 : 0)
            .offset(x: isActive ? 0 : -10_000)
            .accessibilityHidden(!isActive)
    }
}

@MainActor
private struct LazySidebarTabLayer<LayerContent: View>: View {
    let coordinator: AppCoordinator
    let visibilityState: MainSidebarVisibilityState
    let tab: AppCoordinator.MainSidebarTab
    let content: ObservationScope<LayerContent>
    @State private var hasMounted = false

    var body: some View {
        ZStack {
            if hasMounted {
                content
                    .ctrlxScrollEdgeEffect(for: .top)
                    .modifier(SidebarTabLayerVisibility(coordinator: coordinator, tab: tab))
            }
        }
        .background {
            if !hasMounted {
                SidebarTabFirstVisitObserver(coordinator: coordinator, visibilityState: visibilityState, tab: tab) {
                    hasMounted = true
                }
            }
        }
    }
}

@MainActor
private struct SidebarTabFirstVisitObserver: View {
    let coordinator: AppCoordinator
    let visibilityState: MainSidebarVisibilityState
    let tab: AppCoordinator.MainSidebarTab
    let onFirstVisit: () -> Void

    var body: some View {
        let isActive = visibilityState.isVisible && coordinator.mainSidebarTab == tab
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: isActive, initial: true) { _, active in
                if active {
                    onFirstVisit()
                }
            }
    }
}

@MainActor
private struct MainSidebarTabBar: View {
    let coordinator: AppCoordinator
    let workflowSummary: () -> WorkflowEntrySummary
    let ensureWorkflowsRoute: () -> Void

    var body: some View {
        let activeTab = coordinator.mainSidebarTab
        let summary = workflowSummary()
        HStack(spacing: 3) {
            tabButton(
                title: "Rooms",
                symbol: .rectangleStack,
                isSelected: activeTab == .rooms,
                badgeCount: 0,
                badgeColor: .accentColor,
                identifier: "main-sidebar-tab-rooms"
            ) {
                coordinator.mainSidebarTab = .rooms
            }
            tabButton(
                title: "Projects",
                symbol: .folder,
                isSelected: activeTab == .projects,
                badgeCount: 0,
                badgeColor: .accentColor,
                identifier: "main-sidebar-tab-projects"
            ) {
                coordinator.mainSidebarTab = .projects
            }
            tabButton(
                title: "Workflows",
                symbol: .flowchart,
                isSelected: activeTab == .workflows,
                badgeCount: summary.badgeCount,
                badgeColor: summary.hasAttention ? .orange : .accentColor,
                identifier: "main-sidebar-tab-workflows"
            ) {
                ensureWorkflowsRoute()
                coordinator.mainSidebarTab = .workflows
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
    }

    private func tabButton(
        title: String,
        symbol: Symbols,
        isSelected: Bool,
        badgeCount: Int,
        badgeColor: Color,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                symbol.image
                    .font(.caption.weight(.medium))
                Text(title)
                    .font(.caption.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if badgeCount > 0 {
                    Text(badgeCount > 99 ? "99+" : String(badgeCount))
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .foregroundStyle(.white)
                        .background(badgeColor, in: .capsule)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .padding(.horizontal, 4)
            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
            )
            .contentShape(Rectangle())
            .ctrlxAnimation(.snappy, value: isSelected, skipWhenReduced: true)
        }
        .buttonStyle(.ctrlxPressable(pressedScale: 0.97, showsHoverHighlight: true, cornerRadius: CtrlxCornerRadius.xs))
        .accessibilityIdentifier(identifier)
    }
}
